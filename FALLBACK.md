# The self-hosted fallback relay: history, design, and how to run your own

**Status: being decommissioned.** The fallback relay described in this document
(`fallback.musejailbreak.com`) will be permanently shut down on
**1 January 2027**, when the project enters maintenance mode. This document is
kept so that anyone can understand why it existed, how it worked, and how to
replicate it for their own deployment. The app code that speaks to the relay
(`SishManager.swift`) stays in the repository: point it at your own server and
the fallback works again.

## Why it existed

Muse Jailbreak's primary transport is a Cloudflare Quick Tunnel: free, zero
configuration, nothing to sign up for. That convenience comes with a single
point of failure that the project does not control:

- Quick Tunnels are anonymous and can be blocked or rate limited by some
  networks and egress proxies.
- If Cloudflare has an outage, every bridge goes down with it.
- Some agents run in sandboxes whose outbound traffic passes through
  Cloudflare itself, and Cloudflare blocks Worker to tunnel loops, which made
  the primary transport unreachable from exactly the kind of environment an
  agent is likely to live in.

The design rules in [DESIGN.md](DESIGN.md) required a second, independent
transport with transparent failover, and required that no relay operator,
including this project's own server, could ever read the traffic. The fallback
relay was that second transport: a small self-hosted server that only ever
forwarded opaque, end-to-end encrypted bytes (see [E2E.md](E2E.md)).

## History

- **12 October 2026.** The fallback server is provisioned and the sish based
  fallback ships in the app: a Hetzner Cloud CAX11 VPS (ARM, 2 vCPU) in
  Falkenstein, Germany, named `musejailbreak-fallback`, running sish and Caddy
  in Docker. The server is hardened the same day: key only SSH for
  administration, a cloud firewall allowing only the ports listed below, and
  a monthly cost alert. Total running cost: about 7 EUR per month, flat, not
  per user.
- **October 2026.** The fallback is verified end to end with real browsing
  sessions driven through it, with the same E2E guarantees as the primary
  transport. It stays in production as the second failover step: invisible
  when Quick Tunnel works, one click ("Switch to fallback") when it does not.
- **6 December 2026.** The project enters maintenance mode. Keeping a paid
  server alive for a transport that is almost never needed no longer makes
  sense, so the relay is scheduled for shutdown.
- **1 January 2027.** The fallback server is deleted. From this date the app
  relies solely on Cloudflare Quick Tunnel. The project domain itself,
  `musejailbreak.com`, expires on 11 October 2027 and will not be renewed.

Nothing about the shutdown is a security incident or a dispute: the relay is
being retired because the project is winding down, and this document is the
receipt.

## How it worked

### Components

