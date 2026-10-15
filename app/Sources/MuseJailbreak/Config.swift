import Foundation

/// Constantes de configuración.
enum Config {
    /// Versión del build (visible en logs, no en UI).
    static let version = "v28-launch"

    /// Web del producto. El botón de descarga de la web siempre sirve la
    /// última versión publicada (releases/latest de GitHub).
    static let websiteURL = "https://musejailbreak.com"

    /// Manifiesto del gate de versión mínima: version.json en la raíz del
    /// repo público. Subir `minimumVersion` ahí fuerza a las builds
    /// antiguas a actualizarse (ver VersionGate.swift). raw.githubusercontent
    /// propaga en ~5 minutos y no depende de infraestructura propia.
    static let versionManifestURL =
        "https://raw.githubusercontent.com/pablosanzo/musejailbreak/main/version.json"
    /// Lista de relays (federación anti-punto-único-de-fallo).
    /// La app los prueba en orden hasta conectar; si uno cae, el siguiente
    /// intento usa el siguiente de la lista. La URL es pública por diseño
    /// (como la de Magic Wormhole): va aquí y en ningún otro sitio.
    static let relayURLs: [String] = [
        "wss://musejailbreak.com",
    ]

    /// Override para usuarios avanzados, sin recompilar. Prioridad sobre la
    /// lista integrada:
    ///   1. variable de entorno MUSEJAILBREAK_RELAY
    ///   2. fichero ~/Library/Application Support/MuseJailbreak/relay.txt
    ///      (una sola línea con la URL, p. ej. wss://mi-relay.example.com)
    /// Así cualquiera puede usar su propio tier gratuito (Workers o VPS).
    static func customRelayURL() -> String? {
        if let env = ProcessInfo.processInfo.environment["MUSEJAILBREAK_RELAY"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            isValidRelayURL(env)
        {
            return env
        }
        let path = FileManager.default.homeDirectoryForCurrentUser.path
            + "/Library/Application Support/MuseJailbreak/relay.txt"
        if let raw = try? String(contentsOfFile: path, encoding: .utf8) {
            let u = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if isValidRelayURL(u) { return u }
        }
        return nil
    }

    private static func isValidRelayURL(_ s: String) -> Bool {
        s.hasPrefix("wss://") || s.hasPrefix("ws://")
    }

    /// Candidatos en orden de prioridad, sin duplicados: primero el override
    /// del usuario (si existe), luego la lista integrada en orden.
    static func relayCandidates() -> [String] {
        var out: [String] = []
        if let custom = customRelayURL(), !out.contains(custom) {
            out.append(custom)
        }
        for u in relayURLs where !out.contains(u) {
            out.append(u)
        }
        return out
    }

    static var cdpHost = "127.0.0.1" // se ajusta a "::1" si Chrome ata a IPv6
    static let cdpPort: UInt16 = 9222

    static let chromeExecutablePath =
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

    /// Perfil dedicado persistente para el Chrome del puente.
    /// Chrome 136+ ignora --remote-debugging-port en el perfil por defecto,
    /// así que usamos un perfil propio (no el del usuario). Las sesiones
    /// (logins) persisten entre reinicios: el usuario inicia sesión una vez.
    static var chromeProfileDir: String {
        FileManager.default.homeDirectoryForCurrentUser.path
            + "/Library/Application Support/MuseJailbreak/ChromeProfile"
    }

    /// Tiempo máximo esperando al guest antes de que el relay cierre (lo
    /// aplica el relay; aquí solo se usa para mensajes de estado).
    static let pairTimeoutSeconds = 60.0

    static let wsPingInterval: TimeInterval = 25
    static let maxReconnectAttempts = 5
}
