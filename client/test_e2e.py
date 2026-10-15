#!/usr/bin/env python3
"""
Test end-to-end del protocolo Muse Jailbreak (sin red externa, sin macOS).

Cadena probada:
    [test TCP] -> bridge_client.py (guest real, subprocess)
        -> mock_relay (réplica fiel de relay/worker.js)
        -> host_bridge (réplica en Python de la lógica host de la app Swift)
        -> mock_chrome (echo TCP)

Verifica: emparejamiento por código, frames OPEN/DATA/CLOSE íntegros en
ambos sentidos, streams concurrentes, payload grande (chunking) y
propagación de cierres.

Uso: python3 test_e2e.py
"""

import asyncio
import json
import os
import struct
import sys
import urllib.parse

try:
    from websockets.asyncio.server import serve as ws_serve
    from websockets.asyncio.client import connect as ws_connect
except ImportError:
    from websockets import serve as ws_serve, connect as ws_connect

HERE = __file__.rsplit("/", 1)[0]
RELAY_PORT = 18765
CHROME_PORT = 19922
LOCAL_PORT = 19222
CODE = "7-test-code"

# Si se define, se usa un relay externo real en vez del mock
# (p. ej. MUSEJAILBREAK_TEST_RELAY=ws://127.0.0.1:18766 para node-server.mjs)
EXTERNAL_RELAY = os.environ.get("MUSEJAILBREAK_TEST_RELAY")

FLAG_OPEN, FLAG_DATA, FLAG_CLOSE = 0x01, 0x02, 0x04


def enc(sid, flags, payload=b""):
    return struct.pack(">IB", sid, flags) + payload


def dec(buf):
    sid, flags = struct.unpack(">IB", buf[:5])
    return sid, flags, buf[5:]


def ws_target(ws):
    req = getattr(ws, "request", None)
    if req is not None:
        qs = getattr(req, "query_string", "") or ""
        return req.path + ("?" + qs if qs else "")
    return getattr(ws, "path", "/") or "/"


# ---- mock relay: réplica de relay/worker.js --------------------------------
rooms = {}


async def mock_relay_handler(ws):
    target = ws_target(ws)
    parsed = urllib.parse.urlparse(target)
    code = parsed.path.split("/p/")[-1]
    role = urllib.parse.parse_qs(parsed.query).get("role", [None])[0]
    if role not in ("host", "guest") or not code:
        await ws.close(code=4003, reason="bad role/code")
        return
    room = rooms.setdefault(code, {"host": None, "guest": None})
    if room[role] is not None:
        await ws.close(code=4002, reason="role taken")
        return
    room[role] = ws
    peer = None
    try:
        if room["host"] and room["guest"]:
            note = json.dumps({"type": "paired"})
            await room["host"].send(note)
            await room["guest"].send(note)
            peer = room["host"] if role == "guest" else room["guest"]
        async for msg in ws:
            if isinstance(msg, str):
                continue
            if peer is None:
                peer = room["host"] if role == "guest" else room["guest"]
            if peer is not None:
                try:
                    await peer.send(msg)  # opaco, sin interpretar
                except Exception:
                    break
    finally:
        if room[role] is ws:
            room[role] = None
        other = room["host"] if role == "guest" else room["guest"]
        if other is not None:
            try:
                await other.close(code=4000, reason="peer gone")
            except Exception:
                pass
            rooms[code] = {"host": None, "guest": None}


# ---- mock chrome: echo TCP ---------------------------------------------------
async def mock_chrome_handler(reader, writer):
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    finally:
        writer.close()


