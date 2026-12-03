# Servant API type + generated /docs — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Define treeweave's HTTP surface as one Servant API type, keeping every existing URL and header byte-compatible, and serve an HTML page generated from that type at `GET /docs`.

**Architecture:**
- `Api.hs` holds the type, the content types, and the header value types, whose values are fixed by type.
- It also holds a custom `RecipePath` combinator: every segment but the last, parsed by `Recipe.parseRecipe`.
- `Main.hs` supplies the handlers and a WAI middleware for the loopback, Origin and method guards.
- `Docs.hs` renders servant-docs Markdown to HTML with `commonmark` at startup.
- `Engine.hs` is untouched.

**Tech Stack:** GHC 9.10.3, servant/servant-server 0.20.3, servant-docs 0.13.1, commonmark 0.2.6.1, warp, Nix flake; Python integration test.

Spec: `artifacts/spec_2026-12-04_servant-api.md`.

## Global Constraints

- Existing recipe URLs (`/v1/SOURCE/base/REV[/OP...]/{source.tar.gz,recipe.json}`) and snapshot URLs (`/v1/snapshots/ID/...`) keep working, with the same snapshot IDs and archive bytes.
- `Link` header value: exactly `<http://127.0.0.1:PORT/v1/snapshots/KEY/source.tar.gz>; rel="immutable"`, and only on the recipe archive.
- Cache-Control: recipe files `no-cache`; snapshot files `public, max-age=31536000, immutable`; errors `no-store`.
- Error bodies: `msg ++ "\n"`, `Content-Type: text/plain; charset=utf-8`.
- Guards unchanged: wrong Host → 400, `Origin` or `Sec-Fetch-Site: cross-site` → 403, non-GET/HEAD → 405 with `Allow: GET, HEAD` and empty body.
- Each new Haskell dependency goes in both `backend/treeweave.cabal` `build-depends` and `flake.nix` `executableHaskellDepends`; each new module goes in `other-modules`.
- `git add` new files before any `nix build` / `nix flake check` (flakes see only tracked files).
- Commits end with the session's `Co-Authored-By` / `Claude-Session` trailers. Push after each commit.
- Build/test loop: `nix develop -c bash -c 'cd backend && cabal build -v0 && cd .. && python3 test/integration.py --executable "$(cd backend && cabal list-bin treeweave)"'`. Save logs to `artifacts/logs/`.

## File map

| File | Change |
| --- | --- |
| `test/integration.py` | `fetch` gains a `headers` argument. New `wire_checks` pins headers and guards. Later: 404 and `/docs` checks. |
| `backend/app/Recipe.hs` | Export `parseRecipe` and `snapshotKey`; remove `parseRoute`/`Route` (orphaned by Task 2). |
| `backend/app/Api.hs` (new) | API type, content types, header types, `SnapshotId`, `RecipePath` (`HasServer`, later `HasDocs`), `plainError`, doc samples and the grammar text. |
| `backend/app/Docs.hs` (new, Task 3) | `docsPage`, overview intro, orphan `HasDocs` for streams with headers, HTML template. |
| `backend/app/Main.hs` | Rewritten around `serveWithContext`; CLI and `defaultCache` unchanged. |
| `backend/treeweave.cabal`, `flake.nix` | New deps and modules. |
| `Procfile`, `.gitignore` | Task 3: overmind entry for the daemon; ignore `.overmind.sock`. |
| `README.md`, `CLAUDE.md`, `artifacts/devlog.md` | Task 4. |

---

### Task 1: Pin today's wire behaviour in the integration test

**Files:**
- Modify: `test/integration.py`

**Interfaces:**
- Produces: `fetch(url, method="GET", headers=None)`; `wire_checks(base, port, url, pinned)`.

- [ ] **Step 1: Let `fetch` send headers.** Replace the existing `fetch`:

```python
def fetch(url, method="GET", headers=None):
    request = urllib.request.Request(url, method=method, headers=headers or {})
    try:
        with urllib.request.urlopen(request, timeout=30) as r:
            return r.status, r.headers, r.read()
    except urllib.error.HTTPError as err:
        return err.code, err.headers, err.read()
```

- [ ] **Step 2: Add `wire_checks` after `immutable()`:**

