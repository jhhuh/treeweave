---
name: servant-docs-stream-headers-orphan-instance-polykinds
description: Use when generating servant-docs (Markdown/HTML) for endpoints that return Stream ... (Headers ...) and the headers or body are missing from the output, or when rendering servant-docs Markdown to HTML with commonmark — covers the orphan HasDocs instance, the PolyKinds requirement, and header-line cleanup.
---

# servant-docs: documenting streamed responses with headers

servant-docs 0.13 has `HasDocs (Stream method status framing ct a)` marked OVERLAPPABLE. It sets only the status and content types: no headers and no body sample, so the page shows `Headers: []` and "No response body".

## Fix: an OVERLAPPING orphan instance (see `backend/app/Docs.hs`)

```haskell
{-# LANGUAGE PolyKinds, ... #-}            -- required, see below
{-# OPTIONS_GHC -Wno-orphans #-}
instance {-# OVERLAPPING #-} (Accept ct, KnownNat status, ReflectMethod method, AllHeaderSamples ls)
    => HasDocs (Stream method status framing ct (Headers ls a)) where
  docsFor _ (endpoint, action) _ = single endpoint' action' where ...
    -- response . respHeaders .~ allHeaderToSample (Proxy :: Proxy ls)
```

- **PolyKinds is mandatory.** `Stream`'s `method` parameter is kind-polymorphic. Without `PolyKinds` the instance's `method` defaults to kind `Type`, the instance never matches `'GET`, and GHC silently uses the stock instance. Nothing fails to compile; the docs just stay empty.
- `respHeaders`, `single`, `AllHeaderSamples` and `allHeaderToSample` live in `Servant.Docs.Internal`. `Servant.Docs` does not export `respHeaders`.
- Header value types need `ToSample` instances. Unit types whose `ToHttpApiData` renders a fixed value (`data Immutable = Immutable`) document exactly what is sent.

## Rendering to HTML

- `commonmark "name" text :: Either ParseError (Html ())`, then `renderHtml`. No pipe tables without commonmark-extensions, so use lists.
- servant-docs prints headers with `show`, as `- Headers: [("Link","<http://…>; …")]`. commonmark turns `<http://…>` into an autolink, which corrupts the value. Rewrite those lines before rendering: `stripPrefix "- Headers: "` + `readMaybe :: Maybe [(String,String)]`, then emit nested list items of code spans.
- Intros (`DocIntro`) print before all endpoints. Put shared grammar text there, not in per-endpoint notes, which repeat on every endpoint.
