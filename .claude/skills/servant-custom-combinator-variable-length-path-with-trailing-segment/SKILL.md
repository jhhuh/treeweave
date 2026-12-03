---
name: servant-custom-combinator-variable-length-path-with-trailing-segment
description: Use when a Servant API must match a URL whose middle is a variable number of path segments followed by fixed trailing segments (e.g. /v1/<recipe...>/source.tar.gz) — covers a custom HasServer combinator built on Servant.Server.Internal, error formatting, and the left-nested type-alias pitfall.
---

# Variable-length path followed by a fixed suffix in Servant

Stock Servant captures take one segment (`Capture`) or all remaining segments (`CaptureAll`). Neither can express "everything but the last segment, then a static file name". Treeweave's `RecipePath` (`backend/app/Api.hs`) solves it with a custom combinator.

## Recipe (servant-server 0.20.x)

```haskell
data RecipePath

instance (HasServer api context, HasContextEntry (MkContextWithErrorFormatter context) ErrorFormatters)
    => HasServer (RecipePath :> api) context where
  type ServerT (RecipePath :> api) m = Recipe -> ServerT api m
  hoistServerWithContext _ pc nt s = hoistServerWithContext (Proxy :: Proxy api) pc nt . s
  route _ context delayed = RawRouter $ \env request reply ->
    case pathInfo request of
      [] -> reply (Fail (notFound request))
      segs -> runRouterEnv notFound sub (init segs, env) request { pathInfo = [last segs] } reply
    where
      notFound = notFoundErrorFormatter (getContextEntry (mkContextWithErrorFormatter context))
      sub = route (Proxy :: Proxy api) context $ addCapture delayed $ \segs ->
        either (delayedFailFatal . someError) pure (parse segs)
```

- `RawRouter`, `runRouterEnv`, `addCapture`, `delayedFailFatal`, `RouteResult(Fail)`, `MkContextWithErrorFormatter` and `mkContextWithErrorFormatter` all come from `Servant.Server.Internal`, which re-exports the router modules.
- The sub-router still matches the trailing segment statically, so an unknown file name is a normal 404 that `runChoice` can fall through. The parse runs in `Delayed` only after the leaf matches. Use `delayedFailFatal` so that a malformed path returns your 400 instead of being swallowed by a sibling alternative.
- Captures that fail with `delayedFail` (non-fatal), such as a bad `Capture` in a sibling branch, let `:<|>` try the next alternative. Order `"snapshots" :> Capture ...` before the custom combinator.
- Put `ErrorFormatters` in the context passed to `serveWithContext`, so that Servant's own 404/400 responses use the same plain-text helper.

## Pitfall: left-nested aliases

`type Snapshot = "snapshots" :> Capture "id" X`, used as `Snapshot :> api`, produces `(a :> b) :> api`. Servant has no instance for that shape, and the error message ("no instance for HasServer (\"snapshots\" :> ...)") hides the cause. Parameterise the alias instead: `type Snapshot api = "snapshots" :> Capture "id" X :> api`.

## Links

`safeLink (Proxy :: Proxy Api) (Proxy :: Proxy Endpoint)` still type-checks when another branch contains the custom combinator, because servant's `Or` short-circuits on the matching branch. It returns a relative URL, so prepend the scheme and authority yourself.