# ---- host_bridge: réplica de la lógica host de la app Swift ------------------
async def host_bridge(relay_url):
    streams = {}

    async def chrome_to_ws(sid, reader, ws):
        try:
            while True:
                data = await reader.read(65536)
                if not data:
                    break
                await ws.send(enc(sid, FLAG_DATA, data))
        finally:
            try:
                await ws.send(enc(sid, FLAG_CLOSE))
            except Exception:
                pass

    async with ws_connect(f"{relay_url}/p/{CODE}?role=host",
                          max_size=None) as ws:
        async def tcp_closed(sid):
            streams.pop(sid, None)

        async for msg in ws:
            if isinstance(msg, str):
                continue
            sid, flags, payload = dec(msg)
            if flags & FLAG_OPEN:
                reader, writer = await asyncio.open_connection("127.0.0.1", CHROME_PORT)
                streams[sid] = writer
                asyncio.create_task(chrome_to_ws(sid, reader, ws))
            elif flags & FLAG_DATA:
                w = streams.get(sid)
                if w:
                    w.write(payload)
                    await w.drain()
            elif flags & FLAG_CLOSE:
                w = streams.pop(sid, None)
                if w:
                    w.close()


# ---- test --------------------------------------------------------------------
results = []


def check(name, cond):
    results.append((name, bool(cond)))
    print(("PASS " if cond else "FAIL ") + name, flush=True)


async def wait_tcp(port, timeout=15):
    import time
    t0 = time.time()
    while time.time() - t0 < timeout:
        try:
            r, w = await asyncio.open_connection("127.0.0.1", port)
            w.close()
            return True
        except OSError:
            await asyncio.sleep(0.2)
    return False


async def echo_once(payload: bytes) -> bytes:
    reader, writer = await asyncio.open_connection("127.0.0.1", LOCAL_PORT)
    writer.write(payload)
    await writer.drain()
    out = await asyncio.wait_for(reader.readexactly(len(payload)), 15)
    writer.close()
    return out


async def main():
    relay_url = EXTERNAL_RELAY
    relay_srv = None
    if relay_url is None:
        relay_srv = await ws_serve(mock_relay_handler, "127.0.0.1", RELAY_PORT, max_size=None)
        relay_url = f"ws://127.0.0.1:{RELAY_PORT}"
    else:
        print(f"Relay externo: {relay_url}", flush=True)
    chrome_srv = await asyncio.start_server(mock_chrome_handler, "127.0.0.1", CHROME_PORT)
    host_task = asyncio.create_task(host_bridge(relay_url))
    await asyncio.sleep(0.5)

    proc = await asyncio.create_subprocess_exec(
        sys.executable, f"{HERE}/bridge_client.py",
        "--code", CODE, "--relay", relay_url,
        "--local-port", str(LOCAL_PORT),
        stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL,
    )
    try:
        check("cliente expone TCP local", await wait_tcp(LOCAL_PORT))
        await asyncio.sleep(1.0)  # dar tiempo al emparejamiento

        # 1. eco simple a través de toda la cadena
        out = await echo_once(b"PING-1")
        check("eco simple íntegro", out == b"PING-1")

        # 2. streams concurrentes
        async def convo(i):
            p = f"stream-{i}-".encode() * 200
            return await echo_once(p) == p
        check("3 streams concurrentes", all(await asyncio.gather(*[convo(i) for i in range(3)])))

        # 3. payload grande (chunking a 64KB por frame)
        big = bytes((i % 251 for i in range(300_000)))
        out = await echo_once(big)
        check("payload 300KB íntegro", out == big)

        # 4. cierre de un stream no rompe los demás
        r1, w1 = await asyncio.open_connection("127.0.0.1", LOCAL_PORT)
        r2, w2 = await asyncio.open_connection("127.0.0.1", LOCAL_PORT)
        w1.write(b"AAA"); await w1.drain()
        check("stream A eco", await asyncio.wait_for(r1.readexactly(3), 10) == b"AAA")
        w1.close()  # cierra A
        await asyncio.sleep(0.5)
        w2.write(b"BBBB"); await w2.drain()
        check("stream B sigue vivo tras cerrar A", await asyncio.wait_for(r2.readexactly(4), 10) == b"BBBB")
        w2.close()
    finally:
        proc.terminate()
        try:
            await asyncio.wait_for(proc.wait(), 5)
        except asyncio.TimeoutError:
            proc.kill()
        host_task.cancel()
        if relay_srv is not None:
            relay_srv.close()
        chrome_srv.close()

    fails = [n for n, ok in results if not ok]
    print(f"\n{len(results)-len(fails)}/{len(results)} tests pasan", flush=True)
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    asyncio.run(asyncio.wait_for(main(), 90))
