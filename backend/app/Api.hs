{-# LANGUAGE DataKinds, FlexibleContexts, FlexibleInstances, MultiParamTypeClasses,
             OverloadedStrings, ScopedTypeVariables, TypeFamilies, TypeOperators,
             UndecidableInstances #-}
-- | The HTTP surface as one Servant type. Main's handlers are checked against it.
module Api
  ( Api, SnapshotArchiveLink
  , Gzip, JsonFile, Ok(..)
  , Immutable(..), Revalidate(..), NoStore(..), SnapshotLink(..), ByteCount(..)
  , SnapshotId(..), RecipePath, plainError
  ) where

import Data.Bifunctor (bimap)
import Data.ByteString (ByteString)
import qualified Data.ByteString.Char8 as B8
import qualified Data.ByteString.Lazy as BL
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Network.HTTP.Media ((//))
import Network.HTTP.Types (Status, hCacheControl, hContentType, status400, statusCode, statusMessage)
import Network.Wai (pathInfo)
import Recipe (Recipe, parseRecipe, snapshotKey)
import Servant
import Servant.Server.Internal
  ( MkContextWithErrorFormatter, Router'(RawRouter), RouteResult(Fail), addCapture
  , delayedFailFatal, mkContextWithErrorFormatter, runRouterEnv )

-- Files written by Engine are served as stored.
data Gzip
instance Accept Gzip where contentType _ = "application" // "gzip"
instance MimeRender Gzip ByteString where mimeRender _ = BL.fromStrict

data JsonFile
instance Accept JsonFile where contentType _ = "application" // "json"
instance MimeRender JsonFile ByteString where mimeRender _ = BL.fromStrict

data Ok = Ok
instance MimeRender PlainText Ok where mimeRender _ _ = "ok\n"

-- Each Cache-Control value is fixed by its type.
data Immutable = Immutable
instance ToHttpApiData Immutable where toUrlPiece _ = "public, max-age=31536000, immutable"
data Revalidate = Revalidate
instance ToHttpApiData Revalidate where toUrlPiece _ = "no-cache"
data NoStore = NoStore
instance ToHttpApiData NoStore where toUrlPiece _ = "no-store"

newtype SnapshotLink = SnapshotLink Text
instance ToHttpApiData SnapshotLink where toUrlPiece (SnapshotLink t) = t

-- Warp does not chunk a stream that carries Content-Length.
newtype ByteCount = ByteCount Integer
instance ToHttpApiData ByteCount where toUrlPiece (ByteCount n) = T.pack (show n)

newtype SnapshotId = SnapshotId String
instance FromHttpApiData SnapshotId where
  parseUrlPiece = bimap T.pack SnapshotId . snapshotKey . T.unpack
instance ToHttpApiData SnapshotId where toUrlPiece (SnapshotId key) = T.pack key

type FileStream ct hs = Stream 'GET 200 NoFraming ct (Headers hs (SourceIO ByteString))
type ContentLength = Header "Content-Length" ByteCount

type SnapshotArchive = "source.tar.gz" :> FileStream Gzip '[Header "Cache-Control" Immutable, ContentLength]
type SnapshotManifest = "recipe.json" :> FileStream JsonFile '[Header "Cache-Control" Immutable, ContentLength]
-- A recipe URL moves with its branches. Link names the snapshot that holds these bytes.
type RecipeArchive = "source.tar.gz"
  :> FileStream Gzip '[Header "Cache-Control" Revalidate, Header "Link" SnapshotLink, ContentLength]
type RecipeManifest = "recipe.json" :> FileStream JsonFile '[Header "Cache-Control" Revalidate, ContentLength]

-- Parameterised so the result nests to the right, as Servant requires.
type Snapshot api = "snapshots" :> Capture "id" SnapshotId :> api
type SnapshotArchiveLink = "v1" :> Snapshot SnapshotArchive

type Api =
       "health" :> Get '[PlainText] (Headers '[Header "Cache-Control" NoStore] Ok)
  :<|> "v1" :> (    Snapshot (SnapshotArchive :<|> SnapshotManifest)
               :<|> RecipePath :> (RecipeArchive :<|> RecipeManifest))

-- | Every error body is one line of plain text that clients must not cache.
plainError :: Status -> String -> ServerError
plainError status msg = ServerError
  { errHTTPCode = statusCode status
  , errReasonPhrase = B8.unpack (statusMessage status)
  , errBody = BL.fromStrict (TE.encodeUtf8 (T.pack (msg ++ "\n")))
  , errHeaders = [(hContentType, "text/plain; charset=utf-8"), (hCacheControl, "no-store")]
  }

-- | Every remaining path segment but the last, parsed by Recipe.parseRecipe.
-- Servant's captures take one segment or all of them; a recipe has variable
-- length and is followed by a file name.
data RecipePath

instance (HasServer api context, HasContextEntry (MkContextWithErrorFormatter context) ErrorFormatters)
    => HasServer (RecipePath :> api) context where
  type ServerT (RecipePath :> api) m = Recipe -> ServerT api m

  hoistServerWithContext _ pc nt server = hoistServerWithContext (Proxy :: Proxy api) pc nt . server

  route _ context delayed = RawRouter $ \env request reply ->
    case pathInfo request of
      [] -> reply (Fail (notFound request))
      segments -> runRouterEnv notFound sub (init segments, env)
                    request { pathInfo = [last segments] } reply
    where
      notFound = notFoundErrorFormatter (getContextEntry (mkContextWithErrorFormatter context))
      sub = route (Proxy :: Proxy api) context $ addCapture delayed $ \segments ->
        either (delayedFailFatal . plainError status400) pure (parseRecipe (map T.unpack segments))
