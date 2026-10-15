# BUILD.md — Muse Jailbreak

How to build each piece from scratch. The macOS app compiles **on the Mac**
(Swift/AppKit don't exist on Linux); the client is verified on any machine
with Python.

## 1. macOS app (on the user's Mac)

Requirements: macOS 13+, Xcode Command Line Tools, Google Chrome in
`/Applications`.

```bash
cd app
./build.sh
```

The script:
1. Checks `swift` (if missing: `xcode-select --install` and retry).
2. `swift build -c release`
3. Assembles `Muse Jailbreak.app` (`Contents/MacOS/MuseJailbreak`,
   `Info.plist` with `LSUIElement=true`, `PkgInfo`, best-effort ad-hoc signing).
4. Creates `.build-dist/Muse_Jailbreak.dmg` with `hdiutil` (app + symlink to
   /Applications).

Installation: open the DMG → drag to Applications → run.
First launch (no developer signature): **right-click → Open**.

Architecture: the app runs a local WebSocket server (Network.framework) and
exposes it through an ephemeral Cloudflare Quick Tunnel (`cloudflared tunnel
--url`), with a fresh 128-bit token on every activation. No developer-operated
relay exists — traffic goes directly from the agent to the user's Mac through
Cloudflare's tunnel infrastructure.

## 2. Python client (any machine)

```bash
pip install --user -r client/requirements.txt   # websockets
python3 client/bridge_client.py --tunnel wss://xxx.trycloudflare.com --token xxx [--local-port 9222]
```

## 3. Verification

```bash
# Client: protocol end-to-end against mock (6 tests)
cd client
python3 test_e2e.py
```

## 4. Website

Static site in `web/`. Deploy with Vercel:

```bash
cd web && vercel deploy --prod
```

Custom domain `musejailbreak.com` is configured in the Vercel project;
DNS points to Vercel from Cloudflare (domain stays registered at Cloudflare).

## 5. Reproducibility

The whole project lives in `~/workspace/musejailbreak/` (the VM is replaced
often; nothing survives outside `~`). No secrets in the code: tunnel URLs and
tokens are ephemeral and generated at runtime.
