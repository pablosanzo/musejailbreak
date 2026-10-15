#!/usr/bin/env python3
"""
Muse Jailbreak — cliente guest (pieza 3).

Se conecta al relay Cloudflare como role=guest usando el código de
emparejamiento que muestra la app de macOS, y expone un puerto TCP local
(por defecto 127.0.0.1:9222). Cada conexión TCP entrante se convierte en
un "stream" multiplexado sobre el WebSocket; la app (role=host) lo puentea
al Chrome con CDP de su Mac.

Protocolo (idéntico en app / relay / cliente):
    frame = [stream_id: u32 big-endian][flags: u8][payload]
    flags: 0x01 = open, 0x02 = data, 0x04 = close
El relay reenvía los frames opacos sin interpretarlos.

CIFRADO E2E (ver E2E.md): todos los payloads WebSocket viajan cifrados
con AES-256-GCM usando la e2eKey (256 bits) que muestra la app.
El operador del túnel/relay solo ve bytes opacos: [nonce: 12][ciphertext+tag].

Uso:
    pip install --user websockets cryptography
    python3 bridge_client.py --tunnel wss://xxx.trycloudflare.com --token <authToken> --e2e-key <e2eKey> [--local-port 9222]
"""

import argparse
import asyncio
import logging
import os
import struct
import sys
from typing import Optional, Union

try:
    from websockets.asyncio.client import connect as ws_connect
    from websockets.exceptions import ConnectionClosed, WebSocketException
except ImportError:  # websockets < 13
    from websockets import connect as ws_connect
    from websockets.exceptions import ConnectionClosed, WebSocketException

try:
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    HAS_CRYPTO = True
except ImportError:
    HAS_CRYPTO = False

FLAG_OPEN = 0x01
FLAG_DATA = 0x02
FLAG_CLOSE = 0x04
CHUNK = 64 * 1024

log = logging.getLogger("musejailbreak")


def encode_frame(stream_id: int, flags: int, payload: bytes = b"") -> bytes:
    return struct.pack(">IB", stream_id, flags) + payload


def decode_frame(buf: bytes):
    if len(buf) < 5:
        raise ValueError(f"frame demasiado corto ({len(buf)} bytes)")
    stream_id, flags = struct.unpack(">IB", buf[:5])
    return stream_id, flags, buf[5:]


def b64url_decode(s: str) -> bytes:
    """Decodifica base64url sin padding."""
    s += "=" * (-len(s) % 4)
    import base64
    return base64.urlsafe_b64decode(s)


class E2E:
    """Cifrado extremo a extremo AES-256-GCM (ver E2E.md).

    Formato en el wire: [nonce: 12][ciphertext + tag: 16].
    Fail-closed: si el descifrado falla, se descarta el mensaje.
    """

    def __init__(self, key_b64url: str):
        if not HAS_CRYPTO:
            raise RuntimeError("Falta 'cryptography': pip install --user cryptography")
        key = b64url_decode(key_b64url)
        if len(key) != 32:
            raise ValueError(f"e2e-key debe ser de 256 bits, recibidos {len(key)*8}")
        self.aesgcm = AESGCM(key)

    def encrypt(self, plaintext: bytes) -> bytes:
        nonce = os.urandom(12)
        ct = self.aesgcm.encrypt(nonce, plaintext, None)
        return nonce + ct

    def decrypt(self, blob: bytes) -> Optional[bytes]:
        if len(blob) < 12 + 16:
            return None
        try:
            return self.aesgcm.decrypt(blob[:12], blob[12:], None)
        except Exception:
            return None


