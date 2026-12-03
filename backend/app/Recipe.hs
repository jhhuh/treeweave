module Recipe
  ( Source(..), Op(..), Recipe(..), File(..), Route(..)
  , parseRoute, validName, isOid, sourceName, fileName
  ) where

import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.List (intercalate, stripPrefix)

data Source = GitHub String String | GitLab String String | Alias String
  deriving (Eq, Ord, Show)
data Op = Pick String | Delta String String | Rebase String String | PrDelta String
  deriving (Eq, Ord, Show)
data Recipe = Recipe Source String [(Maybe Source, Op)] deriving (Eq, Ord, Show)
data File = Archive | Manifest deriving (Eq, Ord, Show)
data Route = Compose Recipe File | Snapshot String File deriving (Eq, Ord, Show)

sourceName :: Source -> String
sourceName (GitHub owner repo) = intercalate "/" ["github", owner, repo]
sourceName (GitLab owner repo) = intercalate "/" ["gitlab", owner, repo]
sourceName (Alias name) = "repo/" ++ name

fileName :: File -> String
fileName Archive = "source.tar.gz"
fileName Manifest = "recipe.json"

asciiId :: Char -> Bool
asciiId c = isAsciiLower c || isAsciiUpper c || isDigit c

validName :: String -> Bool
validName (c:cs) = asciiId c && all (\x -> asciiId x || x `elem` "-_.") cs
validName [] = False

hex :: Char -> Bool
hex c = isDigit c || c `elem` "abcdef"

isOid :: String -> Bool
isOid s = length s == 40 && all hex s

-- Keep a ref in one URL segment. Git reserves '~', so it can stand for a slash.
ref :: String -> Either String String
ref s | Just name <- stripPrefix "tag:" s = ("tag:" ++) <$> refName name
      | otherwise = refName s

refName :: String -> Either String String
refName s
  | not (null s) && all (\c -> asciiId c || c `elem` "-_./~") s =
      Right [if c == '~' then '/' else c | c <- s]
  | otherwise = Left "expected a branch, tag:NAME or a full lowercase commit ID"

sourcePrefix :: [String] -> Either String (Source, [String])
sourcePrefix ("github":a:b:xs) | all validName [a,b] = Right (GitHub a b,xs)
sourcePrefix ("gitlab":a:b:xs) | all validName [a,b] = Right (GitLab a b,xs)
sourcePrefix ("repo":a:xs) | validName a = Right (Alias a,xs)
sourcePrefix _ = Left "expected github/OWNER/REPO, gitlab/GROUP/REPO or repo/ALIAS"

-- A donor prefix belongs to one operation. Recursion starts the next operation
-- with the base repository as its default source.
operations :: [String] -> Either String [(Maybe Source, Op)]
operations [] = Right []
operations xs = do
  (donor, rest) <- case xs of
    "from":ys -> do
      (s, zs) <- sourcePrefix ys
      pure (Just s, zs)
    _ -> pure (Nothing, xs)
  (op, remaining) <- one rest
  ((donor,op) :) <$> operations remaining
  where
    one ("pick":s:ys) = do
      r <- ref s
      pure (Pick r, ys)
    one ("delta":a:b:ys) = do
      op <- Delta <$> ref a <*> ref b
      pure (op, ys)
    one ("rebase":a:b:ys) = do
      op <- Rebase <$> ref a <*> ref b
      pure (op, ys)
    one ("pr-delta":n@(first:_):ys) | first /= '0' && all isDigit n =
      Right (PrDelta n, ys)
    one _ = Left "expected pick/REV, delta/OLD/TIP, rebase/OLD/TIP or pr-delta/NUMBER"

parseRoute :: [String] -> Either String Route
parseRoute path = case reverse path of
  ("source.tar.gz":rest) -> body (reverse rest) Archive
  ("recipe.json":rest) -> body (reverse rest) Manifest
  _ -> Left "end the URL with source.tar.gz or recipe.json"
  where
    body ["v1","snapshots",key] f
      | length key == 64 && all hex key = Right (Snapshot key f)
    body ("v1":xs) f = do
      (s, rest) <- sourcePrefix xs
      recipe s rest f
    body _ _ = Left "expected /v1/"
    recipe source ("base":s:xs) f = do
      r <- Recipe source <$> ref s <*> operations xs
      pure (Compose r f)
    recipe _ _ _ = Left "expected base/REV after the repository"