```python
def wire_checks(base, port, url, pinned):
    """Headers and guard responses that must survive changes to the router."""
    key = pinned.split("/")[-2]
    immutable_cache = "public, max-age=31536000, immutable"
    files = {
        url: ("application/gzip", "no-cache"),
        url.replace("source.tar.gz", "recipe.json"): ("application/json", "no-cache"),
        pinned: ("application/gzip", immutable_cache),
        pinned.replace("source.tar.gz", "recipe.json"): ("application/json", immutable_cache),
    }
    for u, (mime, cache) in files.items():
        code, headers, body = fetch(u)
        assert code == 200, (u, code, body[:200])
        assert headers["Content-Type"] == mime, (u, headers["Content-Type"])
        assert headers["Cache-Control"] == cache, (u, headers["Cache-Control"])
        assert headers["Content-Length"] == str(len(body)), (u, headers["Content-Length"])
        expected_link = (f'<http://127.0.0.1:{port}/v1/snapshots/{key}/source.tar.gz>; rel="immutable"'
                         if u == url else None)
        assert headers["Link"] == expected_link, (u, headers["Link"])
    for u, status in [(base + "/v1/repo/fixture/base/channel/bad/recipe.json", 400),
                      (base + "/v1/repo/missing/base/channel/recipe.json", 404),
                      (base + "/v1/snapshots/" + "0" * 64 + "/recipe.json", 404)]:
        code, headers, body = fetch(u)
        assert code == status, (u, code, body)
        assert headers["Content-Type"] == "text/plain; charset=utf-8", (u, headers["Content-Type"])
        assert headers["Cache-Control"] == "no-store", (u, headers["Cache-Control"])
        assert body.endswith(b"\n"), (u, body)
    assert fetch(url, headers={"Host": "example.org"})[0] == 400
    assert fetch(url, headers={"Origin": "http://example.org"})[0] == 403
    assert fetch(url, headers={"Sec-Fetch-Site": "cross-site"})[0] == 403
    code, headers, body = fetch(url, "POST")
    assert (code, headers["Allow"], body) == (405, "GET, HEAD", b""), (code, dict(headers), body)
```

- [ ] **Step 3: Call it** in `check`, right after `assert fetch(url, "HEAD")[2] == b""`:

```python
        wire_checks(base, port, url, pinned)
```

- [ ] **Step 4: Run against the current binary.** This is a characterisation test, so it must pass now.

Run: `nix develop -c bash -c 'cd backend && cabal build -v0 && cd .. && python3 test/integration.py --executable "$(cd backend && cabal list-bin treeweave)"' 2>&1 | grep -v 'LF will be replaced' | tee artifacts/logs/servant_task1.log`
Expected: `Passed composition, Git tree, conflict, concurrency, moving-ref and restart checks.` If an assertion fails, the assertion is wrong about today's behaviour: fix the assertion, not the daemon.

- [ ] **Step 5: Commit** `test/integration.py` and the log: "Pin response headers and request guards in the integration test".

---

### Task 2: Serve the existing routes from a Servant API type

**Files:**
- Modify: `backend/app/Recipe.hs` (exports; replace `parseRoute`)
- Create: `backend/app/Api.hs`
- Modify: `backend/app/Main.hs` (full rewrite below)
- Modify: `backend/treeweave.cabal`, `flake.nix`
- Test: `test/integration.py`

**Interfaces:**
- Consumes: `Engine (Engine, newEngine, compose, snapshotFile, HTTPFailure(..))` unchanged.
- Produces:
  - `Recipe.parseRecipe :: [String] -> Either String Recipe`
  - `Recipe.snapshotKey :: String -> Either String String`
  - `Api.Api`, `Api.SnapshotArchiveLink`, `Api.plainError :: Status -> String -> ServerError`
  - `Api.RecipePath`, `Api.SnapshotId(..)`, `Api.Ok(..)`, `Api.Immutable(..)`, `Api.Revalidate(..)`, `Api.NoStore(..)`, `Api.SnapshotLink(..)`, `Api.ByteCount(..)`, `Api.Gzip`, `Api.JsonFile`

- [ ] **Step 1: Write the failing test.** Paths outside the grammar become 404. Add at the end of `wire_checks`:

```python
    for u in [base + "/foo", base + "/v1/repo/fixture/base/channel"]:
        code, headers, body = fetch(u)
        assert code == 404 and headers["Content-Type"] == "text/plain; charset=utf-8", (u, code, body)
```

- [ ] **Step 2: Run it and see it fail** (the old router answers 400).

Run: the build/test loop. Expected: `AssertionError` naming `/foo` with code 400.

- [ ] **Step 3: Recipe.hs.** Change the export list and replace `Route`/`parseRoute`:

```haskell
module Recipe
  ( Source(..), Op(..), Recipe(..), File(..)
  , parseRecipe, snapshotKey, validName, isOid, sourceName, fileName
  ) where
```

