# Muse Jailbreak

**Let Muse use your Chrome: your session, any website.**

Muse Jailbreak is a macOS menu bar app. Turn it on, share the tunnel URL and token with Muse, and Muse drives a dedicated Chrome on your Mac — seeing the screen and making real clicks, like you would.

No accounts. No configuration. Install → turn on → share → done.

---

## ⚠️ Service notice: fallback relay shutting down on 1 January 2027

This project is in maintenance mode. The self-hosted fallback relay
(`fallback.musejailbreak.com`) will be permanently shut down on
**1 January 2027**; from that date the app relies solely on Cloudflare Quick
Tunnel. The domain `musejailbreak.com` expires on 11 October 2027 and will
not be renewed. Why the relay existed, how it worked, and how to run your own
are documented in [FALLBACK.md](FALLBACK.md).

## ⚠️ Disclaimer

**Muse Jailbreak is an independent open-source project. It is not affiliated with, endorsed by, sponsored by, or connected to Meta Platforms, Inc., the Muse AI assistant, Google, or Chrome in any way.**

- "Muse" is a product of Meta, and "Chrome" is a trademark of Google. This project is built by an independent developer with no relationship to Meta or Google.
- **Use at your own risk.** This software gives an AI agent real control over a web browser on your computer, including the ability to click, type, and navigate any website where you are logged in. Only use it with agents you trust, and never leave it running unattended with access to sensitive accounts.
- The tunnel is provided by Cloudflare Quick Tunnel (a third-party service), with automatic fallback to a self-hosted sish server if Quick Tunnel is unavailable.
- **End-to-end encrypted.** All traffic through the tunnel is encrypted with AES-256-GCM using a key that never leaves your Mac except via the "Copy details" button. The tunnel operator (Cloudflare or the fallback server) only sees opaque encrypted bytes and **cannot** inspect your traffic. See [E2E.md](E2E.md) — the encryption is verifiable in the open-source code.
- This software is provided "as is", without warranty of any kind. The author is not liable for any actions taken through this bridge, including purchases, messages sent, or data accessed.
- By using this software, you accept full responsibility for what the connected agent does in your browser.

## Security review welcome

