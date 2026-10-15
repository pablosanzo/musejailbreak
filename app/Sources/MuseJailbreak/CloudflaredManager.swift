import Foundation

/// Gestiona el binario `cloudflared` y el Quick Tunnel.
///
/// - Descarga `cloudflared` (darwin-arm64) de los releases de GitHub en el
///   primer uso (~/Library/Application Support/MuseJailbreak/bin/).
/// - Al encender: `cloudflared tunnel --no-autoupdate --url http://127.0.0.1:PORT`
/// - Parsea la URL `https://xxx.trycloudflare.com` del stderr.
/// - Al apagar: mata el proceso.
final class CloudflaredManager {
    private var process: Process?
    private let log: (String) -> Void

    private(set) var publicURL: String?

    init(log: @escaping (String) -> Void) {
        self.log = log
    }

    var binPath: String {
        let dir = (Config.chromeProfileDir as NSString).deletingLastPathComponent
        return (dir as NSString).appendingPathComponent("bin/cloudflared")
    }

    /// Asegura que el binario existe (lo descarga si hace falta).
    func ensureBinary() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: binPath) { return }
        log("Downloading cloudflared…")
        let binDir = (binPath as NSString).deletingLastPathComponent
        try fm.createDirectory(atPath: binDir, withIntermediateDirectories: true)
        // URL del release de cloudflared para darwin-arm64
        let url = URL(string: "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-darwin-amd64.tgz")!
        // Nota: amd64 funciona vía Rosetta; arm64 nativo si está disponible
        let armURL = URL(string: "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-darwin-arm64.tgz")!
        let data: Data
        do {
            data = try Data(contentsOf: armURL)
        } catch {
            log("arm64 not available, trying amd64…")
            data = try Data(contentsOf: url)
        }
        let tmpTgz = (binDir as NSString).appendingPathComponent("cf.tgz")
        try data.write(to: URL(fileURLWithPath: tmpTgz))
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xzf", tmpTgz, "-C", binDir]
        try tar.run()
        tar.waitUntilExit()
        try? fm.removeItem(atPath: tmpTgz)
        // El tgz contiene el binario "cloudflared"
        let extracted = (binDir as NSString).appendingPathComponent("cloudflared")
        if fm.fileExists(atPath: extracted) {
            try fm.moveItem(atPath: extracted, toPath: binPath)
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binPath)
        log("cloudflared ready")
    }

    /// Arranca el túnel. Llama a `onURL` cuando la URL pública está lista.
    func start(localPort: UInt16, onURL: @escaping (String) -> Void) throws {
        stop()
        try ensureBinary()
        publicURL = nil
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binPath)
        proc.arguments = [
            "tunnel",
            "--no-autoupdate",
            "--url", "http://127.0.0.1:\(localPort)",
        ]
        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = Pipe() // cloudflared nuevo también emite JSON por stdout
        let outPipe = proc.standardOutput as! Pipe
        try proc.run()
        self.process = proc
        log("cloudflared started (PID \(proc.processIdentifier))")

        // Leer stderr buscando la URL
        let errHandle = errPipe.fileHandleForReading
        // Leer stdout (JSON en versiones nuevas)
        let outHandle = outPipe.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.watchForURL(errHandle: errHandle, outHandle: outHandle, onURL: onURL)
        }
    }

    func stop() {
        publicURL = nil
        if let p = process, p.isRunning {
            p.terminate()
            // Darle un momento, luego SIGKILL si sigue
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if p.isRunning { p.interrupt() }
            }
        }
        process = nil
    }

    private func watchForURL(errHandle: FileHandle, outHandle: FileHandle,
                              onURL: @escaping (String) -> Void) {
        let pattern = #"https://[a-zA-Z0-9-]+\.trycloudflare\.com"#
        let regex = try? NSRegularExpression(pattern: pattern)
        var found = false
        var errBuf = Data()
        var outBuf = Data()

        func checkForURL(in data: Data, buffer: inout Data) -> String? {
            buffer.append(data)
            // Limitar el buffer a los últimos 8KB
            if buffer.count > 8192 {
                buffer.removeFirst(buffer.count - 8192)
            }
            guard let text = String(data: buffer, encoding: .utf8) else { return nil }
            if let m = regex?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let r = Range(m.range, in: text) {
                return String(text[r])
            }
            return nil
        }

        // Usar readabilityHandler para lectura no bloqueante
        errHandle.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, !found else { return }
            if let text = String(data: data, encoding: .utf8) {
                self.log("cloudflared: \(text.prefix(200))")
                if text.contains("Registered tunnel connection") {
                    self.log("Tunnel registered at edge")
                }
            }
            if let url = checkForURL(in: data, buffer: &errBuf) {
                found = true
                errHandle.readabilityHandler = nil
                outHandle.readabilityHandler = nil
                self.log("Tunnel URL: \(url)")
                DispatchQueue.main.async { onURL(url) }
            }
        }
        outHandle.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, !found else { return }
            if let url = checkForURL(in: data, buffer: &outBuf) {
                found = true
                errHandle.readabilityHandler = nil
                outHandle.readabilityHandler = nil
                self.log("Tunnel URL: \(url)")
                DispatchQueue.main.async { onURL(url) }
            }
        }
        // Timeout de 60s
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
            if !found {
                errHandle.readabilityHandler = nil
                outHandle.readabilityHandler = nil
                self.log("ERROR: no tunnel URL in 60s")
            }
        }
    }
}