Delete the line `data Route = Compose Recipe File | Snapshot String File deriving (Eq, Ord, Show)`. Replace the whole `parseRoute` definition with:

```haskell
-- | The segments after /v1/ for a composed tree, without the file name.
parseRecipe :: [String] -> Either String Recipe
parseRecipe xs = do
  (source, rest) <- sourcePrefix xs
  case rest of
    "base":s:ops -> Recipe source <$> ref s <*> operations ops
    _ -> Left "expected base/REV after the repository"

snapshotKey :: String -> Either String String
snapshotKey key
  | length key == 64 && all hex key = Right key
  | otherwise = Left "expected a 64-character lowercase hex snapshot ID"
```

- [ ] **Step 4: Create `backend/app/Api.hs`:**

```haskell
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

type Snapshot = "snapshots" :> Capture "id" SnapshotId
type SnapshotArchiveLink = "v1" :> Snapshot :> SnapshotArchive

type Api =
       "health" :> Get '[PlainText] (Headers '[Header "Cache-Control" NoStore] Ok)
  :<|> "v1" :> (    Snapshot :> (SnapshotArchive :<|> SnapshotManifest)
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

  route _ context delayed = RawRouter $ \env request respond ->
    case pathInfo request of
      [] -> respond (Fail (notFound request))
      segments -> runRouterEnv notFound sub (init segments, env)
                    request { pathInfo = [last segments] } respond
    where
      notFound = notFoundErrorFormatter (getContextEntry (mkContextWithErrorFormatter context))
      sub = route (Proxy :: Proxy api) context $ addCapture delayed $ \segments ->
        either (delayedFailFatal . plainError status400) pure (parseRecipe (map T.unpack segments))
```

- [ ] **Step 5: Rewrite `backend/app/Main.hs`.** Keep `Options`, `options`, and `defaultCache` exactly as they are now.

```haskell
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

-- (Options, options: unchanged)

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
  { notFoundErrorFormatter = const (plainError status404 "not found")
  , urlParseErrorFormatter = \_ _ msg -> plainError status400 msg
  }

-- | Engine failures become plain-text errors. Other IO failures are logged and
-- reported as 500.
run :: forall a. IO a -> Handler a
run action = liftIO ((Right <$> action) `E.catches` [E.Handler failure, E.Handler ioFailure])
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

server :: Engine -> Int -> Server Api
server engine port = pure (addHeader NoStore Ok) :<|> (snapshot :<|> recipe)
  where
    snapshot (SnapshotId key) = immutable key Archive :<|> immutable key Manifest
    immutable key f = do
      (size, body) <- open key f
      pure (addHeader Immutable (addHeader size body))
    recipe r = archive :<|> manifest
      where
        archive = do
          key <- run (compose engine r)
          (size, body) <- open key Archive
          pure (addHeader Revalidate (addHeader (snapshotLink key) (addHeader size body)))
        manifest = do
          key <- run (compose engine r)
          (size, body) <- open key Manifest
          pure (addHeader Revalidate (addHeader size body))
    open key f = run $ do
      let path = snapshotFile engine key f
      present <- doesFileExist path
      unless present (throwIO (HTTPFailure status404 "snapshot not found"))
      size <- getFileSize path
      pure (ByteCount size, fileSource path)
    -- Clients pin these bytes with this URL even after a branch in the recipe moves.
    snapshotLink key = SnapshotLink ("<http://127.0.0.1:" <> T.pack (show port) <> "/"
      <> toUrlPiece (safeLink (Proxy :: Proxy Api) (Proxy :: Proxy SnapshotArchiveLink) (SnapshotId key))
      <> ">; rel=\"immutable\"")

-- (defaultCache: unchanged)

main :: IO ()
main = do
  Options port cache entries <- execParser (info (options <**> helper) (fullDesc <>
    progDesc "Compose Git revisions and serve source archives on 127.0.0.1"))
  unless (length entries == length (nub (map fst entries))) (die "duplicate repository alias")
  void (setFileCreationMask 0o077)
  cacheDir <- maybe defaultCache makeAbsolute cache
  engine <- newEngine cacheDir entries
  hPutStrLn stderr ("treeweave listening on http://127.0.0.1:" ++ show port ++ " (cache " ++ cacheDir ++ ")")
  runSettings (setHost "127.0.0.1" $ setPort port $ setTimeout 7200 defaultSettings)
    (loopbackOnly port (serveWithContext (Proxy :: Proxy Api) (errorFormatters :. EmptyContext) (server engine port)))
```