This project handles real browser control and authentication tokens. **We actively welcome security reviews** — if you find a vulnerability or have a concern, please [open an issue](https://github.com/pablosanzo/musejailbreak/issues). Responsible disclosure is appreciated.

---

## How it works

1. **Install** the app on your Mac (download the DMG from [Releases](https://github.com/pablosanzo/musejailbreak/releases)).
2. **Turn on** the bridge from the menu bar icon. The app starts a local WebSocket server and exposes it through a tunnel.
3. **Share** the tunnel URL, token, and E2E key with Muse (the "Copy details" button copies all three).
4. **Muse connects** using the Python client and drives your dedicated Chrome.

The dedicated Chrome is separate from your personal Chrome. Log in to your usual sites once — sessions persist.

### Tunnel providers (automatic failover)

The app tries tunnel providers in order. You see the same URL + token + E2E key regardless — the provider is transparent to you.

1. **Cloudflare Quick Tunnel** (primary) — zero-config, free, no account. `wss://xxx.trycloudflare.com`
2. **sish fallback** — self-hosted on `fallback.musejailbreak.com`, used only if Quick Tunnel fails. Same E2E encryption applies.
3. If both fail: *"No disponible en este momento. Vuelve más tarde."*

```
┌──────────────┐  wss:// (E2E encrypted)        ┌──────────────┐
│  Mac app     │◄──── [nonce][ciphertext] ─────►│  bridge_     │
│  (Swift)     │  Quick Tunnel or sish fallback │  client.py   │
│  Chrome CDP  │   (operator sees only bytes)   │  (Python)    │
└──────┬───────┘                                └──────┬───────┘
       │ TCP 127.0.0.1:9222                           │ TCP 127.0.0.1:9222
       │                                              │
┌──────▼───────┐                                ┌──────▼───────┐
│   Chrome     │                                │  Playwright  │
│   (dedicated │                                │  or any CDP  │
│    profile)  │                                │  client      │
└──────────────┘                                └──────────────┘
```

**No developer-operated relay in the data path.** The fallback sish server only forwards opaque encrypted bytes — it cannot read your traffic (see [E2E.md](E2E.md)). The E2E key is generated fresh on every activation and never sent over the network.

---

## For Muse (agent instructions)

If a user shares a Muse Jailbreak tunnel URL and token with you, here's how to connect and operate it.

### Connecting

```bash
pip install --user websockets cryptography
python3 client/bridge_client.py --tunnel "wss://xxx.trycloudflare.com" --token "xxx" --e2e-key "yyy" [--local-port 9222]
```

The app shows three values: the tunnel URL, the auth token, and the E2E key.
All three are required. See [E2E.md](E2E.md) for why the E2E key never travels
over the network and what the tunnel operator can (and cannot) see.

This exposes Chrome's DevTools Protocol on `127.0.0.1:9222` (or your chosen port). Connect with Playwright:

```python
p.chromium.connect_over_cdp("http://127.0.0.1:9222")
```

The client also exposes an HTTP endpoint for real OS-level clicks:
- `POST http://127.0.0.1:9222/osclick` with JSON `{"x": 123, "y": 456}`

### If you can't connect (Cloudflare 403)

If the WebSocket handshake fails with HTTP 403 "Your request was blocked", Cloudflare is blocking your network from reaching `trycloudflare.com`. This is not a problem with the user's setup.

Tell the user: **"I can't reach the Quick Tunnel (Cloudflare is blocking my network). Go back to the menu bar and click 'Try fallback instead', then share the new URL with me."**

The fallback uses a self-hosted sish server with the same E2E encryption. The user just clicks the button and shares the new URL — same token, same E2E key flow.

### Connection discipline

**Connect once and stay connected.** The client has no timeout and does not disconnect on its own.

1. **Do not kill the client** to "test" — test with the connection alive. Killing it turns the user's status dot from green to yellow and breaks trust.
2. **If the tunnel drops**, the client retries automatically. No intervention needed.
3. **Never run a second client** against the same tunnel without killing the first — the local port will be busy (`address already in use`).
4. **Leave the client running** when your turn ends. Another session will inherit it. Only disconnect if the user explicitly asks or turns off the bridge.

### Operating the browser (computer use)

See [COMPUTER_USE.md](COMPUTER_USE.md) for the full guide. The golden rules:

- **Vision-first.** Screenshot → locate visually → click coordinates → verify visually. The DOM lies; vision doesn't.
- **Real clicks first.** Use the `/osclick` endpoint (real CGEvent clicks at the OS level). Use synthetic CDP clicks only if the real click fails.
- **Never use `document.querySelector().click()`** or synthetic `dispatchEvent` — modern frameworks (React, etc.) ignore them silently.
- **Navigate sensitive pages by clicking through the UI**, not by direct URL navigation (which can trigger re-authentication).
- **Before any purchase:** show the full cart (items, quantities, total), verify the delivery address and payment method, and confirm with the user.
- **After test operations:** leave the cart exactly as you found it.

### Architecture notes for implementers

- **App** (`app/`, Swift, no external dependencies): menu bar app, WebSocket server via Network.framework, Cloudflare Quick Tunnel via bundled `cloudflared`, dedicated Chrome with persistent profile.
- **Client** (`client/bridge_client.py`, Python): WebSocket guest, multiplexes TCP streams over the tunnel, exposes local CDP + `/osclick`.
- **Protocol** (`PROTOCOL.md`): frame format and handshake spec.

---

## Updates & minimum version

The app checks a tiny remote manifest — [`version.json`](version.json) in
this repo — at launch, every 12 hours, and when the menu bar popover opens
(at most once an hour). If the installed build is below `minimumVersion`,
the bridge won't start and the popover shows an **Update required** panel
with a button to [musejailbreak.com](https://musejailbreak.com), where the
download always serves the latest release.

Design choices (deliberately basic):

- **Fail-open:** if the check can't be completed (offline, network error,
  unreadable manifest), the app keeps working normally.
- **Sticky verdict:** once a check has confirmed the build is outdated,
  the block is stored locally and stays in effect offline until a later
  successful check lifts it — turning off Wi-Fi doesn't bypass it.
- **Operator instructions:** to force every user onto a newer build, first
  publish and test the new DMG, then bump `minimumVersion` in
  `version.json` and push. Propagation via raw.githubusercontent.com takes
  ~5 minutes. Never raise the minimum above a build whose download you
  haven't just verified.

## Building the Mac app

```bash
cd app && ./build.sh    # requires Xcode Command Line Tools
# Output: .build-dist/Muse_Jailbreak.dmg
```

Drag to Applications. First launch: right-click → Open (unsigned developer).

The app needs **Accessibility permission** (for real clicks) — it guides you through this on first run.

## License

MIT. See [LICENSE](LICENSE).
