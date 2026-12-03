# Devlog

## 2026-12-04T06:34+09:00 — repo setup, CLAUDE.md, devShell

- Project arrived without git. Ji-Haeng Huh proposed Treeweave and used Codex in ChatGPT to write its initial implementation. Initialized `main`, `.gitignore` for `result*`, `.direnv/`, `dist-newstyle/`.
- Added CLAUDE.md (commands, cross-file gotchas, architecture). Verified `nix build` + `python3 test/integration.py --executable result/bin/treeweave` pass.
- Added `devShells.default`. Decision: move the Haskell derivation into `backendFor pkgs` and use `mkShell { inputsFrom = [ (backendFor pkgs).env ]; }` so the devShell reuses the existing dependency list instead of adding a third copy. Added overmind and tmux per global rules; no Procfile yet (not requested).
- Verified: cabal build in devShell works offline (only a "package list does not exist" warning); integration test passes against the cabal binary; `nix flake check` passes. Logs in `artifacts/logs/`.
- Remote: public GitHub repo `jhhuh/treeweave` created with gh at user's request.
- Attribution: use the user's sentence verbatim — "Ji-Haeng Huh proposed Treeweave and used Codex in ChatGPT to write its initial implementation." History was rewritten and force-pushed at the user's request so earlier attribution wording does not appear in any commit.