Fallbacks if the compiler disagrees:
- If `safeLink (Proxy :: Proxy Api)` fails the `IsElem` check, use `safeLink (Proxy :: Proxy SnapshotArchiveLink) (Proxy :: Proxy SnapshotArchiveLink)`.
- If `ErrorFormatters(..)` field names are not exported from `Servant`, import them from `Servant.Server.Internal.ErrorFormatter`.
- If local bindings in `server` fail to infer through `addHeader`, add local type signatures.

- [ ] **Step 6: Dependencies.**

In `backend/treeweave.cabal`:
- `other-modules: Recipe, Engine` → `other-modules: Recipe, Engine, Api`
- append to `build-depends`: `http-media, servant, servant-server`

In `flake.nix` `executableHaskellDepends`, add `http-media servant servant-server`. Then `git add backend/app/Api.hs`.

- [ ] **Step 7: Build and run the test.**

Run: the build/test loop, `tee artifacts/logs/servant_task2.log`. Expected: the build succeeds with no warnings from `Api.hs`/`Main.hs` (fix any `-Wall` warnings), and the test prints `Passed …`.

- [ ] **Step 8: Commit** Recipe.hs, Api.hs, Main.hs, cabal, flake.nix, test and log: "Route requests through a Servant API type".

---

### Task 3: Generated API page at /docs

**Files:**
- Modify: `backend/app/Api.hs` (docs endpoint, `HTML`/`DocPage`, `ToSample`/`ToCapture`/`HasDocs` instances, `recipeGrammar`)
- Create: `backend/app/Docs.hs`
- Modify: `backend/app/Main.hs`
- Modify: `backend/treeweave.cabal`, `flake.nix`
- Create: `Procfile`; Modify: `.gitignore`
- Test: `test/integration.py`; screenshot `artifacts/screenshots/docs.png`

**Interfaces:**
- Consumes: Task 2's `Api`.
- Produces:
  - `Api.DocPage(..)` (`newtype DocPage = DocPage Text`), `Api.HTML`, `Api.recipeGrammar :: DocIntro`
  - `Docs.docsPage :: Either String DocPage`

- [ ] **Step 1: Write the failing test.** Add at the end of `wire_checks`:

```python
    code, headers, page = fetch(base + "/docs")
    assert code == 200 and headers["Content-Type"] == "text/html;charset=utf-8", (code, dict(headers))
    page = page.decode()
    for needle in ["/health", "/v1/snapshots/", "/v1/SOURCE/base/REV", "source.tar.gz", "recipe.json",
                   "pick/REV", "delta/OLD/TIP", "rebase/OLD/TIP", "pr-delta/N", "from/SOURCE/OP",
                   "no-cache", "public, max-age=31536000, immutable", "Content-Length"]:
        assert needle in page, needle
```

Also change the expected 404 body check: `/foo` must now mention `/docs`:

```python
        assert b"/docs" in body, body
```

(Put this inside the existing `for u in [base + "/foo", ...]` loop.)

- [ ] **Step 2: Run it and see it fail** (`/docs` → 404). Run: the build/test loop.

- [ ] **Step 3: Api.hs additions.**

Exports: add `DocPage(..), HTML, recipeGrammar`.

Imports: add
```haskell
import Control.Lens ((&), (<>~))
import Network.HTTP.Media ((//), (/:))
import Servant.Docs (DocCapture(..), DocIntro(..), HasDocs(..), ToCapture(..), ToSample(..), captures, path, singleSample)
```
Drop the old `Network.HTTP.Media ((//))` line.

Content type and page:
```haskell
data HTML
instance Accept HTML where contentType _ = "text" // "html" /: ("charset", "utf-8")
newtype DocPage = DocPage Text
instance MimeRender HTML DocPage where mimeRender _ (DocPage t) = BL.fromStrict (TE.encodeUtf8 t)
```

API type: add the docs route after health:
```haskell
type Api =
       "health" :> Get '[PlainText] (Headers '[Header "Cache-Control" NoStore] Ok)
  :<|> "docs" :> Get '[HTML] DocPage
  :<|> "v1" :> (    Snapshot :> (SnapshotArchive :<|> SnapshotManifest)
               :<|> RecipePath :> (RecipeArchive :<|> RecipeManifest))
```

Samples (shown on the page as header values and bodies):
```haskell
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
```

Docs for the combinator and the grammar text:
```haskell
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
```

- [ ] **Step 4: Create `backend/app/Docs.hs`:**

