# DESIGN.md — Muse Jailbreak

## Principios (2026-10-12)

**Construirlo como lo querríamos para nosotros mismos.** Tranquilidad 100% de que nadie puede ver los datos. Esto significa:

1. **Cifrado extremo a extremo demostrable en el código.** El servidor (sea Cloudflare, sish propio, o cualquier relay) solo ve bytes opacos. La clave se deriva del token de 128 bits que genera la app en cada activación (HKDF). Ni el operador del túnel ni el operador del relay pueden leer el tráfico. El código es open source y la no-visibilidad debe ser verificable leyéndolo.

2. **Failover transparente.** La app intenta proveedores en orden, opaco para el usuario:
   - 1º: Cloudflare Quick Tunnel (cero config, gratis)
   - 2º: SISH en VPS propio (si Quick Tunnel falla)
   - Si todo falla: "No disponible en este momento. Vuelve más tarde."

3. **Sin centro de coste obligatorio.** Las opciones gratuitas van primero. El VPS solo existe como fallback y cuesta ~5€/mes total (no por usuario).

## Arquitectura de túnel

```
[Mac app] --E2E cifrado--> [Proveedor túnel] --E2E cifrado--> [Agente]
                              (solo ve bytes opacos)
```

El proveedor (Quick Tunnel, sish, etc.) es un mero transportista de blobs cifrados.
