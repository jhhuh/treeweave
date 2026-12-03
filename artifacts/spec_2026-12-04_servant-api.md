# Spec: Servant API type as the route definition, with generated docs at /docs

Date: 2026-12-04. Approach A, approved by the user, with hand-written grammar text.

## Goal

1. The HTTP surface is defined by one Servant API type. Handlers are type-checked against it, and the `Link` header's snapshot URL is built with `safeLink`.
2. `GET /docs` serves one self-contained HTML page generated at startup from that type with `servant-docs`.

## Non-goals

- No change to `Engine.hs`, to the URL grammar, to snapshot IDs or to archive bytes. Existing recipe and snapshot URLs, including those pinned in `flake.lock` files, must keep working byte for byte.
- No OpenAPI, no servant-client, no interactive "try it".
- The op grammar (`pick`, `delta`, `rebase`, `pr-delta`, `from`) stays a value-level parser in `Recipe.hs`. Its documentation is hand-written next to the custom combinator.

## Modules (`backend/app/`)

| Module | Responsibility |
| --- | --- |
| `Recipe.hs` | URL grammar. Exports `parseRecipe :: [String] -> Either String Recipe` (segments after `/v1/`, without the file name) and `snapshotKey :: String -> Either String String`. `parseRoute` and `Route` are removed because nothing uses them anymore. |
| `Api.hs` | The `Api` type and one alias per endpoint; content types `Gzip`, `JsonFile`, `HTML`; header value types; `SnapshotId`; the `RecipePath` combinator with its `HasServer` and `HasDocs` instances. |
| `Docs.hs` | `docsPage :: Text`: servant-docs Markdown → `commonmark` HTML, wrapped in a template with inline CSS. Holds the intro, the error-status table, `ToSample` instances, and an orphan `HasDocs` instance for `Stream … (Headers …)` that documents response headers (stock servant-docs omits them for streams). |
| `Main.hs` | CLI (unchanged), handlers, error mapping, the guard middleware, `defaultCache`, `main`. |
| `Engine.hs` | Unchanged. |

## API type

```haskell
type Api =
       "health" :> Get '[PlainText] (Headers '[Header "Cache-Control" NoStore] Text)
  :<|> "docs"   :> Get '[HTML] DocPage
  :<|> "v1" :> (    "snapshots" :> Capture "id" SnapshotId :> (SnapshotArchive :<|> SnapshotManifest)
               :<|> RecipePath :> (RecipeArchive :<|> RecipeManifest) )

type SnapshotArchive  = "source.tar.gz" :> FileStream Gzip     '[Header "Cache-Control" Immutable,  ContentLength]
type SnapshotManifest = "recipe.json"   :> FileStream JsonFile '[Header "Cache-Control" Immutable,  ContentLength]
type RecipeArchive    = "source.tar.gz" :> FileStream Gzip     '[Header "Cache-Control" Revalidate, Header "Link" SnapshotLink, ContentLength]
type RecipeManifest   = "recipe.json"   :> FileStream JsonFile '[Header "Cache-Control" Revalidate, ContentLength]
type FileStream ct hs = Stream 'GET 200 NoFraming ct (Headers hs (SourceIO ByteString))
```

- `Immutable`, `Revalidate` and `NoStore` are unit types whose `ToHttpApiData` renders the fixed value: `public, max-age=31536000, immutable`, `no-cache` and `no-store`. The header value is decided by the type.
- `ContentLength` is `Header "Content-Length" ByteCount`. Warp does not chunk a stream when it carries `Content-Length`.
- Files stream in 64 KiB chunks from a `SourceT` built with `withFile` and `fromActionStep`. Servant's own `readFile` uses 4 KiB chunks and flushes after each one.
- `Link` is `"<http://127.0.0.1:PORT/" <> linkURI (safeLink …SnapshotArchive… id) <> ">; rel=\"immutable\""`, which must equal today's string.

## RecipePath combinator

- `HasServer`: returns a `RawRouter` that needs at least one remaining segment. It splits `pathInfo` into `init` (the recipe) and `[last]` (the file name), then runs the sub-router with the request's `pathInfo = [last]` and the env extended with the `init` segments.
  - The sub-router's `Delayed` gets a capture that runs `parseRecipe`. A parse failure is `delayedFailFatal` with a plain-text 400 that carries the parser's message, so `…/bad/recipe.json` stays a 400 with the same text.
  - A file name that matches neither endpoint is a normal (non-fatal) 404.
- `HasDocs`: appends the path piece `SOURCE/base/REV[/OP…]`, adds capture descriptions for SOURCE, REV and OP, and adds a note with the hand-written grammar table (the same content as the README table).
- It relies on `Servant.Server.Internal`, which re-exports `Router'(..)`, `runRouterEnv`, `addCapture` and `delayedFailFatal`. That is acceptable because nixpkgs pins servant-server 0.20.3.

## Request guards

These stay as a WAI `Middleware` around the Servant application and keep their exact current behaviour:
- 400 for a non-loopback `Host`
- 403 when `Origin` is present or `Sec-Fetch-Site: cross-site`
- 405 with `Allow: GET, HEAD` and an empty body for other methods

## Errors

- One helper, `plainError :: Status -> String -> ServerError`, produces a body of `msg ++ "\n"` with `Content-Type: text/plain; charset=utf-8` and `Cache-Control: no-store`.
- Handlers run Engine actions through a wrapper that keeps today's `catches`:
  - `HTTPFailure s m` becomes `plainError s m`.
  - An `IOException` is logged to stderr and becomes a 500 with "local cache or process error; see daemon stderr".
- Servant `ErrorFormatters` in the `Context`:
  - not found: `plainError 404 "not found; see /docs for the URL grammar"`
  - URL parse: `plainError 400 msg`
- A missing snapshot is `plainError 404 "snapshot not found"`, as today.
- The error statuses (400, 404, 409, 422, 429, 502, 500) are listed in a hand-written table in the docs intro. Only success statuses come from the type.

## Intended behaviour changes

- Paths outside the grammar now return 404 with a pointer to `/docs`; today they return 400. Examples are `/foo`, a recipe without a file name, and `/v1/snapshots/ID/other`. Malformed recipes that end in a valid file name stay 400.
- `/health` changes its `Content-Type` from `text/plain; charset=utf-8` to `text/plain;charset=utf-8` (Servant's `PlainText`).
- A request whose `Accept` header excludes the file's type gets 406. curl and Python send `*/*` or no `Accept`; the `--with-nix` run confirms what Nix sends.
- Range requests are no longer honoured, because Warp's `responseFile` is no longer used.

## Testing

1. Before the refactor, add assertions to `test/integration.py` and pass them against the current binary:
   - `Content-Type`, `Cache-Control`, `Content-Length` and `Link` on all four file endpoints. `Link` appears only on the recipe archive and is compared with the exact expected string.
   - `Content-Type` and `Cache-Control` on error responses.
   - Wrong `Host` gives 400, `Origin` gives 403, and POST gives 405 with `Allow`.
2. After the refactor, the same test plus: `/docs` is 200 `text/html`, it mentions every endpoint path and the op grammar, and `/foo` is 404 plain text.
3. Run `nix flake check`, and `test/integration.py --with-nix` if Nix can create a local store inside the sandbox.
4. Take a Playwright screenshot of `/docs` and save it to `artifacts/screenshots/`.

## Dependencies

`servant`, `servant-server`, `servant-docs`, `commonmark`, `http-media` and `lens` (lens is already in servant-docs' closure; its operators are needed for servant-docs' lenses). Add them to both `backend/treeweave.cabal` and `flake.nix`, and add the new modules to `other-modules`.