```haskell
{-# LANGUAGE DataKinds, FlexibleContexts, FlexibleInstances, OverloadedStrings,
             ScopedTypeVariables, TypeOperators, UndecidableInstances #-}
{-# OPTIONS_GHC -Wno-orphans #-}
-- | The /docs page, generated from the Api type when the daemon starts.
module Docs (docsPage) where

import Api
import Commonmark (Html, commonmark, renderHtml)
import Control.Lens ((&), (.~))
import qualified Data.Text as T
import qualified Data.Text.Lazy as TL
import GHC.TypeLits (KnownNat, natVal)
import Servant (Accept(..), Headers, Proxy(..), ReflectMethod(..), Stream)
import Servant.Docs
  ( DocIntro(..), HasDocs(..), docsWithIntros, markdown, method, respBody, respHeaders
  , respStatus, respTypes, response )
import Servant.Docs.Internal (AllHeaderSamples(..), single)

-- Stock servant-docs leaves out response headers for streams, and every file
-- here is a stream.
instance {-# OVERLAPPING #-} (Accept ct, KnownNat status, ReflectMethod method, AllHeaderSamples ls)
    => HasDocs (Stream method status framing ct (Headers ls a)) where
  docsFor _ (endpoint, action) _ = single endpoint' action'
    where
      mime = contentType (Proxy :: Proxy ct)
      endpoint' = endpoint & method .~ reflectMethod (Proxy :: Proxy method)
      action' = action
        & response . respStatus .~ fromInteger (natVal (Proxy :: Proxy status))
        & response . respTypes .~ [mime]
        & response . respHeaders .~ allHeaderToSample (Proxy :: Proxy ls)
        & response . respBody .~ [("", mime, "(file contents, streamed from the snapshot cache)")]

overview :: DocIntro
overview = DocIntro "Overview"
  [ "Generated when the daemon starts from the Servant type in `backend/app/Api.hs`."
  , "The daemon listens on 127.0.0.1 only. Requests must use a loopback `Host`, must not carry an `Origin` header, and must use GET or HEAD."
  , "Errors are one line of plain text with `Cache-Control: no-store`:"
  , unlines
      [ "- 400: malformed recipe, snapshot ID or Git ref, or a non-loopback `Host`"
      , "- 403: cross-origin browser request"
      , "- 404: unknown path, repository alias or snapshot"
      , "- 405: a method other than GET or HEAD"
      , "- 406: `Accept` excludes the response's content type"
      , "- 409: merge conflict; the body names the step and paths"
      , "- 422: non-linear rebase, pick of a merge, or a PR without a unique merge base"
      , "- 429: GitHub API rate limit"
      , "- 500: local Git or cache failure"
      , "- 502: fetch or forge API failure"
      ]
  ]

docsPage :: Either String DocPage
docsPage = case commonmark "docs" (T.pack (markdown api)) of
  Left err -> Left (show err)
  Right html -> Right (DocPage (page (TL.toStrict (renderHtml (html :: Html ())))))
  where
    api = docsWithIntros [overview, recipeGrammar] (Proxy :: Proxy Api)

page :: T.Text -> T.Text
page body = T.concat
  [ "<!DOCTYPE html>\n<html lang=\"en\"><head><meta charset=\"utf-8\">"
  , "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
  , "<title>Treeweave HTTP API</title><style>", css, "</style></head>"
  , "<body><main><h1>Treeweave HTTP API</h1>", body, "</main></body></html>\n" ]
  where
    css = T.concat
      [ "body{font:16px/1.55 system-ui,sans-serif;margin:0;color:#1d1d1f;background:#fbfbfa}"
      , "main{max-width:54rem;margin:2.5rem auto;padding:0 1.25rem}"
      , "h1{font-size:1.9rem;margin:0 0 1.5rem}"
      , "h2{font-size:1.2rem;margin:2.5rem 0 .75rem;padding-top:1.25rem;border-top:1px solid #ddd;font-family:ui-monospace,Menlo,monospace}"
      , "h3{font-size:1rem;margin:1.25rem 0 .5rem}"
      , "code,pre{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:.88em}"
      , "code{background:#efefec;padding:.05em .3em;border-radius:3px}"
      , "pre{background:#efefec;padding:.75rem 1rem;overflow-x:auto;border-radius:4px}pre code{background:none;padding:0}"
      , "@media (prefers-color-scheme:dark){body{background:#161616;color:#e6e6e6}h2{border-color:#333}code,pre{background:#262626}}"
      ]
```

The top-level `h2` headings name each endpoint; the overview and grammar come first because servant-docs prints intros before endpoints.

