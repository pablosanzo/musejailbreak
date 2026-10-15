import Foundation

/// Gestiona el túnel de fallback vía sish (SSH reverse tunnel).
///
/// - Usa el SSH del sistema (sin binario que empaquetar).
/// - Al encender: `ssh -R 10443:127.0.0.1:PORT fallback.musejailbreak.com` (TCP puro).
/// - Caddy termina TLS para tunnel.fallback.musejailbreak.com y proxea a 10443.
/// - Todo el tráfico viaja cifrado E2E (ver E2E.md): sish/Caddy solo ven bytes opacos.
///
/// Orden de failover (ver DESIGN.md):
///   1. Cloudflare Quick Tunnel (CloudflaredManager)
///   2. sish en fallback.musejailbreak.com (este manager)
///   3. If both fail: "Not available at the moment. Try again later."
final class SishManager {
    private var process: Process?
    private let log: (String) -> Void
    private var intentionalStop = false
    private var established = false

    /// Se llama si el ssh muere DESPUÉS de haber establecido el túnel
    /// (caída de red, NAT, servidor). BridgeEngine lo usa para reintentar.
    var onUnexpectedExit: ((String) -> Void)?

    private(set) var publicURL: String?

    /// Dominio del servidor sish.
    static let sishDomain = "fallback.musejailbreak.com"

    init(log: @escaping (String) -> Void) {
        self.log = log
    }

    /// Arranca el túnel sish. Llama a `onURL` cuando la URL pública está lista,
    /// o a `onError` si falla.
    ///
    /// Usa TCP puro (no HTTP): `ssh -R 10443:127.0.0.1:PORT`.
    /// sish hace forwarding TCP crudo (sin parsear HTTP/WebSocket).
    /// Caddy termina TLS en 443 para tunnel.fallback.musejailbreak.com
    /// y proxea el WebSocket a 127.0.0.1:10443.
    /// El cifrado E2E AES-256-GCM protege el payload (ver E2E.md).
    func start(localPort: UInt16, onURL: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
        stop()
        intentionalStop = false
        established = false
        publicURL = nil
        let sub = "tunnel"
        let url = "https://\(sub).\(Self.sishDomain)"
        /// Puerto TCP en el VPS para el forwarding (sish lo bindea en 0.0.0.0).
        let tcpPort = 10443
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        // -N: no ejecutar comando remoto. -T: sin TTY.
        // -R 10443:127.0.0.1:PORT: TCP forwarding puro (sish no parsea HTTP).
        // -o ExitOnForwardFailure=yes: falla rápido si el forward no se establece.
        proc.arguments = [
            "-N", "-T",
            "-p", "2222",
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3",
            "-o", "ConnectTimeout=20",
            "-R", "\(tcpPort):127.0.0.1:\(localPort)",
            Self.sishDomain,
        ]
        let errPipe = Pipe()
        proc.standardError = errPipe
        do {
            try proc.run()
        } catch {
            onError("ssh failed to start: \(error.localizedDescription)")
            return
        }
        self.process = proc
        self.publicURL = url
        log("sish ssh started (PID \(proc.processIdentifier)), URL: \(url)")
        // Supervisión: si el ssh muere tras establecer el túnel, avisar para
        // que BridgeEngine lo reestablezca. Sin esto, una caída dejaba el
        // fallback muerto (Caddy devolvía 502) hasta apagar/encender a mano.
        proc.terminationHandler = { [weak self] p in
            guard let self, !self.intentionalStop, self.established else { return }
            let msg = "sish ssh exited (status \(p.terminationStatus))"
            self.log(msg)
            DispatchQueue.main.async { self.onUnexpectedExit?(msg) }
        }

        // Verificar que el proceso sigue vivo tras 5s (si el forward falla,
        // ExitOnForwardFailure mata el ssh y lo detectamos aquí).
        let errHandle = errPipe.fileHandleForReading
        var errText = ""
        errHandle.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty, let text = String(data: data, encoding: .utf8) {
                errText += text
                self.log("sish err: \(text.prefix(200))")
            }
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self else { return }
            errHandle.readabilityHandler = nil
            if proc.isRunning {
                self.established = true
                self.log("sish tunnel established: \(url)")
                DispatchQueue.main.async { onURL(url) }
            } else {
                self.log("sish ssh died: \(errText.prefix(300))")
                DispatchQueue.main.async { onError("sish failed: \(errText.prefix(200))") }
            }
        }
    }

    func stop() {
        intentionalStop = true
        established = false
        publicURL = nil
        if let p = process {
            p.terminationHandler = nil
            if p.isRunning {
                p.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                    if p.isRunning { p.interrupt() }
                }
            }
        }
        process = nil
    }
}