| Piece | What it did |
|---|---|
| **sish** ([antoniomika/sish](https://github.com/antoniomika/sish), Docker) | Accepts SSH connections from the app and exposes the requested TCP forwarding. It forwards raw TCP and never parses the HTTP or WebSocket traffic inside. |
| **Caddy** (Docker) | Terminates TLS on 443 for `tunnel.fallback.musejailbreak.com` (automatic Let's Encrypt certificates) and reverse proxies to the forwarded port. |
| **The Mac app** (`SishManager.swift`) | Opens the tunnel with the system `ssh` binary and supervises it, restarting it if it drops after being established. |
| **Cloud firewall** (Hetzner) | Only the ports below were reachable from the internet. |

### Ports

| Port | Reachable from | Purpose |
|---|---|---|
| 22/tcp | internet | Server administration, key only (password auth disabled) |
| 2222/tcp | internet | sish SSH endpoint: the app connects here to open its tunnel |
| 80/tcp, 443/tcp | internet | Caddy: HTTP to HTTPS redirect and TLS termination |
| 10443/tcp | Docker bridge only, **not** public | The forwarded port: the app's local bridge, exposed by sish, reached by Caddy over the bridge |

Outbound traffic from the server was also restricted to DNS, NTP, HTTP and
HTTPS.

### DNS

Two records pointed at the server:

- `fallback.musejailbreak.com`: the SSH endpoint the app connects to.
- `tunnel.fallback.musejailbreak.com`: the public HTTPS URL the agent
  connects to, served by Caddy.

### Traffic flow

1. The user turns the bridge on and chooses (or the app falls back to) the
   fallback transport.
2. The app runs the system `ssh` in the background, roughly:
   `ssh -N -T -p 2222 -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -R 10443:127.0.0.1:<local port> fallback.musejailbreak.com`
3. sish accepts the connection and binds port 10443 on the server to the
   app's local bridge port. The forwarding is raw TCP: sish sees a byte
   stream, nothing more.
4. Caddy terminates TLS for `https://tunnel.fallback.musejailbreak.com` and
   proxies the connection to port 10443 over the Docker bridge.
5. The agent connects to that URL and speaks the normal bridge protocol. As
   with every transport, the payload is AES-256-GCM encrypted end to end:
   sish, Caddy and the server operator only ever see opaque bytes and cannot
   read or forge traffic (see [E2E.md](E2E.md)).
6. If the `ssh` process dies after the tunnel was established, the app
   notices and re-establishes it instead of leaving the fallback silently
   dead.

## How to replicate it

You need: a small VPS with a public IP, Docker, and a domain (or subdomain)
you control.

1. **Provision the server.** Anything with 1 to 2 GB of RAM is plenty; the
   relay is a dumb pipe. Install Docker.
2. **Run sish and Caddy.** A minimal `docker-compose.yml`:

   ```yaml
   services:
     sish:
       image: antoniomika/sish:latest
       command: --ssh-address=:2222 --http-address=:8080 --bind-random-ports=false --bind-port=10443
       ports:
         - "2222:2222"
       restart: unless-stopped
     caddy:
       image: caddy:latest
       ports:
         - "80:80"
         - "443:443"
       volumes:
         - ./Caddyfile:/etc/caddy/Caddyfile
         - caddy_data:/data
       restart: unless-stopped
   volumes:
     caddy_data:
   ```

   Adjust the exact sish flags to your version; what matters is that sish
   listens for SSH on 2222 and binds the forwarded TCP port 10443.

3. **Terminate TLS in Caddy.** A minimal `Caddyfile`:

   ```
   tunnel.fallback.example.com {
       reverse_proxy 172.17.0.1:10443
   }
   ```

   (172.17.0.1 is the Docker bridge gateway, where the sish published port
   is reachable from the Caddy container. Your bridge address may differ.)

4. **Point DNS at the server.** Create A records for
   `fallback.example.com` and `tunnel.fallback.example.com` with the
   server's IP.
5. **Firewall it.** Inbound: 22 (admin, key only), 2222, 80, 443. The
   forwarded port (10443) must **not** be publicly reachable; it is only
   for Caddy over the bridge. Restrict outbound to DNS, NTP, 80 and 443.
6. **Harden SSH.** Disable password authentication for administration
   (`PasswordAuthentication no`, `PermitRootLogin prohibit-password`) and
   use keys.
7. **Point the app at your server.** In
   `app/Sources/MuseJailbreak/SishManager.swift`, change
   `SishManager.sishDomain` from `fallback.musejailbreak.com` to your
   domain and rebuild the app (see [BUILD.md](BUILD.md)). The sub domain
   `tunnel.` and the port layout above are the conventions the code
   expects.
8. **Test it like the project did.** Turn the bridge on, switch to the
   fallback from the menu, and have an agent complete a real task through
   it. A tunnel that has only been curled has not been tested.

## What remains after the shutdown

- The app keeps working over Cloudflare Quick Tunnel.
- `SishManager.swift` and this document stay in the repository, so the
  fallback can be resurrected by anyone willing to run a small server.
- The E2E design ([E2E.md](E2E.md)) is transport agnostic and unchanged.