- [ ] **Step 5: Main.hs.**
  - Add `import Docs (docsPage)`.
  - Change the `server` signature and first line:

```haskell
server :: Engine -> Int -> DocPage -> Server Api
server engine port docs = pure (addHeader NoStore Ok) :<|> pure docs :<|> (snapshot :<|> recipe)
```

  - In `main`, before `newEngine`, add `docs <- either (die . ("could not render /docs: " ++)) pure docsPage` and pass `docs` to `server engine port docs`.
  - In `errorFormatters`, change the not-found message to `"not found; see /docs for the URL grammar"`.

- [ ] **Step 6: Dependencies.**
  - cabal: `other-modules: Recipe, Engine, Api, Docs`; add `commonmark, lens, servant-docs` to `build-depends`.
  - flake.nix: add `commonmark lens servant-docs`.
  - Run `git add backend/app/Docs.hs`.

- [ ] **Step 7: Build and run the test.** Run: the build/test loop, `tee artifacts/logs/servant_task3.log`. Expected: `Passed …`.

- [ ] **Step 8: Procfile and screenshot.**
  - `Procfile`: `treeweave: cd backend && cabal run -v0 treeweave -- --port 7419`.
  - `.gitignore`: add `.overmind.sock`.
  - Start the daemon with `nix develop -c overmind start -D`, then open `http://127.0.0.1:7419/docs` with the Playwright MCP.
  - Save a full-page screenshot to `artifacts/screenshots/docs.png` and look at it: headings, code and lists must be readable, with no raw Markdown left in the page.
  - Stop the daemon with `nix develop -c overmind quit`.

- [ ] **Step 9: Commit** Api.hs, Docs.hs, Main.hs, cabal, flake.nix, test, Procfile, .gitignore, log and screenshot: "Serve an API page generated from the Servant type at /docs".

---

### Task 4: Docs, flake check, Nix replay

**Files:** `README.md`, `CLAUDE.md`, `artifacts/devlog.md`

- [ ] **Step 1: README.** Under "URL reference", after the code block, add: "A running daemon serves this reference, generated from its Servant API type, at `http://127.0.0.1:7419/docs`."
- [ ] **Step 2: CLAUDE.md.**
  - Update the Architecture module list: `Api.hs` (type + `RecipePath`), `Docs.hs`, `Main.hs` (handlers + `loopbackOnly`), and `Recipe.parseRecipe` replacing `parseRoute`.
  - Update the request-flow step 1.
  - Add to "Things that span files": a new route must be added to `Api` and `server` (the compiler enforces this), and its documentation comes from `ToSample`/`ToCapture` instances. The grammar text in `recipeGrammar` and the README table must be updated by hand together with `Recipe.hs`.
  - Mention the `Procfile`.
- [ ] **Step 3: `nix flake check`** → `artifacts/logs/servant_flake_check.log`. Expected: `all checks passed!`
- [ ] **Step 4: `nix build && python3 test/integration.py --with-nix --executable "$PWD/result/bin/treeweave"`** → `artifacts/logs/servant_with_nix.log`. Expected: `Passed … Passed cold Nix lock replay.` If the sandbox cannot create a local Nix store, record the error in the log and report it; don't work around it.
- [ ] **Step 5: devlog entry** (deviations from the plan, results). Then commit "Document /docs and the Servant layout" and push.

---

## Part 2: NixOS and home-manager modules (added at the user's request, 2026-12-04)

