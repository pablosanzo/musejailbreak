import Foundation

/// Manifiesto remoto de versión (version.json en la raíz del repo público).
/// El desarrollador lo edita para subir la versión mínima exigida; las apps
/// lo consultan y se bloquean si su build queda por debajo.
struct VersionManifest: Decodable {
    let minimumVersion: Int
    let downloadURL: String?
    let message: String?

    enum CodingKeys: String, CodingKey { case minimumVersion, downloadURL, message }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Acepta 27 o "27" (por si se edita a mano en la web de GitHub).
        if let n = try? c.decode(Int.self, forKey: .minimumVersion) {
            minimumVersion = n
        } else {
            let s = try c.decode(String.self, forKey: .minimumVersion)
            guard let n = Int(s) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .minimumVersion, in: c,
                    debugDescription: "minimumVersion is not a number")
            }
            minimumVersion = n
        }
        downloadURL = try c.decodeIfPresent(String.self, forKey: .downloadURL)
        message = try c.decodeIfPresent(String.self, forKey: .message)
    }
}

/// Gate de versión mínima (diseño deliberadamente simple, 2026-10-12).
///
/// Si la build instalada está por debajo de la mínima que define el
/// manifiesto remoto, el puente no arranca y el menú bar muestra un aviso
/// con un botón a la web (donde la descarga siempre es la última versión).
///
/// Reglas:
/// - Fail-open: si la comprobación no puede hacerse (sin red, error HTTP,
///   manifiesto ilegible), la app sigue funcionando con normalidad.
/// - Un veredicto "desactualizado" ya confirmado se persiste en local y
///   sigue bloqueando sin red, hasta que una comprobación con éxito lo
///   levante (apagar el Wi-Fi no basta para saltarse el gate).
/// - Comparación por número de build entero (v27, v28…): el esquema del
///   proyecto. Sin dependencias: solo Foundation.
final class VersionGate {

    enum Result {
        case blocked(minimum: Int, downloadURL: String)
        case ok
        case unknown
    }

    private let defaults = UserDefaults.standard
    private let blockedKey = "VersionGate.blocked"
    private let downloadURLKey = "VersionGate.downloadURL"
    private let minimumKey = "VersionGate.minimumVersion"

    private(set) var lastCheckAt: Date?

    /// Número de build de esta app, parseado de Config.version
    /// ("v27-update-gate" → 27). Nil si el formato no lo permite.
    static var currentBuildNumber: Int? {
        let v = Config.version
        guard v.hasPrefix("v") else { return nil }
        let digits = v.dropFirst().prefix(while: { $0.isNumber })
        return Int(digits)
    }

    /// Bloqueo persistido por una comprobación anterior con éxito.
    var persistedBlock: (minimum: Int, downloadURL: String)? {
        guard defaults.bool(forKey: blockedKey) else { return nil }
        return (defaults.integer(forKey: minimumKey),
                defaults.string(forKey: downloadURLKey) ?? Config.websiteURL)
    }

    private func persistBlock(minimum: Int, downloadURL: String) {
        defaults.set(true, forKey: blockedKey)
        defaults.set(minimum, forKey: minimumKey)
        defaults.set(downloadURL, forKey: downloadURLKey)
    }

    private func clearBlock() {
        defaults.removeObject(forKey: blockedKey)
        defaults.removeObject(forKey: minimumKey)
        defaults.removeObject(forKey: downloadURLKey)
    }

    /// Acepta la URL del manifiesto solo si es https y su host es la web
    /// del producto o GitHub; en cualquier otro caso, la web oficial.
    private static func sanitizedDownloadURL(_ raw: String?) -> String {
        guard let raw,
              let url = URL(string: raw),
              url.scheme == "https",
              let host = url.host,
              host == "musejailbreak.com" || host.hasSuffix(".musejailbreak.com")
                || host == "github.com" || host.hasSuffix(".github.com")
        else { return Config.websiteURL }
        return raw
    }

    /// ¿Toca volver a comprobar? (para no machacar la red en cada apertura
    /// del popover: como mucho una vez por hora; el timer de 12 h y el
    /// arranque cubren el resto).
    func isStale(threshold: TimeInterval = 3600) -> Bool {
        guard let last = lastCheckAt else { return true }
        return Date().timeIntervalSince(last) > threshold
    }

    /// Comprobación remota del manifiesto. Nunca bloquea el hilo llamante.
    func check(completion: @escaping (Result) -> Void) {
        guard let url = URL(string: Config.versionManifestURL) else {
            completion(.unknown)
            return
        }
        // Sin caché local: el manifiesto debe leerse fresco (el CDN de
        // raw.githubusercontent puede tardar unos minutos en propagar).
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: cfg)
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        session.dataTask(with: req) { [weak self] data, response, _ in
            session.finishTasksAndInvalidate()
            guard let self else { completion(.unknown); return }
            self.lastCheckAt = Date()
            guard let data,
                  let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let manifest = try? JSONDecoder().decode(VersionManifest.self, from: data),
                  let build = Self.currentBuildNumber
            else {
                completion(.unknown) // fail-open
                return
            }
            if build < manifest.minimumVersion {
                // Saneado del destino: solo se aceptan URLs de la web del
                // producto o de GitHub; cualquier otra cosa cae a la web
                // oficial hardcodeada (un manifiesto manipulado no debe
                // poder redirigir la descarga a un sitio arbitrario).
                let dl = Self.sanitizedDownloadURL(manifest.downloadURL)
                self.persistBlock(minimum: manifest.minimumVersion, downloadURL: dl)
                completion(.blocked(minimum: manifest.minimumVersion, downloadURL: dl))
            } else {
                self.clearBlock()
                completion(.ok)
            }
        }.resume()
    }
}
