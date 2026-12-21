# anjz-win-harness

A Windows test harness for the **ANJZ** desktop app (Electron). It runs on GitHub's
`windows-latest` runner so the app can be installed, launched and photographed on a
real Windows machine — no source code of ANJZ lives in this repo.

## What the workflow does

1. Reads `version.json` from the public updates repo
   ([anjz-updates](https://github.com/abdulrhmansalem87-bot/anjz-updates)) to learn the
   current version and part names.
2. Downloads the 8 installer parts and joins them with `copy /b`.
3. Verifies the assembled installer: size `71306956` bytes, md5 `6ff42d718a822b6fcd259c9c994312f3`.
4. Installs it silently (`/S`).
5. Launches ANJZ, waits 15 s, then resizes the window to each of four sizes and captures it:
   `1440x813`, `1920x1080`, `1366x768`, `1280x720`.
6. Also captures the app viewport through Electron's own DevTools protocol
   (`scripts/cdp-shot.mjs`) as a second, pixel-exact source.
7. Uploads everything as the `anjz-windows-shots` artifact, together with the install
   exit code, the exe search, the app's stdout/stderr and the Windows application event log.

## Files

- `.github/workflows/win.yml` — the workflow (`workflow_dispatch` and `push` on `main`).
- `scripts/capture.ps1` — launches the app, resizes it, captures the window and the desktop.
- `scripts/cdp-shot.mjs` — viewport-exact screenshots via the DevTools protocol.

## Artifact layout

```
out/verify.txt        size + md5 of the assembled installer
out/install.txt       installer exit code and install seconds
out/exe-search.txt    every ANJZ exe / main.js found after install
out/app-log.txt       processes, event-log errors, userData dirs
out/shots/capture-log.txt
out/shots/win-<W>x<H>.png        real window capture (PrintWindow, then CopyFromScreen)
out/shots/desktop-<W>x<H>.png    full desktop capture at that step
out/shots/cdp-<W>x<H>.png        app viewport capture through DevTools
out/shots/app-stdout.txt / app-stderr.txt
```
