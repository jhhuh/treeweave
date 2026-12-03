{-# LANGUAGE OverloadedStrings #-}
module Engine (Engine, newEngine, compose, snapshotFile, HTTPFailure(..)) where

import Control.Applicative ((<|>))
import Control.Exception (Exception, throwIO)
import Control.Monad (foldM, unless, when)
import qualified Crypto.Hash.SHA256 as SHA
import Data.Aeson (Value, eitherDecodeStrict', encode, object, withObject, (.:), (.=))
import Data.Aeson.Types (Parser, parseEither)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as B8
import qualified Data.ByteString.Lazy as BL
import Data.IORef
import qualified Data.Map.Strict as Map
import Data.List (dropWhileEnd, isInfixOf, isPrefixOf, stripPrefix)
import Data.Char (toLower)
import Data.Maybe (fromMaybe)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Network.HTTP.Types.Status
import Numeric (showHex)
import Recipe
import System.Directory
import System.Environment (getEnvironment, lookupEnv)
import System.Exit
import System.FileLock (SharedExclusive(Exclusive), withFileLock)
import System.FilePath
import System.IO.Temp (withTempDirectory)
import System.Process

data HTTPFailure = HTTPFailure Status String deriving Show
instance Exception HTTPFailure
abort :: Status -> String -> IO a
abort status = throwIO . HTTPFailure status

data Engine = Engine
  { root :: FilePath
  , aliases :: Map.Map String String
  , gitVersion :: String
  , gitEnv :: [(String, String)]
  }

data Depth = Shallow | Full deriving Eq
type Oid = String
type Resolver = String -> IO Oid

data Change = Change Oid Oid
data Step = Step String Value [Change]

bytes :: String -> BS.ByteString
bytes = TE.encodeUtf8 . T.pack

digest :: BS.ByteString -> String
digest = concatMap hexByte . BS.unpack . SHA.hash
  where
    hexByte b = let s = showHex b "" in if length s == 1 then '0':s else s

trimEnd :: String -> String
trimEnd = dropWhileEnd (\c -> c == '\n' || c == '\r')

newEngine :: FilePath -> [(String,String)] -> IO Engine
newEngine dir entries = do
  mapM_ (createDirectoryIfMissing True . (dir </>)) ["repos", "locks", "snapshots"]
  version <- trimEnd <$> readProcess "git" ["--version"] ""
  environ <- getEnvironment
  let vars = [ ("GIT_CONFIG_NOSYSTEM","1"), ("GIT_CONFIG_GLOBAL","/dev/null")
             , ("GIT_ATTR_NOSYSTEM","1"), ("GIT_TERMINAL_PROMPT","0")
             , ("GIT_ALLOW_PROTOCOL","https:http:ssh:file"), ("LC_ALL","C") ]
          ++ filter (\(k,_) -> not ("GIT_" `isPrefixOf` k) && k /= "LC_ALL") environ
  pure (Engine dir (Map.fromList entries) version vars)

gitProcess :: Engine -> FilePath -> [String] -> CreateProcess
gitProcess e repo args =
  (proc "git" (["--no-replace-objects", "-c", "core.hooksPath=/dev/null",
                   "-c", "gc.auto=0", "-C", repo] ++ args)) { env = Just (gitEnv e) }

gitRaw :: Engine -> FilePath -> [String] -> IO (ExitCode,String,String)
gitRaw e repo args = readCreateProcessWithExitCode (gitProcess e repo args) ""

git :: Engine -> FilePath -> [String] -> IO String
git e repo args = do
  (code,out,err) <- gitRaw e repo args
  case code of
    ExitSuccess -> pure (trimEnd out)
    _ -> abort status500 ("git " ++ unwords (take 1 args) ++ " failed: " ++ take 4096 err)

remoteOf :: Engine -> Source -> IO String
remoteOf _ (GitHub a b) = pure ("https://github.com/" ++ a ++ "/" ++ b ++ ".git")
remoteOf _ (GitLab a b) = pure ("https://gitlab.com/" ++ a ++ "/" ++ b ++ ".git")
remoteOf e (Alias name) = maybe (abort status404 ("unknown repository alias: " ++ name))
                                pure (Map.lookup name (aliases e))

-- A failed initialization leaves the cache path available for the next request.
initRepo :: Engine -> String -> FilePath -> IO ()
initRepo e remote repo = do
  exists <- doesDirectoryExist repo
  unless exists $ withTempDirectory (takeDirectory repo) ".repo-" $ \tmp -> do
    _ <- git e tmp ["init","--bare","--object-format=sha1","."]
    _ <- git e tmp ["remote","add","origin",remote]
    -- A snapshot represents the Git tree. Override archive attributes that could
    -- drop files or rewrite blob contents during export.
    writeFile (tmp </> "info/attributes")
      "* -export-ignore -export-subst -text !eol !crlf -ident !filter !working-tree-encoding\n"
    renameDirectory tmp repo

fetch :: Depth -> Engine -> FilePath -> String -> String -> IO Oid
fetch depth e repo remote src = do
  let dst = "refs/compose/" ++ digest (bytes (remote ++ "\n" ++ src))
      opts = ["--depth=1" | depth == Shallow]
  (code,_,msg) <- gitRaw e repo (["fetch","--no-tags","--no-write-fetch-head"] ++ opts ++ [remote,"+" ++ src ++ ":" ++ dst])
  unless (code == ExitSuccess) $
    abort status502 ("could not fetch " ++ src ++ ": " ++ take 4096 msg)
  git e repo ["rev-parse","--verify",dst ++ "^{commit}"]

-- Each request has its own memo table. A branch used twice in one recipe
-- resolves to the same commit, even if the remote advances between steps.
memoize :: Ord k => (k -> IO v) -> IO (k -> IO v)
memoize action = do
  cache <- newIORef Map.empty
  pure $ \key -> do
    known <- Map.lookup key <$> readIORef cache
    case known of
      Just value -> pure value
      Nothing -> do
        value <- action key
        modifyIORef' cache (Map.insert key value)
        pure value

resolver :: Depth -> Engine -> FilePath -> String -> IO Resolver
resolver depth e repo remote = memoize $ \name ->
  if isOid name then do
    (code,out,_) <- gitRaw e repo ["rev-parse","--verify",name ++ "^{commit}"]
    if code == ExitSuccess then pure (trimEnd out) else fetch depth e repo remote name
  else do
    let ref = case stripPrefix "tag:" name of
          Just tag -> "refs/tags/" ++ tag
          Nothing -> "refs/heads/" ++ name
    (code,_,_) <- gitRaw e repo ["check-ref-format",ref]
    when (code /= ExitSuccess) (abort status400 ("invalid Git ref: " ++ name))
    fetch depth e repo remote ref

api :: String -> (Value -> Parser a) -> IO a
api url parser = do
  let github = "https://api.github.com/" `isPrefixOf` url
  token <- if github
    then (<|>) <$> lookupEnv "TREEWEAVE_GITHUB_TOKEN" <*> lookupEnv "FLAKE_COMPOSE_GITHUB_TOKEN"
    else pure Nothing
  let auth = case token of { Just t | not (null t) -> Just t; _ -> Nothing }
  when (maybe False (any (`elem` ("\r\n" :: String))) auth) $
    abort status500 "invalid newline in TREEWEAVE_GITHUB_TOKEN"
  let headers = maybe [] (const ["--header","@-"]) auth
      input = maybe "" (\t -> "Authorization: Bearer " ++ t ++ "\n") auth
  (code,out,msg) <- readProcessWithExitCode "curl"
    (["--disable","--fail-with-body","--silent","--show-error","--connect-timeout","15",
      "--max-time","60","--user-agent","treeweave/0.1"] ++ headers ++ [url]) input
  unless (code == ExitSuccess) $
    if github && "rate limit" `isInfixOf` map toLower out
      then abort status429 "GitHub API rate limit reached; set TREEWEAVE_GITHUB_TOKEN when starting the daemon, or use delta/OLD/TIP"
      else abort status502 ("forge metadata: " ++ trimEnd msg)
  case eitherDecodeStrict' (bytes out) >>= parseEither parser of
    Right answer -> pure answer
    Left err -> abort status502 ("unexpected forge metadata: " ++ take 512 err)

commitId :: String -> Parser Oid
commitId s | isOid s = pure s
           | otherwise = fail "expected a full lowercase commit ID"

uniqueBase :: Engine -> FilePath -> Oid -> Oid -> IO Oid
uniqueBase e repo a b = do
  (c,out,_) <- gitRaw e repo ["merge-base","--all",a,b]
  case (c,words out) of
    (ExitSuccess,[base]) -> pure base
    _ -> abort status422 "PR has no unique merge base; use delta/OLD/TIP to select one explicitly"

-- For a review, replay the change from its merge base to its head. This lets
-- a client backport the review without bringing along intervening target commits.
prBounds :: Engine -> FilePath -> Source -> Resolver -> String -> IO (Oid,Oid)
prBounds e repo source resolve n = case source of
  GitHub a b -> do
    let endpoint = "https://api.github.com/repos/" ++ a ++ "/" ++ b
    (target,headId) <- api (endpoint ++ "/pulls/" ++ n) $
      withObject "PR" $ \o -> do
        t <- o .: "base" >>= (.: "sha")
        h <- o .: "head" >>= (.: "sha")
        (,) <$> commitId t <*> commitId h
    base <- api (endpoint ++ "/compare/" ++ target ++ "..." ++ headId ++ "?per_page=1") $
      withObject "comparison" $ \o -> o .: "merge_base_commit" >>= (.: "sha") >>= commitId
    (,) <$> resolve base <*> resolve headId
  GitLab a b -> do
    (base,tip) <- api ("https://gitlab.com/api/v4/projects/" ++ a ++ "%2F" ++ b ++ "/merge_requests/" ++ n) $
      withObject "MR" $ \o -> do
        refs <- o .: "diff_refs"
        (,) <$> (refs .: "base_sha" >>= commitId) <*> (refs .: "head_sha" >>= commitId)
    (,) <$> resolve base <*> resolve tip
  Alias _ -> do
    remote <- remoteOf e source
    preview <- fetch Full e repo remote ("refs/pull/" ++ n ++ "/merge")
    parents <- words <$> git e repo ["show","-s","--format=%P",preview]
    case parents of
      [target,tip] -> do
        base <- uniqueBase e repo target tip
        pure (base,tip)
      _ -> abort status422 "expected two parents on the PR preview ref; use delta/OLD/TIP"

-- A depth-one fetch hides parents from history walks. The commit object still
-- contains their IDs, and its message may contain arbitrary bytes.
commitParents :: Engine -> FilePath -> Oid -> IO [Oid]
commitParents e repo tip =
  withCreateProcess ((gitProcess e repo ["cat-file","commit",tip]) { std_out = CreatePipe }) $
    \_ stdoutPipe _ child -> case stdoutPipe of
      Nothing -> abort status500 "could not read commit headers"
      Just h -> do
        raw <- BS.hGetContents h
        code <- waitForProcess child
        unless (code == ExitSuccess) $ abort status500 ("could not read commit " ++ tip)
        let headers = takeWhile (not . BS.null) (B8.lines raw)
        pure [B8.unpack p | line <- headers, ["parent",p] <- [B8.words line]]

resolveOp :: Engine -> FilePath -> Source -> Resolver -> Op -> IO Step
resolveOp e repo src resolve op = case op of
  Pick name -> do
    tip <- resolve name
    parents <- commitParents e repo tip
    base <- case parents of
      [parent] -> resolve parent
      [] -> git e repo ["hash-object","-w","-t","tree","--stdin"]
      _ -> abort status422 "pick of a merge needs a mainline; use delta/PARENT/MERGE"
    pure (Step "pick" (object ["commit" .= tip]) [Change base tip])
  Delta a b -> do
    base <- resolve a
    tip <- resolve b
    pure (Step "delta" (object []) [Change base tip])
  PrDelta n -> do
    (base,tip) <- prBounds e repo src resolve n
    pure (Step "pr-delta" (object ["number" .= n]) [Change base tip])
  Rebase a b -> do
    old <- resolve a
    tip <- resolve b
    rows <- map words . lines <$> git e repo ["rev-list","--first-parent","--reverse","--parents",old ++ ".." ++ tip]
    let walk prev [] | prev == tip = Right []
        walk prev ([c,p]:rest) | p == prev = (Change p c :) <$> walk c rest
        walk _ _ = Left "rebase requires OLD..TIP to be a linear chain; use delta/OLD/TIP for its net change"
    changes <- either (abort status422) pure (walk old rows)
    pure (Step "rebase" (object ["old" .= old,"tip" .= tip]) changes)

stepJSON :: (Source,Step) -> Value
stepJSON (source, Step op detail changes) = object
  ["source" .= sourceName source, "op" .= op, "details" .= detail,
   "changes" .= [object ["from" .= a, "to" .= b] | Change a b <- changes]]

applyStep :: Engine -> FilePath -> Oid -> (Int,Step) -> IO Oid
applyStep e repo current (index, Step op _ changes) = foldM apply current changes
  where
    apply ours (Change old tip) = do
      -- Replay old..tip onto the accumulated tree. The explicit base also works
      -- when an earlier step produced a tree with no commit history.
      (code,out,err) <- gitRaw e repo
        ["merge-tree","--write-tree","--name-only","--no-messages","--merge-base=" ++ old,ours,tip]
      case (code,lines out) of
        (ExitSuccess,[tree]) | isOid tree -> pure tree
        (ExitFailure 1,_:paths) -> abort status409 $ unlines
          (("conflict at step " ++ show index ++ " (" ++ op ++ "), applying " ++ old ++ ".." ++ tip) : paths)
        _ -> abort status500 ("git merge-tree failed: " ++ take 4096 (out ++ err))

snapshotFile :: Engine -> String -> File -> FilePath
snapshotFile e key f = root e </> "snapshots" </> key </> fileName f

compose :: Engine -> Recipe -> IO String
compose e (Recipe src base ops) = do
  remote <- remoteOf e src
  let needsHistory (_, Rebase _ _) = True
      needsHistory (donor, PrDelta _) = case fromMaybe src donor of { Alias _ -> True; _ -> False }
      needsHistory _ = False
      -- Keep separate mirrors so shallow boundaries cannot truncate a rebase.
      depth = if any needsHistory ops then Full else Shallow
      repoKey = digest (bytes remote) ++ if depth == Full then "-history" else "-shallow"
      repo = root e </> "repos" </> repoKey
  withFileLock (root e </> "locks" </> repoKey) Exclusive $ \_ -> do
    initRepo e remote repo
    getResolver <- memoize $ \source -> remoteOf e source >>= resolver depth e repo
    baseResolver <- getResolver src
    start <- baseResolver base
    resolveStep <- memoize $ \(donor,op) -> do
      resolve <- getResolver donor
      s <- resolveOp e repo donor resolve op
      pure (donor,s)
    steps <- mapM (\(donor,op) -> resolveStep (fromMaybe src donor,op)) ops
    let plan = object ["schema" .= (1::Int), "git" .= gitVersion e, "source" .= sourceName src,
                       "base" .= start, "steps" .= map stepJSON steps]
        -- Distinct recipes can yield the same tree. Pin the plan so the manifest
        -- retains the exact donor revisions that produced this snapshot.
        key = digest (BL.toStrict (encode plan))
        dest = takeDirectory (snapshotFile e key Archive)
    withFileLock (root e </> "locks" </> ("snapshot-" ++ key)) Exclusive $ \_ -> do
      exists <- doesDirectoryExist dest
      unless exists $ withTempDirectory (takeDirectory dest) ".snapshot-" $ \tmp -> do
        baseTree <- git e repo ["rev-parse",start ++ "^{tree}"]
        tree <- foldM (applyStep e repo) baseTree (zip [1..] (map snd steps))
        timestamp <- git e repo ["show","-s","--format=%ct",start]
        _ <- git e repo ["archive","--format=tar.gz","--mtime=@" ++ timestamp,"--prefix=source/",
                         "--output=" ++ (tmp </> fileName Archive),tree]
        BL.writeFile (tmp </> fileName Manifest) (encode (object
          ["id" .= key, "tree" .= tree, "plan" .= plan]) <> "\n")
        renameDirectory tmp dest
    pure key
