# Muse Jailbreak — app macOS

App nativa de menu bar (Swift, SwiftPM, **cero dependencias externas**; solo
frameworks de Apple: AppKit, SwiftUI, Network, Foundation). macOS 13+.

Al encenderla muestra un código de emparejamiento estilo wormhole; con ese
código, el agente pilota un Chrome con perfil dedicado en este Mac vía CDP.
Es una herramienta general ("deja tu navegador a tu agente"), no atada a
ningún sitio.

## Compilar (en el Mac)

```bash
./build.sh
```

Solo necesita las Xcode Command Line Tools (`xcode-select --install` si no
están). Genera `.build-dist/Muse_Jailbreak.dmg` con la app y un symlink a
/Applications. Primer arranque: clic derecho → Abrir (app sin firma de
desarrollador).

## Uso

1. Abre la app (vive en la menu bar, sin icono en el Dock).
2. Pulsa **ENCENDER**: arranca un Chrome invisible con perfil dedicado y
   muestra el código (p. ej. `4-lumen-velero`).
3. Pásale el código al agente. Cuando se conecta, el punto se vuelve verde.
4. **Modo login**: abre el mismo perfil en ventana visible para iniciar
   sesión a mano una vez (webs con login, etc.). Ciérrala al terminar.
5. **APAGAR** mata el Chrome y corta el puente (el código muere).

Clic derecho en el icono: menú con Encender/Apagar, Modo login y Salir.

## Relays (federación)

La app lleva una **lista** de relays (`Config.swift` → `relayURLs`) y los
prueba en orden; si uno cae, el siguiente intento usa el siguiente. Un
usuario avanzado puede usar su propio relay sin recompilar:

- variable de entorno `MUSEJAILBREAK_RELAY`, o
- fichero `~/Library/Application Support/Muse Jailbreak/relay.txt` con la URL
  (una línea, `wss://…`).

Tiene prioridad sobre la lista integrada. Ver [../PROTOCOL.md](../PROTOCOL.md).

## Estructura

```
Sources/MuseJailbreak/
  AppDelegate.swift   NSApplication sin Dock, NSStatusItem, NSPopover, menú
  MenuBarView.swift   UI SwiftUI del popover (toggle, código, estado, log)
  BridgeEngine.swift  máquina de estados: Chrome, WebSocket, puente TCP
  Frames.swift        codec del protocolo (frame = u32 BE + u8 flags + payload)
  Config.swift        relays, Chrome, puertos, constantes
  Wordlist.swift      palabras para los códigos
  CodeGenerator.swift <dígito>-<palabra>-<palabra> con SystemRandomNumberGenerator
```

## Notas

- El perfil de Chrome vive en `~/Library/Application Support/Muse Jailbreak/ChromeProfile`.
- Sin bloqueos de uso en la app (decisión explícita para uso personal).
- Sin E2E en el MVP (solo WSS + código); endurecimiento previsto: PAKE.
