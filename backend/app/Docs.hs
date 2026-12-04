{-# LANGUAGE DataKinds, FlexibleContexts, FlexibleInstances, OverloadedStrings, PolyKinds,
             ScopedTypeVariables, TypeOperators, UndecidableInstances #-}
{-# OPTIONS_GHC -Wno-orphans #-}
-- | The /docs page, generated from the Api type when the daemon starts.
module Docs (docsPage) where

import Api
import Commonmark (Html, commonmark, renderHtml)
import Control.Lens ((&), (.~))
import Data.List (stripPrefix)
import qualified Data.Text as T
import qualified Data.Text.Lazy as TL
import GHC.TypeLits (KnownNat, natVal)
import Servant (Accept(..), Headers, Proxy(..), ReflectMethod(..), Stream)
import Servant.Docs
  ( DocIntro(..), HasDocs(..), docsWithIntros, markdown, method, respBody
  , respStatus, respTypes, response )
import Servant.Docs.Internal (AllHeaderSamples(..), respHeaders, single)
import Text.Read (readMaybe)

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
  , "Errors are one line of plain text with `Cache-Control: no-store`, except 405 and 406, which have an empty body:"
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

-- servant-docs prints response headers as a Haskell list. Show them as code
-- spans instead, so a value such as <URL> is not read as a Markdown autolink.
tidyHeaders :: String -> String
tidyHeaders = unlines . concatMap line . lines
  where
    line l = case (stripPrefix "- Headers: " l >>= readMaybe) :: Maybe [(String, String)] of
      Just [] -> ["- Headers: none"]
      Just hs -> "- Headers:" : "" : ["    - `" ++ k ++ ": " ++ v ++ "`" | (k, v) <- hs]
      Nothing -> [l]

docsPage :: Either String DocPage
docsPage = case commonmark "docs" (T.pack (tidyHeaders (markdown api))) of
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
