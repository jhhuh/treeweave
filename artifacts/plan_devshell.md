# Plan: add a devShell to flake.nix

Goal: `nix develop` gives a working GHC + cabal environment for `backend/`, plus the runtime and test tools.

1. Move the `backend` Haskell derivation into a shared `backendFor pkgs` function so `packages` and `devShells` use the same dependency list (no third copy).
2. `devShells.default = mkShell { inputsFrom = [ (backendFor pkgs).env ]; packages = [ cabal-install gitMinimal curl gzip python3 overmind tmux ]; }`.
   - `.env` supplies GHC with exactly the `executableHaskellDepends` packages.
   - overmind and tmux per the user's global rules for per-project services.
3. Verify:
   - `nix develop -c bash -c 'cd backend && cabal build'` → builds offline against the GHC package db.
   - `nix build` still produces `result/bin/treeweave`; `python3 test/integration.py --executable result/bin/treeweave` passes.
   - `nix flake check` passes.
4. Update CLAUDE.md (drop "no devShells" note, add the `nix develop` commands).
