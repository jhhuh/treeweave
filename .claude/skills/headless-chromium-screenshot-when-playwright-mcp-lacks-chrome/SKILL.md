---
name: headless-chromium-screenshot-when-playwright-mcp-lacks-chrome
description: Use when you need a screenshot of a local page (e.g. treeweave's /docs) and the Playwright MCP fails with "Chromium distribution 'chrome' is not found at /opt/google/chrome/chrome" — covers a nixpkgs Chromium headless one-liner and running the daemon under overmind.
---

# Screenshot a local page without the Playwright MCP

In the bubblewrap sandbox, the Playwright MCP looks for Chrome at `/opt/google/chrome/chrome` and fails. Use Chromium from the flake's pinned nixpkgs instead:

```sh
nix develop -c overmind start -D        # Procfile runs the daemon on :7419
nix shell --inputs-from . nixpkgs#chromium -c chromium --headless=new --no-sandbox --disable-gpu \
  --user-data-dir="$SCRATCH/chrome-profile" --hide-scrollbars \
  --window-size=1100,3900 --screenshot=artifacts/screenshots/docs.png http://127.0.0.1:7419/docs
nix develop -c overmind quit
```

- `--screenshot` captures only the window, so set the height to the page length to get a full-page image.
- Put `--user-data-dir` in the session scratchpad, not the project.
- Read the PNG back and look at it before claiming the UI works. Rendering bugs, such as Markdown autolinks eating `<…>`, show up only there.
- Stop the daemon with `overmind quit`, never `kill`/`pkill`.
