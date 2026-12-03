{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import Control.Exception (Handler(..), IOException, catches, displayException)
import Control.Monad (unless, void)
import qualified Data.ByteString.Char8 as B
import qualified Data.ByteString.Lazy as L
import Data.List (nub)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Engine
import Network.HTTP.Types
import Network.Wai
import Network.Wai.Handler.Warp
import Options.Applicative
import Recipe
import System.Directory
import System.Exit (die)
import System.FilePath (isAbsolute, (</>))
import System.IO (hPutStrLn, stderr)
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

plain :: Status -> String -> Response
plain status msg = responseLBS status [(hContentType,"text/plain; charset=utf-8"),(hCacheControl,"no-store")]
  (L.fromStrict (TE.encodeUtf8 (T.pack (msg ++ "\n"))))

app :: Engine -> Int -> Application
app engine port req respond
  | requestHeaderHost req `notElem` map Just hosts =
      respond (plain status400 "use the loopback address for this daemon")
  | lookup "Origin" hdrs /= Nothing || lookup "Sec-Fetch-Site" hdrs == Just "cross-site" =
      respond (plain status403 "cross-origin browser requests are disabled")
  | requestMethod req `notElem` [methodGet, methodHead] =
      respond (responseLBS status405 [("Allow","GET, HEAD")] "")
  | pathInfo req == ["health"] = respond (plain status200 "ok")
  | otherwise = do
      response <- handle `catches` [Handler httpFailure, Handler ioFailure]
      respond response
  where
    hdrs = requestHeaders req
    authority = B.pack ("127.0.0.1:" ++ show port)
    hosts = [authority,B.pack ("localhost:" ++ show port)] ++ ["localhost" | port == 80] ++ ["127.0.0.1" | port == 80]
    httpFailure (HTTPFailure status msg) = pure (plain status msg)
    ioFailure :: IOException -> IO Response
    ioFailure ex = do
      hPutStrLn stderr ("treeweave: " ++ displayException ex)
      pure (plain status500 "local cache or process error; see daemon stderr")
    handle = case parseRoute (map T.unpack (pathInfo req)) of
      Left err -> pure (plain status400 err)
      Right (Snapshot key f) -> serve key f True
      Right (Compose recipe f) -> do
        key <- compose engine recipe
        serve key f False
    serve key f immutable = do
      let path = snapshotFile engine key f
          url = "http://" <> authority <> "/v1/snapshots/" <> B.pack key <> "/" <> B.pack (fileName f)
          cache = if immutable then "public, max-age=31536000, immutable" else "no-cache"
          mime = case f of { Archive -> "application/gzip"; Manifest -> "application/json" }
          -- Clients can pin the same bytes even after a branch in the recipe moves.
          headers = [(hContentType,mime),(hCacheControl,cache)] ++
            [("Link","<" <> url <> ">; rel=\"immutable\"") | not immutable && f == Archive]
      present <- doesFileExist path
      pure $ if present then responseFile status200 headers path Nothing else plain status404 "snapshot not found"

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
  engine <- newEngine cacheDir entries
  hPutStrLn stderr ("treeweave listening on http://127.0.0.1:" ++ show port ++ " (cache " ++ cacheDir ++ ")")
  runSettings (setHost "127.0.0.1" $ setPort port $ setTimeout 7200 defaultSettings) (app engine port)