Decisions, stated as assumptions:
- **Shared options:** both modules take `enable`, `package`, `port`, `repos` (attrset name → URL or absolute path) and `environmentFile` (systemd EnvironmentFile for `TREEWEAVE_GITHUB_TOKEN`, kept out of the store). These live in one file, `nix/common.nix`.
- **NixOS:** a fixed system user `treeweave`, with `CacheDirectory=treeweave` so the cache is `/var/cache/treeweave`, plus systemd hardening. DynamicUser was rejected because Git refuses to fetch from local repositories owned by another user, and a fixed user can own them or be given group access.
- **home-manager:** `systemd.user.services.treeweave` with the default XDG cache. Linux only, enforced by an assertion.
- **Flake outputs and inputs:** `nixosModules.default` and `homeModules.default` (home-manager's current output name). New input `home-manager` (`release-26.05`, `inputs.nixpkgs.follows = "nixpkgs"`).
- **Tests:** VM tests with `pkgs.testers.runNixOSTest`, added to `checks` on Linux only. The remote builder lacks the `kvm`/`nixos-test` features and the sandbox has no `/dev/kvm`, so they run locally under QEMU TCG (slow).

### Task 5: NixOS module + VM test

**Files:** Create `nix/common.nix`, `nix/nixos-module.nix`, `nix/tests/nixos.nix`; modify `flake.nix`.

- [ ] **Step 1: `nix/common.nix`**

```nix
# Options and command line shared by the NixOS and home-manager modules.
{ lib, pkgs, self }:
{
  options = {
    enable = lib.mkEnableOption "the treeweave Git composition daemon";
    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
      defaultText = lib.literalExpression "treeweave.packages.\${system}.default";
      description = "The treeweave package to run.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 7419;
      description = "TCP port on 127.0.0.1.";
    };
    repos = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = { upstream = "https://example.org/project.git"; };
      description = ''
        Repository aliases served as `/v1/repo/NAME/...`. Values are Git remote
        URLs or absolute paths that the service user can read.
      '';
    };
    environmentFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/run/secrets/treeweave.env";
      description = ''
        File with `TREEWEAVE_GITHUB_TOKEN=...` for authenticated GitHub API
        requests. Read by systemd at start; it stays out of the Nix store.
      '';
    };
  };

  # systemd expands % and $ inside ExecStart, even within quotes.
  execStart = cfg: extraArgs:
    let
      args = [ (lib.getExe cfg.package) "--port" (toString cfg.port) ] ++ extraArgs
        ++ lib.concatLists (lib.mapAttrsToList (name: url: [ "--repo" "${name}=${url}" ]) cfg.repos);
    in lib.concatMapStringsSep " " (a: lib.replaceStrings [ "%" "$" ] [ "%%" "$$" ] (builtins.toJSON a)) args;
}
```

- [ ] **Step 2: `nix/nixos-module.nix`**

```nix
self:
{ config, lib, pkgs, ... }:
let
  cfg = config.services.treeweave;
  common = import ./common.nix { inherit lib pkgs self; };
in {
  options.services.treeweave = common.options;

  config = lib.mkIf cfg.enable {
    users.users.treeweave = { isSystemUser = true; group = "treeweave"; };
    users.groups.treeweave = { };

    systemd.services.treeweave = {
      description = "Treeweave Git composition daemon";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      serviceConfig = {
        ExecStart = common.execStart cfg [ "--cache" "/var/cache/treeweave" ];
        User = "treeweave";
        Group = "treeweave";
        CacheDirectory = "treeweave";
        CacheDirectoryMode = "0700";
        EnvironmentFile = lib.mkIf (cfg.environmentFile != null) cfg.environmentFile;
        Restart = "on-failure";
        # The daemon only writes its cache and talks to Git remotes and forge APIs.
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = "read-only";
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        RestrictNamespaces = true;
        LockPersonality = true;
        SystemCallArchitectures = "native";
      };
    };
  };
}
```

- [ ] **Step 3: `nix/tests/nixos.nix`**

```nix
{ pkgs, self }:
pkgs.testers.runNixOSTest {
  name = "treeweave-nixos-module";
  nodes.machine = { pkgs, ... }: {
    imports = [ self.nixosModules.default ];
    services.treeweave = { enable = true; repos.fixture = "/srv/fixture"; };
    environment.systemPackages = [ pkgs.git pkgs.curl pkgs.gnutar pkgs.gzip ];
  };
  testScript = ''
    machine.wait_for_unit("treeweave.service")
    machine.wait_for_open_port(7419)
    # The service user owns the fixture, so Git's ownership check passes.
    machine.succeed(
      "install -d -o treeweave -g treeweave /srv/fixture",
      "cd /srv/fixture && runuser -u treeweave -- sh -c '"
      "git init -q -b main . && echo world > hello && git add hello && "
      "git -c user.name=T -c user.email=t@example.org commit -qm hello'",
    )
    machine.succeed("curl -fsS http://127.0.0.1:7419/health | grep -x ok")
    machine.succeed(
      "curl -fsS http://127.0.0.1:7419/v1/repo/fixture/base/main/source.tar.gz"
      " | tar xzO source/hello | grep -x world"
    )
    machine.succeed("curl -fsS http://127.0.0.1:7419/docs | grep -q 'Treeweave HTTP API'")
    machine.succeed("test -d /var/cache/treeweave/snapshots")
    machine.succeed("test \"$(stat -c %U /var/cache/treeweave)\" = treeweave")
  '';
}
```

- [ ] **Step 4: flake.nix**
  - outputs: add `nixosModules.default = import ./nix/nixos-module.nix self;`
  - checks: for Linux systems, add `nixos-module = import ./nix/tests/nixos.nix { inherit pkgs self; };`. Wrap with `lib.optionalAttrs pkgs.stdenv.isLinux`.
  - `git add nix/`.

- [ ] **Step 5: Run** `nix build .#checks.x86_64-linux.nixos-module -L 2>&1 | tee artifacts/logs/nixos_module_test.log`. Expected: the build succeeds, ending with the test driver's "test script finished".
- [ ] **Step 6: Commit** "Add NixOS module with a VM test" and push.

### Task 6: home-manager module + VM test

**Files:** Create `nix/home-module.nix`, `nix/tests/home-manager.nix`; modify `flake.nix`, `flake.lock`.

- [ ] **Step 1: `nix/home-module.nix`**

```nix
self:
{ config, lib, pkgs, ... }:
let
  cfg = config.services.treeweave;
  common = import ./common.nix { inherit lib pkgs self; };
in {
  options.services.treeweave = common.options;

  config = lib.mkIf cfg.enable {
    assertions = [ (lib.hm.assertions.assertPlatform "services.treeweave" pkgs lib.platforms.linux) ];

    # Without --cache, the daemon uses $XDG_CACHE_HOME/treeweave.
    systemd.user.services.treeweave = {
      Unit.Description = "Treeweave Git composition daemon";
      Service = {
        ExecStart = common.execStart cfg [ ];
        Restart = "on-failure";
      } // lib.optionalAttrs (cfg.environmentFile != null) {
        EnvironmentFile = toString cfg.environmentFile;
      };
      Install.WantedBy = [ "default.target" ];
    };
  };
}
```

- [ ] **Step 2: `nix/tests/home-manager.nix`**

```nix
{ pkgs, self, home-manager }:
pkgs.testers.runNixOSTest {
  name = "treeweave-home-manager-module";
  nodes.machine = { pkgs, ... }: {
    imports = [ home-manager.nixosModules.home-manager ];
    # Lingering starts alice's user manager at boot, without a login.
    users.users.alice = { isNormalUser = true; linger = true; };
    home-manager.users.alice = {
      imports = [ self.homeModules.default ];
      home.stateVersion = "26.05";
      services.treeweave = { enable = true; repos.fixture = "/home/alice/fixture"; };
    };
    environment.systemPackages = [ pkgs.git pkgs.curl pkgs.gnutar pkgs.gzip ];
  };
  testScript = ''
    machine.wait_for_unit("home-manager-alice.service")
    machine.wait_for_unit("treeweave.service", "alice")
    machine.wait_for_open_port(7419)
    machine.succeed(
      "runuser -u alice -- sh -c 'cd ~ && git init -q -b main fixture && cd fixture && "
      "echo world > hello && git add hello && "
      "git -c user.name=T -c user.email=t@example.org commit -qm hello'"
    )
    machine.succeed("curl -fsS http://127.0.0.1:7419/health | grep -x ok")
    machine.succeed(
      "curl -fsS http://127.0.0.1:7419/v1/repo/fixture/base/main/source.tar.gz"
      " | tar xzO source/hello | grep -x world"
    )
    machine.succeed("curl -fsS http://127.0.0.1:7419/docs | grep -q 'Treeweave HTTP API'")
    machine.succeed("test -d /home/alice/.cache/treeweave/snapshots")
  '';
}
```

- [ ] **Step 3: flake.nix**
  - inputs: add `inputs.home-manager = { url = "github:nix-community/home-manager/release-26.05"; inputs.nixpkgs.follows = "nixpkgs"; };`.
  - outputs: take `home-manager` in the arguments, and add `homeModules.default = import ./nix/home-module.nix self;`.
  - Linux checks: add `home-manager-module = import ./nix/tests/home-manager.nix { inherit pkgs self home-manager; };`.
  - Run `nix flake lock`, then `git add nix/ flake.lock`.
- [ ] **Step 4: Run** `nix build .#checks.x86_64-linux.home-manager-module -L 2>&1 | tee artifacts/logs/home_manager_module_test.log`. Expected: success.
- [ ] **Step 5: Commit** "Add home-manager module with a VM test" and push.

### Task 7: Document the modules

- [ ] Add a README section, "Run as a service", with NixOS and home-manager examples (inputs, `imports`, `services.treeweave` options, and `environmentFile` for the token). Add a CLAUDE.md line that `nix/` holds the modules and VM tests and that the VM tests run under TCG here. Add a devlog entry. Run `nix flake check` once more, then commit and push.
