# Treeweave

Treeweave serves a Git source tree assembled from a URL. For example, a release job can ask for the tip of a stable branch with one commit from a contributor’s fork and one upstream pull request applied, in that order. The response is a tarball you can unpack with ordinary tools. A companion JSON file records which commits went into it.

The Haskell daemon works in its own local Git cache. It leaves the source repositories and their branches untouched.

## Start the daemon

From the unpacked project directory, run:

```sh
nix run .
```

Alternatively, with GHC and Cabal installed, run the following from the same directory. Put Git, curl and gzip on your PATH. The Nix package supplies these tools and pins Git 2.54.

```sh
(cd backend && cabal run treeweave)
```

The daemon listens on `127.0.0.1:7419` in the foreground. To try it from a second terminal, download a tagged release of Git itself:

```sh
server=http://127.0.0.1:7419
curl -fsS "$server/v1/github/git/git/base/tag:v2.45.1/source.tar.gz" -o git-source.tar.gz
tar tzf git-source.tar.gz | head
```

## Take a change from another fork

Suppose your upstream repository has a `stable` branch, a contributor has a `fix-build` branch, and you want its last commit. Register both repositories when starting the daemon. Replace the paths with local clones or Git remote URLs.

```sh
nix run . -- --repo upstream=/absolute/path/to/project --repo contributor=/absolute/path/to/fork
```

In a second terminal:

```sh
recipe=http://127.0.0.1:7419/v1/repo/upstream/base/stable/from/repo/contributor/pick/fix-build
curl -fsS "$recipe/source.tar.gz" -o release-source.tar.gz
curl -fsS "$recipe/recipe.json"
```

`base/stable` selects the starting tree from upstream. `from/repo/contributor/pick/fix-build` applies the change introduced by the tip commit of the contributor’s branch. To take the entire linear topic, use `from/repo/contributor/rebase/FORK_POINT/fix-build`, substituting the commit where the topic began branching off. The fork point itself is excluded.

**A donor applies to one operation.** If you append `/pr-delta/42` to the recipe, Treeweave looks up review 42 in upstream. To take review 42 opened against the contributor’s fork, append `/from/repo/contributor/pr-delta/42`. A PR opened by a contributor against upstream carries the *upstream* PR number.

## URL reference

```text
/v1/SOURCE/base/REV[/OP...]/source.tar.gz
/v1/SOURCE/base/REV[/OP...]/recipe.json
/v1/snapshots/ID/source.tar.gz
/v1/snapshots/ID/recipe.json
```

A running daemon serves this reference, generated from its Servant API type, at `http://127.0.0.1:7419/docs`.

A source is `github/OWNER/REPO`, `gitlab/GROUP/REPO`, or an alias registered with `--repo NAME=URL` and referenced as `repo/NAME`. Aliases also work for Codeberg, self-hosted forges and nested GitLab groups. A revision is a branch, a tag prefixed with `tag:`, or a full 40-character lowercase SHA-1. Write `release~testing` for the branch `release/testing`. A short hex string resolves as a branch name.

| Operation | Change applied to the accumulated tree |
| --- | --- |
| `pick/REV` | Apply the difference between the commit’s parent and the commit. A root commit uses the empty tree. For a merge commit, select a parent with `delta/PARENT/MERGE`. |
| `delta/OLD/TIP` | Apply the net change from OLD to TIP in one three-way merge. |
| `rebase/OLD/TIP` | Replay the commits after OLD through TIP, oldest first. The range must be linear. |
| `pr-delta/N` | Apply a GitHub PR or GitLab MR as one change, from the review’s merge base to its head. |
| `from/SOURCE/OP` | Resolve this operation’s revisions or review number in SOURCE. |

GitHub and GitLab review URLs use their forge APIs. For an alias, `pr-delta/N` requires a two-parent `refs/pull/N/merge` preview. When a forge has no such ref, use `delta/OLD/TIP`. An explicit delta also works when a GitHub API quota is exhausted. For authenticated GitHub API requests, set `TREEWEAVE_GITHUB_TOKEN` before starting the daemon.

## Pin and inspect a snapshot

Branches, tags and open reviews can move between requests. To download an archive and obtain the manifest for **those exact bytes**, save the headers from that download:

```sh
curl -fsS -D headers.txt "$recipe/source.tar.gz" -o release-source.tar.gz
```

