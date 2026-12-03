# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

Treeweave is a loopback HTTP daemon (Haskell, Warp) that composes a Git tree from a recipe URL (base revision plus `pick`/`delta`/`rebase`/`pr-delta` operations) and serves it as a tarball plus a JSON manifest. `README.md` is the user-facing reference for the URL grammar and CLI; don't duplicate it here.

## Commands

```sh
nix develop -c bash -c 'cd backend && cabal build'   # dev build; binary via `cabal list-bin treeweave`
nix develop -c bash -c 'python3 test/integration.py --executable "$(cd backend && cabal list-bin treeweave)"'
nix build                      # wrapped binary at result/bin/treeweave (git, curl, gzip on PATH)
nix flake check                # builds, then runs test/integration.py in the sandbox
nix run . -- --repo NAME=/abs/path --port 7419 --cache DIR
python3 test/integration.py --executable "$PWD/result/bin/treeweave"             # fast loop after nix build
python3 test/integration.py --with-nix --executable "$PWD/result/bin/treeweave"  # adds flake lock/update/replay
(cd backend && cabal run treeweave)   # needs GHC, cabal, git, curl, gzip on PATH
nix develop -c overmind start -D      # Procfile: daemon on :7419 (API page at /docs); stop with `overmind quit`
```

- The devShell takes GHC and its packages from the backend derivation's `.env` (`backendFor` in `flake.nix`), so cabal builds offline; ignore the "package list does not exist" warning. It also provides git, curl, gzip, python3, overmind and tmux.
- Flakes only see git-tracked files: `git add` new files before `nix build` / `nix develop`.
- There is one test: `integration.py` runs a single sequential `check()` against local fixture repos. There is no per-test selector and no linter (`-Wall` in the cabal file is the only static check).
- `nix flake check` runs the test without `--with-nix`; run that variant by hand.
- On Linux, `nix flake check` also runs NixOS VM tests for `nix/nixos-module.nix` and `nix/home-module.nix` (`nix build .#checks.x86_64-linux.nixos-module -L` to run one). Builds go to the host's Nix daemon, which has KVM. Both modules share their options and the systemd `ExecStart` escaping in `nix/common.nix`.

## Things that span files

- **Dependencies are listed twice.** `flake.nix` uses `haskellPackages.mkDerivation` (in `backendFor`, shared by the package and the devShell) with a hand-written `executableHaskellDepends`, not `callCabal2nix`. A new package goes in both `backend/treeweave.cabal` and `flake.nix`; a new module goes in `other-modules`.
- **Snapshot IDs are a compatibility surface.** The ID is SHA-256 of the encoded `plan` JSON in `Engine.compose` (`schema`, `git --version` string, source, base, steps). Changing the plan's fields or their encoding changes every ID, which breaks pinned `/v1/snapshots/ID/` URLs and consumers' `flake.lock` files. The same holds for archive bytes (`git archive` flags, `--prefix=source/`, mtime from the base commit): Nix records a `narHash`.
- **flake-compose compatibility is intentional.** The old-cache fallback in `Main.defaultCache`, the `flake-compose` symlink in `flake.nix`, the `FLAKE_COMPOSE_GITHUB_TOKEN` fallback and the `refs/compose/` ref namespace all exist for upgrades from the previous name. Don't rename them away.
- **Routes live in the `Api` type.** A new route goes in `Api.hs` and in `Main.server`; the compiler rejects a mismatch. Its `/docs` entry comes from `ToSample`/`ToCapture` instances next to the type. The recipe grammar is not in the type: when `Recipe.hs` changes, update `Api.recipeGrammar` and the README table by hand.
- **Test coverage is alias-only.** The integration test uses local repos via `--repo`. The GitHub/GitLab branches of `Engine.prBounds` and `Engine.api` (forge REST calls through `curl`) are not exercised by any test.

## Architecture

Modules in `backend/app/`:

- `Recipe.hs` — pure URL grammar: `parseRecipe` (segments after `/v1/`, without the file name) and `snapshotKey`. `~` in a ref stands for `/`; a `from/SOURCE` donor prefix binds to exactly one following op.
- `Api.hs` — the Servant `Api` type: routes, content types, and header value types whose values are fixed by type (`Immutable`, `Revalidate`, `NoStore`). `RecipePath` is a custom combinator (built on `Servant.Server.Internal`) that hands every segment but the last to `parseRecipe`; stock captures take one segment or all.
- `Docs.hs` — the `/docs` HTML page, built once at startup from servant-docs Markdown via commonmark. Holds an orphan `HasDocs` instance so streamed responses show their headers (needs `PolyKinds`).
- `Engine.hs` — everything that touches Git, the forges and the cache.
- `Main.hs` — CLI, handlers, `loopbackOnly` middleware, error formatters, file streaming.

Request flow for a compose URL:

1. `loopbackOnly` checks Host/Origin/method, then Servant routes; `RecipePath` parses the recipe (failure: fatal 400; unknown paths: 404).
2. `compose` picks a bare mirror under `CACHE/repos/`, keyed by `sha256(base remote)` plus `-shallow` or `-history`. Donor remotes are fetched into the base's mirror under `refs/compose/<hash>`. The history mirror is used only when the recipe has a `rebase` or an alias `pr-delta`; everything else uses `--depth=1` fetches.
3. Every op is resolved to a `Step` holding `Change old tip` pairs (one per op, or one per commit for `rebase`). Resolution is memoized per request so a branch named twice resolves to the same commit. `pick` reads parent IDs with `cat-file` because shallow fetches hide parents from history walks.
4. The resolved plan is hashed into the snapshot key. If `CACHE/snapshots/KEY/` is absent, each change is applied with `git merge-tree --write-tree --merge-base=OLD OURS TIP` over trees (no commits are created), then `git archive` and the manifest are written to a temp dir and published by `renameDirectory`.
5. `Main.server` streams the file in 64 KiB chunks with an explicit `Content-Length`. Recipe URLs are `no-cache` and carry `Link: <…/v1/snapshots/KEY/source.tar.gz>; rel="immutable"` (built with `safeLink`); snapshot URLs are served immutable and never touch Git.

Invariants worth keeping:

- **Locking**: one exclusive file lock per mirror (`CACHE/locks/<repoKey>`) held for the whole compose, and one per snapshot key. Mirror init and snapshot publication are both temp-dir-then-rename, so a failure leaves nothing half-written. The test fires four concurrent cold requests and expects identical bytes.
- **Git isolation**: `newEngine` builds an environment that strips inherited `GIT_*`, disables system/global config and prompts; `gitProcess` adds `--no-replace-objects` and disables hooks and auto-gc. `initRepo` writes `info/attributes` to neutralise `export-ignore`, `export-subst`, eol and ident so the archive equals the Git tree; the test asserts each of these.
- **Errors**: Engine code throws `HTTPFailure status msg`, which `Main.engineIO` turns into `Api.plainError` (plain text, `no-store`); Servant's own 404/400 go through the same helper via `errorFormatters`. In use: 400 grammar or invalid ref, 404 unknown alias or snapshot, 409 merge conflict (with step and paths), 422 non-linear rebase / merge pick / ambiguous PR base, 429 GitHub rate limit, 502 fetch or forge failure, 500 local git/IO failure.
- **Loopback only**: `Main.loopbackOnly` requires `Host` to be `127.0.0.1:PORT` or `localhost:PORT`, rejects any request with an `Origin` header, and allows only GET/HEAD. Aliases must be absolute paths or `https/http/ssh/file` URLs.
