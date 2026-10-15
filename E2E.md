# E2E Encryption Spec — Muse Jailbreak v0.5

## Principio

El servidor del túnel (Cloudflare Quick Tunnel, sish, o cualquier relay)
**solo ve bytes opacos**. No puede leer el tráfico aunque quiera.

## Secretos

La app genera DOS secretos independientes en cada activación:

| Secreto | Tamaño | Uso | ¿Viaja por la red? |
|---------|--------|-----|-------------------|
| `authToken` | 128 bits | Auth HTTP (`?token=` en el handshake WS) | **Sí** (el operador lo ve, solo sirve para auth) |
| `e2eKey` | 256 bits | Cifrado AES-GCM de todos los payloads WS | **No** (solo en el UI de la app y en el "Copy details") |

El usuario copia ambos y se los pasa al agente. El agente usa:
```
--tunnel <url> --token <authToken> --e2e-key <e2eKey>
```

## Cifrado

- Algoritmo: **AES-256-GCM** (CryptoKit en Swift, `cryptography` en Python)
- Por mensaje: nonce aleatorio de 12 bytes + ciphertext + tag de 16 bytes
- Formato en el wire: `[nonce: 12][ciphertext+tag]`
- Se aplica a TODOS los frames WebSocket (texto y binario) después del handshake

## Lo que ve el operador

```
HTTP GET /?token=abc123...     <- ve el authToken (solo auth, no descifra)
WS frames: [nonce][blob]       <- bytes opacos, sin la e2eKey no se pueden leer
```

## Verificabilidad

El código es open source. Cualquiera puede verificar:
1. La `e2eKey` se genera con `SecRandomCopyBytes` (nunca sale de la app excepto vía UI)
2. Todo `send()` / `sendBinary()` cifra antes de escribir al socket
3. Todo `onMessage` / `onBinary` descifra después de leer del socket
4. El servidor del túnel no recibe la `e2eKey` por ningún canal