The `Link` header with `rel="immutable"` gives the URL ending in `/v1/snapshots/ID/source.tar.gz`. Fetch `recipe.json` from that same directory to see the resolved base, donors, ordered steps, Git version and resulting Git tree ID. The snapshot ID hashes the resolved plan. Different plans can produce the same tree. On a conflict, Treeweave returns HTTP 409 with the failing step and paths. Earlier snapshots stay available.

The default Linux cache is `$XDG_CACHE_HOME/treeweave` or `~/.cache/treeweave`. Use `--cache DIR` to choose where snapshots live and `--port PORT` to change the listener. To serve a pinned URL on another machine, copy the matching `snapshots/ID/` directory into its cache and start Treeweave on the same port. Cached snapshots remain until you remove them.

Most recipes use shallow Git fetches. A linear rebase or an alias PR preview needs ancestry and uses a separate full-history cache, which can make the first request for a large repository expensive. Archives preserve tracked contents, executable bits and symlinks. Submodules stay unexpanded and LFS files contain their committed pointers.

## Use a snapshot as a Nix flake input

Use the recipe URL in your consuming project’s `flake.nix`. This example applies nixpkgs PR 410328, the git-review update, to its historical target revision.

```nix
{
  inputs.nixpkgs.url = "http://127.0.0.1:7419/v1/github/NixOS/nixpkgs/base/cd6662f6e6a4146a39f39c0c67565a57c82ca91d/pr-delta/410328/source.tar.gz";

  outputs = { self, nixpkgs }: {
    packages.x86_64-linux.default = nixpkgs.legacyPackages.x86_64-linux.git-review;
  };
}
```

Run `nix flake lock` to record the immutable snapshot URL and Nix’s `narHash`. To follow a channel, replace the base commit with `nixos-unstable`. Run `nix flake update nixpkgs --refresh` when you want to resolve that recipe again. The daemon must be reachable when Nix needs to fetch the source. A loopback URL refers to the machine performing that fetch.

## Run as a service

The flake provides a NixOS module and a home-manager module. Both accept the same options: `enable`, `package`, `port`, `repos` and `environmentFile`. To authenticate GitHub API requests without putting the token in the Nix store, point `environmentFile` at a file that contains `TREEWEAVE_GITHUB_TOKEN=...`.

Add the input to your system flake with `inputs.treeweave.url = "github:jhhuh/treeweave";`, pass `inputs` to your modules, then enable the service:

```nix
{ inputs, ... }:
{
  # A system service with its cache in /var/cache/treeweave
  imports = [ inputs.treeweave.nixosModules.default ];
  services.treeweave = {
    enable = true;
    repos.upstream = "https://example.org/project.git";
    environmentFile = "/run/secrets/treeweave.env";
  };
}
```

The NixOS service runs as the system user `treeweave`. A local path in `repos` must be readable by that user, for example through file ownership, group membership or world-readable permissions.

For home-manager, import `inputs.treeweave.homeModules.default` and set the same `services.treeweave` options. It runs a systemd user service with the default cache in `~/.cache/treeweave`, so local repositories in your home directory work as aliases. It supports Linux only.

## Upgrading from flake-compose

Existing recipe and snapshot URLs work as written. On first use, Treeweave reuses the old default cache if it contains snapshots and the new default directory does not exist. If you previously set `--cache`, pass the same directory. The Nix package also provides the old command name for scripts. `TREEWEAVE_GITHUB_TOKEN` takes precedence over the previous `FLAKE_COMPOSE_GITHUB_TOKEN` setting.

## Check the implementation

```sh
nix flake check
nix build
python3 test/integration.py --with-nix --executable "$PWD/result/bin/treeweave"
```

The integration test compares a composed tree with Git’s own cherry-pick result and exercises fork selection, conflicts, concurrent requests, cached snapshots after restart, and the response headers clients rely on. The extended Nix test creates a lock, updates it, then fetches the old lock in a fresh store after the upstream repository disappears. On Linux, `nix flake check` also boots NixOS VMs that run the NixOS and home-manager modules and fetch an archive from each.

The URL grammar lives in `backend/app/Recipe.hs`, Git resolution and snapshot publication in `backend/app/Engine.hs`, the HTTP routes as a Servant type in `backend/app/Api.hs`, the generated `/docs` page in `backend/app/Docs.hs`, handlers and the CLI in `backend/app/Main.hs`, and the service modules in `nix/`.

## Credits

Ji-Haeng Huh proposed Treeweave and used Codex in ChatGPT to write its initial implementation.
