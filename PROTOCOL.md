# Muse Jailbreak — Protocolo del relay (v1, MVP)

Especificación para que cualquiera pueda implementar un relay, un host o un
guest compatibles. Lo implementan `relay/worker.js` (Cloudflare Workers),
`relay/node-server.mjs` (Node.js), `app/` (host, Swift) y `client/` (guest,
Python).

Muse Jailbreak es una herramienta general ("deja tu navegador a tu agente"):
el protocolo es agnóstico al sitio que se visite.

## 1. Roles y transporte

- Dos roles: **host** (la app, lado del navegador) y **guest** (el cliente
  del agente). El relay nunca inicia streams: solo empareja y reenvía.
- Transporte: WebSocket. En producción siempre `wss://`.
- Endpoint:

  ```
  wss://<relay>/p/<codigo>?role=host|guest
  ```

- `<codigo>`: código de emparejamiento generado por el host, formato
  `<dígito>-<palabra>-<palabra>` (p. ej. `4-lumen-velero`). Espacio ≈
  101.000 combinaciones; el relay limita intentos por IP (§6).
- Un código solo es válido mientras el host está conectado; cada sesión ON
  genera un código nuevo. No hay caducidad persistente: la "caducidad" es
  que el host cuelga o que dispara el timeout de emparejamiento (§4).

## 2. Handshake de emparejamiento

1. El host abre el WS con `?role=host`. El relay reserva el slot.
2. El guest abre el WS con el mismo código y `?role=guest`.
3. Cuando ambos están conectados, el relay envía a los dos un mensaje de
   **texto** (no binario):

   ```json
   {"type":"paired"}
   ```

   Los clientes deben tolerar e ignorar mensajes de texto desconocidos.
4. A partir de ahí, los mensajes binarios se reenvían opacos al otro peer.

Errores HTTP (antes del upgrade a WebSocket):

| Código | Significado |
|---|---|
| 400 | falta `?role=host\|guest`, código inválido o ruta inválida |
| 409 | ya hay un host (o guest) conectado con ese código |
| 426 | la petición no es un upgrade a WebSocket |
| 429 | rate limit por IP (demasiados intentos) |

## 3. Formato de frame

Cada mensaje **binario** del WebSocket contiene exactamente **un** frame:

```
 0                   1                   2                   3
 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                      stream_id (u32, big-endian)                |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|     flags     |                                                 .
+-+-+-+-+-+-+-+-+                payload (bytes)                  .
```

- `stream_id`: entero sin signo de 32 bits, big-endian. Los asigna el
  **guest** (el host nunca inicia streams), incrementales desde 1.
- `flags` (u8, máscara de bits):
  - `0x01` = OPEN
  - `0x02` = DATA
  - `0x04` = CLOSE
- `payload`: bytes arbitrarios. Se recomienda trocear DATA en ≤ 64 KiB por
  frame (los mensajes CDP con screenshots son grandes).

## 4. Ciclo de vida de un stream

```
guest                          relay                          host
  |--- OPEN(id) ------------------>|--- OPEN(id) ---------------->|
  |                                |                    (TCP a 127.0.0.1:9222)
  |<-- DATA(id) -------------------|<-- DATA(id) -----------------|
  |--- DATA(id) ------------------>|--- DATA(id) ---------------->|
  |--- CLOSE(id) ----------------->|--- CLOSE(id) ---------------->|
```

- **OPEN**: el guest anuncia un stream nuevo; el host abre la conexión TCP
  correspondiente.
- **DATA**: bytes en cualquier dirección, tantas veces como sea necesario.
- **CLOSE**: cualquiera de los dos extremos puede cerrar; al recibir CLOSE
  se cierra el lado local y **no** se reenvía de vuelta.
- Si un extremo desaparece sin CLOSE, el relay cierra el WebSocket del otro
  peer (código 4000) y ambos lados deben liberar sus streams.

## 5. Cierres y timeouts

| Código | Origen | Significado |
|---|---|---|
| 4000 | relay | "peer desconectado": el otro extremo cerró o colgó |
| 4001 | relay | "pair timeout": el peer no apareció en 60 s |
| 1000–1015 | — | cierres estándar de WebSocket |

- **Timeout de emparejamiento**: 60 s desde que conecta el primer peer.
- El guest SHOULD reintentar con backoff si recibe 4001 (el host puede
  estar a punto de reconectar con el mismo código).
- El host SHOULD reintentar con el **mismo** código tras un 4001 (el relay
  lo vuelve a emparejar cuando el guest llegue).
- Se recomienda ping/pong cada ~25 s para mantener viva la conexión.

## 6. Rate limiting

- 30 intentos de emparejamiento por IP y minuto → HTTP 429.
- En el Worker de Cloudflare el conteo es best-effort por isolate (los
  isolates no comparten memoria); en el servidor Node es por proceso.
  Suficiente para uso personal; un despliegue multi-instancia debería
  mover el conteo al Durable Object / a un almacén compartido.

## 7. Notas de seguridad (MVP)

- **Sin cifrado extremo a extremo**: solo WSS + autenticación por código.
  Endurecimiento previsto: PAKE (SPAKE2) derivado del código, como hace
  Magic Wormhole, de modo que ni el operador del relay pueda leer el tráfico.
- El relay ve metadatos (tamaños de frame, tiempos) aunque no interprete
  el contenido.
- El stream transporta TCP crudo: el guest ve todo el tráfico del
  navegador del host. Úsese solo entre partes que confían entre sí.

## 8. Nota sobre CDP

El contenido del stream es TCP crudo hacia `127.0.0.1:9222` del host
(Chrome arrancado con `--remote-debugging-port`). El handshake HTTP +
upgrade de CDP viaja dentro del stream, así que el guest puede exponer un
puerto TCP local y usar Playwright sin cambios:

```python
p.chromium.connect_over_cdp("http://127.0.0.1:9222")
```

La `webSocketDebuggerUrl` que devuelve Chrome apunta a `127.0.0.1`, que es
donde el cliente guest escucha: todo cuadra sin reescrituras.
