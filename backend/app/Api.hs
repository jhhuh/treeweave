{-# LANGUAGE DataKinds, FlexibleContexts, FlexibleInstances, MultiParamTypeClasses,
             OverloadedStrings, ScopedTypeVariables, TypeFamilies, TypeOperators,
             UndecidableInstances #-}
-- | The HTTP surface as one Servant type. Main's handlers are checked against it.
module Api
  ( Api, SnapshotArchiveLink
  , Gzip, JsonFile, Ok(..)
  , Immutable(..), Revalidate(..), NoStore(..), SnapshotLink(..), ByteCount(..)
  , SnapshotId(..), RecipePath, plainError
  , DocPage(..), HTML, recipeGrammar
  ) where

import Control.Lens ((&), (<>~))
import Data.Bifunctor (bimap)
import Data.ByteString (ByteString)
import qualified Data.ByteString.Char8 as B8
import qualified Data.ByteString.Lazy as BL
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Network.HTTP.Media ((//), (/:))
import Network.HTTP.Types (Status, hCacheControl, hContentType, status400, statusCode, statusMessage)
import Network.Wai (pathInfo)
import Recipe (Recipe, parseRecipe, snapshotKey)
import Servant
import Servant.Docs
  ( DocCapture(..), DocIntro(..), HasDocs(..), ToCapture(..), ToSample(..), captures, path, singleSample )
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

data HTML
instance Accept HTML where contentType _ = "text" // "html" /: ("charset", "utf-8")
newtype DocPage = DocPage Text
instance MimeRender HTML DocPage where mimeRender _ (DocPage t) = BL.fromStrict (TE.encodeUtf8 t)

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
  :<|> "docs" :> Get '[HTML] DocPage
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

-- Samples for the /docs page: header values and bodies as clients see them.
instance ToSample Immutable where toSamples _ = singleSample Immutable
instance ToSample Revalidate where toSamples _ = singleSample Revalidate
instance ToSample NoStore where toSamples _ = singleSample NoStore
instance ToSample SnapshotLink where
  toSamples _ = singleSample (SnapshotLink "<http://127.0.0.1:7419/v1/snapshots/ID/source.tar.gz>; rel=\"immutable\"")
instance ToSample ByteCount where toSamples _ = singleSample (ByteCount 1048576)
instance ToSample Ok where toSamples _ = singleSample Ok
instance ToSample DocPage where toSamples _ = singleSample (DocPage "<!DOCTYPE html> … this page …")
instance ToCapture (Capture "id" SnapshotId) where
  toCapture _ = DocCapture "id" "64-character lowercase hex snapshot ID, as named by a recipe's Link header"

instance HasDocs api => HasDocs (RecipePath :> api) where
  docsFor _ (endpoint, action) = docsFor (Proxy :: Proxy api) (endpoint', action')
    where
      endpoint' = endpoint & path <>~ ["SOURCE", "base", "REV[/OP...]"]
      action' = action & captures <>~
        [ DocCapture "SOURCE" "`github/OWNER/REPO`, `gitlab/GROUP/REPO`, or `repo/NAME` for an alias given with `--repo NAME=URL`"
        , DocCapture "REV" "base revision: a branch, `tag:NAME`, or a full 40-character lowercase commit ID; write `~` for `/` in a branch name"
        , DocCapture "OP" "zero or more operations applied in order; see Recipe grammar"
        ]

-- | Hand-written: the grammar is checked by Recipe.parseRecipe, not by the type.
recipeGrammar :: DocIntro
recipeGrammar = DocIntro "Recipe grammar"
  [ "A recipe URL is `/v1/SOURCE/base/REV[/OP...]/FILE`. Operations apply to the accumulated tree in order. Each resolves its revisions in the base SOURCE unless it is prefixed with `from/SOURCE/`."
  , unlines
      [ "- `pick/REV`: apply the change between the commit's parent and the commit. A root commit uses the empty tree. For a merge commit, use `delta/PARENT/MERGE`."
      , "- `delta/OLD/TIP`: apply the net change from OLD to TIP in one three-way merge."
      , "- `rebase/OLD/TIP`: replay the commits after OLD through TIP, oldest first. The range must be linear."
      , "- `pr-delta/N`: apply GitHub PR or GitLab MR N from its merge base to its head. For an alias, the remote must publish `refs/pull/N/merge`."
      , "- `from/SOURCE/OP`: resolve this one operation's revisions or review number in SOURCE."
      ]
  , "Branches, tags and reviews can move between requests. The archive response's `Link` header names the snapshot URL for the exact bytes served."
  ]