class GuestBridge:
    def __init__(self, code: str, relay: str, local_port: int):
        self.code = code
        self.relay = relay.rstrip("/")
        self.local_port = local_port
        self.ws = None
        self.streams = {}  # stream_id -> StreamWriter
        self.next_id = 1
        self.lock = asyncio.Lock()
        self.paired = asyncio.Event()
        self.osclick_pending = {}  # id -> asyncio.Future
        self.osclick_id = 0
        self.server_version = None
        self.server_logs = None

    async def send_osclick(self, x: float, y: float, vw: float = 0, vh: float = 0):
        """Envía {"type":"osClick",...} cifrado E2E y espera el resultado."""
        import json as _json, uuid
        if self.ws is None:
            return (False, "no_ws")
        cid = uuid.uuid4().hex[:8]
        fut = asyncio.get_running_loop().create_future()
        self.osclick_pending[cid] = fut
        try:
            await self.e2e_send(_json.dumps({"type": "osClick", "x": x, "y": y, "vw": vw, "vh": vh, "id": cid}))
            return await asyncio.wait_for(fut, timeout=15)
        except Exception as e:
            log.warning("osClick falló: %r", e)
            self.osclick_pending.pop(cid, None)
            return (False, f"exception: {e}")

    async def send_ostype(self, text: str):
        """Envía {"type":"osType","text":...} cifrado E2E y espera el resultado."""
        import json as _json, uuid
        if self.ws is None:
            return (False, "no_ws")
        cid = uuid.uuid4().hex[:8]
        fut = asyncio.get_running_loop().create_future()
        self.osclick_pending[cid] = fut
        try:
            await self.e2e_send(_json.dumps({"type": "osType", "text": text, "id": cid}))
            return await asyncio.wait_for(fut, timeout=15)
        except Exception as e:
            log.warning("osType falló: %r", e)
            self.osclick_pending.pop(cid, None)
            return (False, f"exception: {e}")

    async def send_oskey(self, key: str):
        """Envía {"type":"osKey","key":...} cifrado E2E y espera el resultado."""
        import json as _json, uuid
        if self.ws is None:
            return (False, "no_ws")
        cid = uuid.uuid4().hex[:8]
        fut = asyncio.get_running_loop().create_future()
        self.osclick_pending[cid] = fut
        try:
            await self.e2e_send(_json.dumps({"type": "osKey", "key": key, "id": cid}))
            return await asyncio.wait_for(fut, timeout=15)
        except Exception as e:
            log.warning("osKey falló: %r", e)
            self.osclick_pending.pop(cid, None)
            return (False, f"exception: {e}")

    async def on_local_cdp(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter, first_chunk: bytes):
        """Conexión CDP: puentea bytes al host, todo cifrado E2E."""
        async with self.lock:
            sid = self.next_id
            self.next_id += 1
        ws = self.ws
        if ws is None:
            log.warning("Sin conexión al túnel; rechazo stream %d", sid)
            writer.close()
            return
        self.streams[sid] = writer
        try:
            await self.e2e_send(encode_frame(sid, FLAG_OPEN))
            if first_chunk:
                await self.e2e_send(encode_frame(sid, FLAG_DATA, first_chunk))
            while True:
                chunk = await reader.read(CHUNK)
                if not chunk:
                    break
                await self.e2e_send(encode_frame(sid, FLAG_DATA, chunk))
        except (ConnectionError, WebSocketException, ConnectionClosed) as e:
            log.debug("Stream %d terminado: %r", sid, e)
        finally:
            self.streams.pop(sid, None)
            if self.ws is not None:
                try:
                    await self.e2e_send(encode_frame(sid, FLAG_CLOSE))
                except Exception:
                    pass
            try:
                writer.close()
            except Exception:
                pass
            log.debug("Stream %d cerrado", sid)

    async def run(self):
        url = f"{self.relay}/p/{self.code}?role=guest"
        tcp_server = await asyncio.start_server(self.on_local, "127.0.0.1", self.local_port)
        log.info("TCP local escuchando en 127.0.0.1:%d (CDP + control HTTP /osclick)", self.local_port)
        backoff = 2
        while True:
            try:
                log.info("Conectando al relay como guest (código %s)…", self.code)
                async with ws_connect(url, max_size=None, ping_interval=4) as ws:
                    self.ws = ws
                    self.paired.clear()
                    backoff = 2
                    await self.ws_loop()
            except (OSError, WebSocketException, ConnectionClosed) as e:
                log.warning("Relay caído (%r); reintento en %ss", e, backoff)
            except asyncio.CancelledError:
                raise
            except Exception as e:  # no morir nunca por un error inesperado
                log.exception("Error inesperado: %r; reintento en %ss", e, backoff)
            self.ws = None
            await self.drop_all_streams()
            await asyncio.sleep(backoff)
            backoff = min(backoff * 2, 30)

    async def ws_loop(self):
        """Lee frames del relay y los vuelca a su conexión TCP."""
        async for msg in self.ws:
            if isinstance(msg, str):
                # mensaje de control del relay, p. ej. {"type":"paired"}
                log.info("Control del relay: %s", msg[:200])
                if '"paired"' in msg:
                    self.paired.set()
                elif '"osClickResult"' in msg:
                    # Respuesta a un osClick pendiente
                    try:
                        import json as _json
                        d = _json.loads(msg)
                        fid = d.get("id")
                        fut = self.osclick_pending.pop(fid, None)
                        if fut and not fut.done():
                            # Devolver (ok, reason) como tupla
                            fut.set_result((d.get("ok", False), d.get("reason", "unknown")))
                    except Exception:
                        pass
                continue
            try:
                sid, flags, payload = decode_frame(msg)
            except ValueError as e:
                log.warning("Frame inválido: %s", e)
                continue
            writer = self.streams.get(sid)
            if flags & FLAG_DATA:
                if writer is not None and not writer.is_closing():
                    writer.write(payload)
                    try:
                        await writer.drain()
                    except ConnectionError:
                        pass
            elif flags & FLAG_CLOSE:
                if writer is not None:
                    self.streams.pop(sid, None)
                    try:
                        writer.close()
                    except Exception:
                        pass
            elif flags & FLAG_OPEN:
                log.warning("OPEN inesperado desde el host (stream %d)", sid)

    async def on_local(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
        """Nueva conexión TCP local -> nuevo stream hacia el host."""
        # Pero primero: ¿es una petición HTTP de control? (GET /osclick?x=..&y=..)
        # Leemos un poco para detectar "GET /" o "POST /".
        try:
            peek = await asyncio.wait_for(reader.read(4096), timeout=2.0)
        except asyncio.TimeoutError:
            writer.close()
            return
        head = peek.decode('utf-8', errors='ignore')
        if head.startswith('GET /osclick') or head.startswith('POST /osclick'):
            await self.handle_osclick_http(reader, writer, peek)
            return
        if head.startswith('POST /ostype'):
            await self.handle_ostype_http(reader, writer, peek)
            return
        if head.startswith('POST /oskey'):
            await self.handle_oskey_http(reader, writer, peek)
            return
        if head.startswith('GET /version'):
            await self.handle_version_http(reader, writer)
            return
        if head.startswith('GET /logs'):
            await self.handle_logs_http(reader, writer)
            return
        # Si no es HTTP de control, es una conexión CDP normal: necesitamos
        # reinyectar los bytes leídos. Como ya los consumimos, los procesamos
        # aquí directamente en vez de delegar.
        await self.on_local_cdp(reader, writer, peek)

    async def handle_osclick_http(self, reader, writer, first_chunk):
        """POST /osclick {"x":400,"y":300,"vw":1280,"vh":688} -> clic de sistema en el Mac."""
        import json as _json
        # Leer el resto de la petición (headers + body)
        data = first_chunk
        # Buscar Content-Length
        try:
            header_end = data.index(b'\r\n\r\n')
        except ValueError:
            try:
                more = await asyncio.wait_for(reader.read(4096), timeout=2.0)
                data += more
                header_end = data.index(b'\r\n\r\n')
            except Exception:
                header_end = -1
        body = b''
        if header_end >= 0:
            body = data[header_end+4:]
        try:
            params = _json.loads(body.decode('utf-8') or '{}')
            x = float(params.get('x', 0)); y = float(params.get('y', 0))
            vw = float(params.get('vw', 0)); vh = float(params.get('vh', 0))
        except Exception:
            x, y, vw, vh = 0, 0, 0, 0
        ok, reason = await self.send_osclick(x, y, vw, vh)
        resp_body = _json.dumps({"ok": ok, "reason": reason}).encode()
        resp = (b'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n'
                b'Content-Length: ' + str(len(resp_body)).encode() + b'\r\n'
                b'Connection: close\r\n\r\n' + resp_body)
        writer.write(resp)
        await writer.drain()
        writer.close()

    async def handle_ostype_http(self, reader, writer, first_chunk):
        """POST /ostype {"text":"hola"} -> escribe texto real en el Mac."""
        import json as _json
        data = first_chunk
        try:
            header_end = data.index(b'\r\n\r\n')
        except ValueError:
            try:
                more = await asyncio.wait_for(reader.read(4096), timeout=2.0)
                data += more
                header_end = data.index(b'\r\n\r\n')
            except Exception:
                header_end = -1
        body = b''
        if header_end >= 0:
            body = data[header_end+4:]
        try:
            params = _json.loads(body.decode('utf-8') or '{}')
            txt = str(params.get('text', ''))
        except Exception:
            txt = ''
        ok, reason = await self.send_ostype(txt)
        resp_body = _json.dumps({"ok": ok, "reason": reason}).encode()
        resp = (b'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n'
                b'Content-Length: ' + str(len(resp_body)).encode() + b'\r\n'
                b'Connection: close\r\n\r\n' + resp_body)
        writer.write(resp)
        await writer.drain()
        writer.close()

    async def handle_oskey_http(self, reader, writer, first_chunk):
        """POST /oskey {"key":"enter"} -> pulsa tecla real en el Mac."""
        import json as _json
        data = first_chunk
        try:
            header_end = data.index(b'\r\n\r\n')
        except ValueError:
            try:
                more = await asyncio.wait_for(reader.read(4096), timeout=2.0)
                data += more
                header_end = data.index(b'\r\n\r\n')
            except Exception:
                header_end = -1
        body = b''
        if header_end >= 0:
            body = data[header_end+4:]
        try:
            params = _json.loads(body.decode('utf-8') or '{}')
            key = str(params.get('key', ''))
        except Exception:
            key = ''
        ok, reason = await self.send_oskey(key)
        resp_body = _json.dumps({"ok": ok, "reason": reason}).encode()
        resp = (b'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n'
                b'Content-Length: ' + str(len(resp_body)).encode() + b'\r\n'
                b'Connection: close\r\n\r\n' + resp_body)
        writer.write(resp)
        await writer.drain()
        writer.close()

    async def handle_version_http(self, reader, writer):
        """GET /version -> pide la versión al servidor."""
        import json as _json
        self.server_version = None
        if self.ws is not None:
            await self.e2e_send(_json.dumps({"type": "getVersion"}))
            # Esperar hasta 5s
            for _ in range(50):
                if self.server_version is not None:
                    break
                await asyncio.sleep(0.1)
        resp_body = _json.dumps({"version": self.server_version or "unknown"}).encode()
        resp = (b'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n'
                b'Content-Length: ' + str(len(resp_body)).encode() + b'\r\n'
                b'Connection: close\r\n\r\n' + resp_body)
        writer.write(resp)
        await writer.drain()
        writer.close()

    async def handle_logs_http(self, reader, writer):
        """GET /logs -> pide los logs al servidor."""
        import json as _json
        self.server_logs = None
        if self.ws is not None:
            await self.e2e_send(_json.dumps({"type": "getLogs"}))
            for _ in range(50):
                if self.server_logs is not None:
                    break
                await asyncio.sleep(0.1)
        resp_body = _json.dumps({"logs": self.server_logs or ""}).encode()
        resp = (b'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n'
                b'Content-Length: ' + str(len(resp_body)).encode() + b'\r\n'
                b'Connection: close\r\n\r\n' + resp_body)
        writer.write(resp)
        await writer.drain()
        writer.close()
        await writer.drain()
        writer.close()

    async def drop_all_streams(self):
        for sid, writer in list(self.streams.items()):
            try:
                writer.close()
            except Exception:
                pass
        self.streams.clear()


class GuestBridgeTunnel(GuestBridge):
    """Modo Quick Tunnel: conecta directo al túnel del Mac, sin relay.

    La app expone su TunnelServer vía `wss://xxx.trycloudflare.com/?token=yyy`.
    El protocolo (frames CDP + mensajes de control) es idéntico al del relay.
    Todo payload WS viaja cifrado E2E (ver E2E.md).
    """

    def __init__(self, tunnel: str, token: str, e2e_key: str, local_port: int):
        # Reutiliza todo GuestBridge; solo cambia la URL y el auth.
        super().__init__(code=token, relay=tunnel, local_port=local_port)
        self.tunnel = tunnel.rstrip("/")
        self.token = token
        self.e2e = E2E(e2e_key)

    async def e2e_send(self, data: Union[bytes, str]):
        """Envía un mensaje cifrado E2E por el WebSocket."""
        if isinstance(data, str):
            data = data.encode("utf-8")
        if self.ws is None:
            return
        await self.ws.send(self.e2e.encrypt(data))

    async def send_osclick(self, x: float, y: float, vw: float = 0, vh: float = 0):
        """Envía {"type":"osClick",...} cifrado E2E y espera el resultado."""
        import json as _json, uuid
        if self.ws is None:
            return (False, "no_ws")
        cid = uuid.uuid4().hex[:8]
        fut = asyncio.get_running_loop().create_future()
        self.osclick_pending[cid] = fut
        try:
            await self.e2e_send(_json.dumps({"type": "osClick", "x": x, "y": y, "vw": vw, "vh": vh, "id": cid}))
            return await asyncio.wait_for(fut, timeout=15)
        except Exception as e:
            log.warning("osClick falló: %r", e)
            self.osclick_pending.pop(cid, None)
            return (False, f"exception: {e}")

    async def on_local_cdp(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter, first_chunk: bytes):
        """Conexión CDP: puentea bytes al host, todo cifrado E2E."""
        async with self.lock:
            sid = self.next_id
            self.next_id += 1
        if self.ws is None:
            log.warning("Sin conexión al túnel; rechazo stream %d", sid)
            writer.close()
            return
        self.streams[sid] = writer
        try:
            await self.e2e_send(encode_frame(sid, FLAG_OPEN))
            if first_chunk:
                await self.e2e_send(encode_frame(sid, FLAG_DATA, first_chunk))
            while True:
                chunk = await reader.read(CHUNK)
                if not chunk:
                    break
                await self.e2e_send(encode_frame(sid, FLAG_DATA, chunk))
        except (ConnectionError, WebSocketException, ConnectionClosed) as e:
            log.debug("Stream %d terminado: %r", sid, e)
        finally:
            self.streams.pop(sid, None)
            if self.ws is not None:
                try:
                    await self.e2e_send(encode_frame(sid, FLAG_CLOSE))
                except Exception:
                    pass
            try:
                writer.close()
            except Exception:
                pass
            log.debug("Stream %d cerrado", sid)

    async def ws_loop(self):
        """Lee frames cifrados del túnel, descifra y vuelca a TCP local."""
        import json as _json
        async for msg in self.ws:
            # Todo llega como binario cifrado (el servidor cifra todo tras el handshake)
            if isinstance(msg, str):
                log.warning("Mensaje de texto sin cifrar inesperado, ignorado")
                continue
            plain = self.e2e.decrypt(msg)
            if plain is None:
                log.warning("Frame E2E inválido (descifrado falló), descartado")
                continue
            # ¿Control (JSON) o frame CDP?
            try:
                text = plain.decode("utf-8")
                d = _json.loads(text)
                if isinstance(d, dict) and "type" in d:
                    # Mensaje de control
                    log.info("Control del túnel: %s", text[:200])
                    if d.get("type") == "paired":
                        self.paired.set()
                    elif d.get("type") == "osClickResult":
                        fid = d.get("id")
                        fut = self.osclick_pending.pop(fid, None)
                        if fut and not fut.done():
                            fut.set_result((d.get("ok", False), d.get("reason", "unknown")))
                    elif d.get("type") in ("osTypeResult", "osKeyResult"):
                        fid = d.get("id")
                        fut = self.osclick_pending.pop(fid, None)
                        if fut and not fut.done():
                            fut.set_result((d.get("ok", False), d.get("reason", "unknown")))
                    elif d.get("type") == "version":
                        # Respuesta a getVersion: guardar para consulta
                        self.server_version = d.get("version", "unknown")
                        log.info("Server version: %s", self.server_version)
                    elif d.get("type") == "logs":
                        # Respuesta a getLogs
                        self.server_logs = d.get("logs", "")
                        log.info("Server logs received (%d chars)", len(self.server_logs))
                    continue
            except (UnicodeDecodeError, ValueError):
                pass
            # Frame CDP
            try:
                sid, flags, payload = decode_frame(plain)
            except ValueError as e:
                log.warning("Frame inválido: %s", e)
                continue
            writer = self.streams.get(sid)
            if flags & FLAG_DATA:
                if writer is not None and not writer.is_closing():
                    writer.write(payload)
                    try:
                        await writer.drain()
                    except ConnectionError:
                        pass
            elif flags & FLAG_CLOSE:
                if writer is not None:
                    self.streams.pop(sid, None)
                    try:
                        writer.close()
                    except Exception:
                        pass
            elif flags & FLAG_OPEN:
                log.warning("OPEN inesperado desde el host (stream %d)", sid)

    async def run(self):
        import urllib.parse
        # El token va como query param (el TunnelServer lo exige en el handshake).
        url = f"{self.tunnel}/?token={urllib.parse.quote(self.token)}"
        tcp_server = await asyncio.start_server(self.on_local, "127.0.0.1", self.local_port)
        log.info("TCP local escuchando en 127.0.0.1:%d (CDP + control HTTP /osclick)", self.local_port)
        # Reconexión rápida: primer reintento inmediato, luego backoff.
        # El UI de la app aguanta 15s en verde durante reconexiones breves.
        backoff = 0.5
        while True:
            try:
                log.info("Conectando al túnel…")
                async with ws_connect(url, max_size=None, ping_interval=4) as ws:
                    self.ws = ws
                    self.paired.clear()
                    backoff = 0.5
                    # En modo túnel no hay mensaje "paired" del relay;
                    # el handshake WS con token válido ya es la autenticación.
                    self.paired.set()
                    log.info("Conectado al túnel ✓")
                    await self.ws_loop()
            except (OSError, WebSocketException, ConnectionClosed) as e:
                log.warning("Túnel caído (%r); reintento en %ss", e, backoff)
            except asyncio.CancelledError:
                raise
            except Exception as e:
                log.exception("Error inesperado: %r; reintento en %ss", e, backoff)
            self.ws = None
            await self.drop_all_streams()
            await asyncio.sleep(backoff)
            backoff = min(backoff * 2, 30)


def main():
    ap = argparse.ArgumentParser(description="Muse Jailbreak guest client")
    ap.add_argument("--code", help="Código de emparejamiento de la app (modo relay)")
    ap.add_argument("--relay", help="URL base del relay, p. ej. wss://relay.example.com (modo relay)")
    ap.add_argument("--tunnel", help="URL del túnel, p. ej. wss://xxx.trycloudflare.com")
    ap.add_argument("--token", help="Token de autenticación (modo túnel)")
    ap.add_argument("--e2e-key", help="Clave E2E de 256 bits en base64url (modo túnel, ver E2E.md)")
    ap.add_argument("--local-port", type=int, default=9222, help="Puerto TCP local (defecto 9222)")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args()

    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s %(levelname)s %(message)s",
        stream=sys.stderr,
    )
    if args.tunnel and args.token and args.e2e_key:
        log.info("Modo túnel E2E: %s", args.tunnel)
        bridge = GuestBridgeTunnel(args.tunnel, args.token, args.e2e_key, args.local_port)
    elif args.tunnel and args.token:
        ap.error("Modo túnel requiere --e2e-key (ver E2E.md)")
    elif args.code and args.relay:
        bridge = GuestBridge(args.code, args.relay, args.local_port)
    else:
        ap.error("Usa --tunnel + --token (modo túnel) o --code + --relay (modo relay)")
    try:
        asyncio.run(bridge.run())
    except KeyboardInterrupt:
        log.info("Interrumpido, cerrando")


if __name__ == "__main__":
    main()
