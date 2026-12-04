{-# LANGUAGE DataKinds, OverloadedStrings, ScopedTypeVariables #-}
module Main (main) where

import Api
import Control.Exception (IOException, displayException, throwIO)
import qualified Control.Exception as E
import Control.Monad (unless, void)
import Control.Monad.IO.Class (liftIO)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as B
import Data.List (nub)
import qualified Data.Text as T
import Docs (docsPage)
import Engine
import Network.HTTP.Types
import Network.Wai
import Network.Wai.Handler.Warp
import Options.Applicative
import Recipe
import Servant
  ( (:<|>)(..), Context(..), ErrorFormatters(..), Handler, Proxy(..), Server, ServerError
  , SourceIO, addHeader, defaultErrorFormatters, safeLink, serveWithContext, throwError, toUrlPiece )
import Servant.Server.Internal.ServerError (responseServerError)
import qualified Servant.Types.SourceT as S
import System.Directory
import System.Exit (die)
import System.FilePath (isAbsolute, (</>))
import System.IO (IOMode(ReadMode), hPutStrLn, stderr, withFile)
import System.Posix.Files (setFileCreationMask)

data Options = Options Int (Maybe FilePath) [(String,String)]

options :: Parser Options
options = Options
  <$> option (eitherReader port) (long "port" <> metavar "PORT" <> value 7419 <> showDefault <> help "Loopback TCP port")
  <*> optional (strOption (long "cache" <> metavar "DIR" <> help "Cache directory (default: XDG_CACHE_HOME/treeweave)"))
  <*> many (option (eitherReader alias) (long "repo" <> metavar "NAME=URL" <> help "Trusted repository URL or absolute local path; repeatable"))
  where
    port s = case reads s of
      [(p,"")] | p > 0 && p <= 65535 -> Right p
      _ -> Left "port must be between 1 and 65535"
    alias s = case break (== '=') s of
      (name,'=':url) | validName name && not (null url) &&
        (isAbsolute url || any (`T.isPrefixOf` T.pack url) ["https://","http://","ssh://","file://"]) -> Right (name,url)
      _ -> Left "expected NAME=URL or NAME=/absolute/path"

-- | Reject what a browser on another site could send, and every method but GET
-- and HEAD, before routing.
loopbackOnly :: Int -> Middleware
loopbackOnly port app req respond
  | requestHeaderHost req `notElem` map Just hosts =
      respond (responseServerError (plainError status400 "use the loopback address for this daemon"))
  | lookup "Origin" hdrs /= Nothing || lookup "Sec-Fetch-Site" hdrs == Just "cross-site" =
      respond (responseServerError (plainError status403 "cross-origin browser requests are disabled"))
  | requestMethod req `notElem` [methodGet, methodHead] =
      respond (responseLBS status405 [("Allow","GET, HEAD")] "")
  | otherwise = app req respond
  where
    hdrs = requestHeaders req
    hosts = [B.pack ("127.0.0.1:" ++ show port),B.pack ("localhost:" ++ show port)]
      ++ ["localhost" | port == 80] ++ ["127.0.0.1" | port == 80]

errorFormatters :: ErrorFormatters
errorFormatters = defaultErrorFormatters
  { notFoundErrorFormatter = const (plainError status404 "not found; see /docs for the URL grammar")
  , urlParseErrorFormatter = \_ _ msg -> plainError status400 msg
  }

-- | Engine failures become plain-text errors. Other IO failures are logged and
-- reported as 500.
engineIO :: forall a. IO a -> Handler a
engineIO io = liftIO ((Right <$> io) `E.catches` [E.Handler failure, E.Handler ioFailure])
  >>= either throwError pure
  where
    failure :: HTTPFailure -> IO (Either ServerError a)
    failure (HTTPFailure status msg) = pure (Left (plainError status msg))
    ioFailure :: IOException -> IO (Either ServerError a)
    ioFailure ex = do
      hPutStrLn stderr ("treeweave: " ++ displayException ex)
      pure (Left (plainError status500 "local cache or process error; see daemon stderr"))

-- Published snapshots never change, so the size read before streaming matches
-- the bytes sent.
fileSource :: FilePath -> SourceIO BS.ByteString
fileSource path = S.SourceT $ \k -> withFile path ReadMode $ \h ->
  k (S.fromActionStep BS.null (BS.hGetSome h 65536))

server :: Engine -> Int -> DocPage -> Server Api
server engine port docs = pure (addHeader NoStore Ok) :<|> pure docs :<|> (snapshot :<|> recipe)
  where
    snapshot (SnapshotId key) = immutable key Archive :<|> immutable key Manifest
    immutable key f = do
      (size, body) <- open key f
      pure (addHeader Immutable (addHeader size body))
    recipe r = archive :<|> manifest
      where
        archive = do
          key <- engineIO (compose engine r)
          (size, body) <- open key Archive
          pure (addHeader Revalidate (addHeader (snapshotLink key) (addHeader size body)))
        manifest = do
          key <- engineIO (compose engine r)
          (size, body) <- open key Manifest
          pure (addHeader Revalidate (addHeader size body))
    open key f = engineIO $ do
      let path = snapshotFile engine key f
      present <- doesFileExist path
      unless present (throwIO (HTTPFailure status404 "snapshot not found"))
      size <- getFileSize path
      pure (ByteCount size, fileSource path)
    -- Clients pin these bytes with this URL even after a branch in the recipe moves.
    snapshotLink key = SnapshotLink ("<http://127.0.0.1:" <> T.pack (show port) <> "/"
      <> toUrlPiece (safeLink (Proxy :: Proxy Api) (Proxy :: Proxy SnapshotArchiveLink) (SnapshotId key))
      <> ">; rel=\"immutable\"")

-- Fresh installs use the new name. An existing cache holds snapshots that
-- clients may have pinned, so upgrades continue serving it in place.
defaultCache :: IO FilePath
defaultCache = do
  current <- getXdgDirectory XdgCache "treeweave"
  previous <- getXdgDirectory XdgCache "flake-compose"
  hasCurrent <- doesDirectoryExist current
  hasPrevious <- doesDirectoryExist (previous </> "snapshots")
  pure (if hasPrevious && not hasCurrent then previous else current)

main :: IO ()
main = do
  Options port cache entries <- execParser (info (options <**> helper) (fullDesc <>
    progDesc "Compose Git revisions and serve source archives on 127.0.0.1"))
  unless (length entries == length (nub (map fst entries))) (die "duplicate repository alias")
  void (setFileCreationMask 0o077)
  cacheDir <- maybe defaultCache makeAbsolute cache
  docs <- either (die . ("could not render /docs: " ++)) pure docsPage
  engine <- newEngine cacheDir entries
  hPutStrLn stderr ("treeweave listening on http://127.0.0.1:" ++ show port ++ " (cache " ++ cacheDir ++ ")")
  runSettings (setHost "127.0.0.1" $ setPort port $ setTimeout 7200 defaultSettings)
    (loopbackOnly port (serveWithContext (Proxy :: Proxy Api) (errorFormatters :. EmptyContext) (server engine port docs)))
