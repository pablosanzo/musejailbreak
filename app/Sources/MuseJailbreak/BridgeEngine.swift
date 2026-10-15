import AppKit
import Combine
import Darwin
import Foundation
import Network
import CoreGraphics

/// Motor del puente: Chrome (CDP) <-> WebSocket (relay) <-> TCP por stream.
///
/// Ciclo de vida:
///   OFF -> ON: genera código, arranca Chrome con CDP en
///     127.0.0.1:9222, abre WebSocket al relay como role=host.
///   Cada frame OPEN del relay abre una NWConnection TCP a Chrome y puentea
///   bytes en ambos sentidos hasta CLOSE.
///   ON -> OFF: mata Chrome, cancela el WebSocket, limpia el código.
///
/// `epoch` invalida los callbacks asíncronos obsoletos (p. ej. un receive
/// que completa después de apagar).
///
/// CLICS DE SISTEMA (OS-level):
///   El guest puede enviar un mensaje CDP con method="MuseJailbreak.osClick"
///   y params {x, y} (coordenadas de viewport). El host lo intercepta (no lo
///   reenvía a Chrome) y ejecuta un clic REAL a nivel de sistema operativo
///   via CGEvent con kCGHIDEventTap. El SO lo trata como input de hardware:
///   indistinguible de un dedo humano (isTrusted=true en la web).
///   Requiere permiso de Accesibilidad en el Mac.
///   La ventana de Chrome debe existir y no estar minimizada; puede estar
///   en segundo plano o en otro Space.
final class BridgeEngine: ObservableObject {

    enum State: Equatable {
        case off
        case starting(String)
        case on
        case error(String)
    }

    @Published private(set) var state: State = .off
    @Published private(set) var code: String?
    @Published private(set) var peerConnected = false
    @Published private(set) var logLines: [String] = []

    private var chromeProcess: Process?
    /// PID real del navegador (Chrome hace fork; processIdentifier es del lanzador).
    private var chromeRealPID: pid_t = 0
    private var loginProcess: Process?
    private var session: URLSession?
    private var webSocket: URLSessionWebSocketTask?
    private var streams: [UInt32: NWConnection] = [:]
    private let netQueue = DispatchQueue(label: "com.musejailbreak.net")
    private var pingTimer: Timer?
    /// Timer para debounce de desconexión: si el peer se reconecta en 15s,
    /// el UI no parpadea (se queda verde).
    private var disconnectDebounceTimer: Timer?
    private var reconnectAttempts = 0
    /// Índice en Config.relayCandidates() para el próximo intento.
    /// Si un relay cae, el siguiente intento usa el siguiente de la lista.
    private var relayIndex = 0
    private var epoch = 0
    // MARK: - Quick Tunnel (modo sin relay)
    private var tunnelServer: TunnelServer?
    private var cloudflared: CloudflaredManager?
    private var sish: SishManager?
    private var sishRestartScheduled = false
    /// Qué proveedor de túnel está activo: "quick" o "sish".
    private(set) var tunnelProvider: String?
    /// Cuándo se mostró la URL al usuario (para el botón "Try fallback").
    @Published private(set) var tunnelShownAt: Date?
    /// Cuándo el usuario copió los detalles (señal de que los compartió con el agente).
    @Published private(set) var copiedAt: Date?
    /// Mostrar botón "Try fallback instead": siempre que el túnel activo sea
    /// Quick Tunnel, incluso si el agente ya está conectado (2026-10-12:
    /// poder probar/cambiar al fallback en cualquier
    /// momento; al cambiar, el agente deberá reconectar con las nuevas
    /// credenciales).
    var canTryFallback: Bool {
        return tunnelProvider == "quick"
    }

    // MARK: - Gate de versión mínima (ver VersionGate.swift)
    /// True si una comprobación confirmó que esta build está por debajo de
    /// la versión mínima exigida: el puente no arranca y el menú bar
    /// muestra el aviso de actualización.
    @Published private(set) var updateRequired = false
    /// Destino del botón "Download the latest version" (la web del producto,
    /// salvo que el manifiesto indique otra URL).
    @Published private(set) var updateDownloadURL = Config.websiteURL
    private let versionGate = VersionGate()
    private var versionGateTimer: Timer?

    init() {
        // Bloqueo persistido: bloquea desde el arranque, sin esperar red.
        if let block = versionGate.persistedBlock {
            updateRequired = true
            updateDownloadURL = block.downloadURL
        }
        // Comprobación al arrancar y cada 12 h (la app vive en el menú bar:
        // un mínimo nuevo debe alcanzarla sin reiniciar).
        refreshVersionGate()
        versionGateTimer = Timer.scheduledTimer(withTimeInterval: 12 * 3600, repeats: true) { [weak self] _ in
            self?.refreshVersionGate()
        }
    }

    /// Al abrir el popover: re-comprobar si la última vez fue hace >1 h.
    func refreshVersionGateIfStale() {
        if versionGate.isStale() { refreshVersionGate() }
    }

    private func refreshVersionGate() {
        versionGate.check { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .blocked(_, let downloadURL):
                    self.updateDownloadURL = downloadURL
                    if !self.updateRequired {
                        self.updateRequired = true
                        self.log("Version gate: this build is below the minimum required — update needed.")
                        // Forzado de verdad: si el puente estaba en marcha, se apaga.
                        if case .off = self.state {} else { self.turnOff() }
                    }
                case .ok:
                    if self.updateRequired {
                        self.updateRequired = false
                        self.log("Version gate: OK — minimum requirement met or lifted.")
                    }
                case .unknown:
                    break // fail-open: sin red o manifiesto ilegible, no cambia nada
                }
            }
        }
    }

    /// El usuario copió los detalles (los va a compartir con el agente).
    func notifyCopied() {
        copiedAt = Date()
    }

    /// El usuario pide cambiar a sish manualmente.
    func switchToFallback() {
        let e = epoch
        guard let server = tunnelServer else { return }
        log("User requested fallback → switching to sish…")
        // Cambio de transporte deliberado: la UI debe mostrar desconectado
        // desde ya hasta que el agente reconecte por el fallback (sin el
        // debounce de 15s de las reconexiones breves del mismo transporte).
        setPeerConnected(false, immediate: true)
        cloudflared?.stop()
        cloudflared = nil
        tunnelURL = nil
        tunnelShownAt = nil
        copiedAt = nil
        startSishFallback(server: server, epoch: e, tunnelStart: Date())
    }
    /// URL pública del túnel (wss://xxx.trycloudflare.com)
    @Published private(set) var tunnelURL: String?
    /// Token de emparejamiento (lo genera el TunnelServer)
    var tunnelToken: String? { tunnelServer?.token }
    /// Clave E2E (ver E2E.md). Se muestra en el UI junto al token.
    var tunnelE2EKey: String? { tunnelServer?.e2eKeyString }

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    // MARK: - API pública (llamar desde el hilo principal)

    // MARK: Onboarding

    /// ¿Falta completar el onboarding? (primera vez o reset manual)
    func needsOnboarding() -> Bool {
        !UserDefaults.standard.bool(forKey: "mj_onboarding_complete")
    }

    func markOnboardingComplete() {
        UserDefaults.standard.set(true, forKey: "mj_onboarding_complete")
        log("Onboarding completed")
    }

    /// Permiso de Accesibilidad: imprescindible para los clics reales.
    func isAccessibilityGranted() -> Bool {
        AXIsProcessTrusted()
    }

    /// Abre Ajustes del Sistema directamente en Privacidad > Accesibilidad.
    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func toggle() {
        switch state {
        case .off, .error:
            turnOn()
        case .on, .starting:
            turnOff()
        }
    }

    func turnOn() {
        if updateRequired {
            log("Version gate: bridge start blocked — update required.")
            return
        }
        epoch += 1
        let e = epoch
        reconnectAttempts = 0
        sishRestartScheduled = false
        session = URLSession(configuration: .default)

        setPeerConnected(false)
        setState(.starting("Starting…"))
        log("Starting bridge… (\(Config.version))")

        guard FileManager.default.fileExists(atPath: Config.chromeExecutablePath) else {
            let msg = "Chrome not found in /Applications."
            setState(.error(msg))
            log("ERROR: \(msg)")
            notifyChromeMissing()
            return
        }
        terminateChrome() // in case a leftover from a previous session

        // Clean Singleton* locks from a dead session
        let singletonFiles = ["SingletonLock", "SingletonSocket", "SingletonCookie"]
        for name in singletonFiles {
            let p = (Config.chromeProfileDir as NSString).appendingPathComponent(name)
            try? FileManager.default.removeItem(atPath: p)
        }

        // Phase 1: Tunnel first (user sees URL/token + progress before Chrome opens)
        startTunnelFirst(epoch: e)
    }

    /// Phase 1: Start local server + Quick Tunnel. On URL ready, wait min 5s
    /// (UX: user sees/copies URL+token), then launch Chrome (Phase 2).
    private func startTunnelFirst(epoch e: Int) {
        guard epoch == e else { return }
        let tunnelStart = Date()
        setState(.starting("Starting tunnel…"))
        let server = TunnelServer()
        server.onMessage = { [weak self] text in
            guard let self, self.epoch == e else { return }
            self.handleControl(text, epoch: e)
        }
        server.onBinary = { [weak self] data in
            guard let self, self.epoch == e else { return }
            // DEBUG: log todo lo que llega por binario
            let preview = String(data: data.prefix(80), encoding: .utf8) ?? "<no utf8>"
            self.log("BIN recv \(data.count)b: \(preview.prefix(60))")
            // El guest puede enviar control (osClick, getVersion, getLogs) por binario si su
            // librería WS no distingue opcodes. Detectar JSON de control.
            if let text = String(data: data, encoding: .utf8),
               text.contains("\"type\"") && (text.contains("\"osClick\"") || text.contains("\"getVersion\"") || text.contains("\"getLogs\"") || text.contains("\"osType\"") || text.contains("\"osKey\"")) {
                self.log("BIN -> control detectado")
                self.handleControl(text, epoch: e)
                return
            }
            self.handleFrame(data, epoch: e)
        }
        server.onPeerChange = { [weak self] connected in
            guard let self, self.epoch == e else { return }
            self.setPeerConnected(connected)
            if connected {
                self.log("Muse connected ✓ (direct tunnel)")
            } else {
                self.log("Muse disconnected")
            }
        }
        do {
            let port = try server.start()
            self.tunnelServer = server
            log("Local server on 127.0.0.1:\(port)")
        } catch {
            setState(.error("Could not start local server: \(error.localizedDescription)"))
            log("ERROR local server: \(error)")
            return
        }
        // Failover chain (ver DESIGN.md): Quick Tunnel → sish → error.
        // El usuario no ve la diferencia: misma URL+token+e2eKey, distinto proveedor.
        // MUSEJAILBREAK_FORCE_SISH=1: salta Quick Tunnel (para pruebas).
        if ProcessInfo.processInfo.environment["MUSEJAILBREAK_FORCE_SISH"] == "1" {
            self.log("MUSEJAILBREAK_FORCE_SISH=1 → usando sish directamente")
            self.startSishFallback(server: server, epoch: e, tunnelStart: tunnelStart)
        } else {
            self.startQuickTunnel(server: server, epoch: e, tunnelStart: tunnelStart)
        }
    }

    /// Intento 1: Cloudflare Quick Tunnel.
    private func startQuickTunnel(server: TunnelServer, epoch e: Int, tunnelStart: Date) {
        let cfm = CloudflaredManager { [weak self] msg in self?.log(msg) }
        self.cloudflared = cfm
        setState(.starting("Creating public tunnel…"))
        // Timeout: si en 45s no hay URL, pasamos a sish.
        var quickDone = false
        DispatchQueue.global().asyncAfter(deadline: .now() + 45) { [weak self] in
            guard let self, self.epoch == e, !quickDone else { return }
            self.log("Quick Tunnel timeout → trying fallback (sish)…")
            cfm.stop()
            self.startSishFallback(server: server, epoch: e, tunnelStart: tunnelStart)
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self, self.epoch == e else { return }
            do {
                try cfm.start(localPort: server.port) { [weak self] url in
                    guard let self, self.epoch == e else { return }
                    quickDone = true
                    self.tunnelProvider = "quick"
                    // Sin self-test: si cloudflared da URL, la mostramos.
                    // Si el agente no puede conectar, el usuario ve el botón "Try fallback".
                    self.showTunnel(url: url, server: server, epoch: e, tunnelStart: tunnelStart)
                }
            } catch {
                guard self.epoch == e, !quickDone else { return }
                quickDone = true
                self.log("Quick Tunnel failed (\(error.localizedDescription)) → trying fallback (sish)…")
                DispatchQueue.main.async {
                    self.startSishFallback(server: server, epoch: e, tunnelStart: tunnelStart)
                }
            }
        }
    }

    /// Intento 2: sish en fallback.musejailbreak.com.
    private func startSishFallback(server: TunnelServer, epoch e: Int, tunnelStart: Date) {
        guard epoch == e else { return }
        let sm = SishManager { [weak self] msg in self?.log(msg) }
        self.sish = sm
        // Si el ssh cae tras establecerse, reestablecer automáticamente.
        // (Antes no había supervisión tras los primeros 5s: el túnel podía
        // morir y Caddy devolvía 502 hasta apagar/encender a mano.)
        sm.onUnexpectedExit = { [weak self] msg in
            guard let self, self.epoch == e, self.tunnelProvider == "sish",
                  !self.sishRestartScheduled else { return }
            self.sishRestartScheduled = true
            self.log("sish tunnel dropped (\(msg)) — restarting in 2s…")
            self.setPeerConnected(false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.epoch == e, self.tunnelProvider == "sish" else { return }
                self.sishRestartScheduled = false
                guard let server = self.tunnelServer else { return }
                self.sish?.stop()
                self.sish = nil
                self.startSishFallback(server: server, epoch: e, tunnelStart: Date())
            }
        }
        setState(.starting("Connecting fallback…"))
        sm.start(localPort: server.port, onURL: { [weak self] url in
            guard let self, self.epoch == e else { return }
            self.tunnelProvider = "sish"
            self.showTunnel(url: url, server: server, epoch: e, tunnelStart: tunnelStart)
        }, onError: { [weak self] err in
            guard let self, self.epoch == e else { return }
            self.log("ERROR sish: \(err)")
            self.setState(.error("Not available at the moment. Try again later."))
        })
    }

    /// El túnel funciona: mostrar URL al usuario y abrir Chrome.
    private func showTunnel(url: String, server: TunnelServer, epoch e: Int, tunnelStart: Date) {
        guard epoch == e else { return }
        // Ambos proveedores usan wss:// (TLS).
        // Quick Tunnel: TLS de Cloudflare. sish: TLS vía Caddy con Let's Encrypt.
        // El cifrado E2E AES-256-GCM protege el payload (ver E2E.md).
        let wsURL = url.replacingOccurrences(of: "https://", with: "wss://")
                       .replacingOccurrences(of: "http://", with: "wss://")
        self.tunnelURL = wsURL
        self.tunnelShownAt = Date()
        self.log("Tunnel ready (\(self.tunnelProvider ?? "?")): \(wsURL)")
        self.log("Token: \(server.token)")
        self.log("E2E key: \(server.e2eKeyString.prefix(8))… (ver E2E.md)")
        // Min 10s UX: user sees/copies URL+token before Chrome opens
        let elapsed = Date().timeIntervalSince(tunnelStart)
        let wait = max(0, 10.0 - elapsed)
        self.setState(.starting("Tunnel ready — opening Chrome…"))
        DispatchQueue.global().asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.epoch == e else { return }
            self.launchChrome(epoch: e)
        }
    }

    /// Phase 2: Launch Chrome (after tunnel is ready and user has seen URL/token).
    /// Uses `open -g` to launch in background without stealing focus —
    /// the menu bar popover stays visible.
    private func launchChrome(epoch e: Int) {
        guard epoch == e else { return }
        // Si Chrome ya está corriendo con nuestro perfil (p.ej. del intento
        // de Quick Tunnel antes del fallback), no lanzar otro: solo maximizar.
        findRealChromePID()
        if chromeRealPID > 0 {
            log("Chrome ya corriendo (PID \(chromeRealPID)), maximizando ventana existente")
            DispatchQueue.main.async { [weak self] in
                self?.maximizeChromeWindow()
            }
            // Ir directo a esperar CDP (modo túnel, sin código)
            self.pollCDPForMaximize(hosts: ["127.0.0.1", "::1"], epoch: e, deadline: Date().addingTimeInterval(30))
            return
        }
        setState(.starting("Launching Chrome (dedicated profile)…"))
        // Patch Preferences to prevent "Restore pages?" dialog.
        // Chrome shows it when exit_type=Crashed or exited_cleanly=false.
        // Flags alone (--disable-session-crashed-bubble) are not reliable.
        patchPreferencesForCleanExit()
        // open -g: background (don't bring to front, popover stays visible)
        // open -n: new instance (separate from user's Chrome)
        // --args: pass through to Chrome
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = [
            "-g", "-n", "-a", "Google Chrome",
            "--args",
            "--user-data-dir=\(Config.chromeProfileDir)",
            "--remote-debugging-port=\(Config.cdpPort)",
            "--remote-allow-origins=*",
            "--window-position=0,0",
            "--window-size=900,700",
            "--start-maximized",
            "--no-first-run",
            "--disable-default-apps",
            "--disable-component-update",
            "--no-default-browser-check",
            "--disable-session-crashed-bubble",
            "--hide-crash-restore-bubble",
            "--disable-crash-restore",
            "--disable-infobars",
            "--noerrors",
        ]
        do {
            try proc.run()
        } catch {
            setState(.error("Could not launch Chrome: \(error.localizedDescription)"))
            log("ERROR launching Chrome: \(error)")
            return
        }
        // Note: with `open`, we don't get the PID directly. findRealChromePID
        // will locate it via pgrep.
        log("Chrome launching in background, waiting for CDP…")
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.findRealChromePID()
        }
        waitForCDPThenMaximize(epoch: e, deadline: Date().addingTimeInterval(20))
    }

    /// Patches Chrome's Preferences to mark a clean exit, preventing the
    /// "Restore pages?" dialog. Must be called BEFORE Chrome launches.
    private func patchPreferencesForCleanExit() {
        let prefsPath = (Config.chromeProfileDir as NSString)
            .appendingPathComponent("Default/Preferences")
        guard FileManager.default.fileExists(atPath: prefsPath),
              let data = try? Data(contentsOf: URL(fileURLWithPath: prefsPath)),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        // profile.exit_type: "Crashed" -> "Normal"
        if var profile = json["profile"] as? [String: Any] {
            profile["exit_type"] = "Normal"
            profile["exited_cleanly"] = true
            json["profile"] = profile
        }
        // Also check top-level (some versions store it differently)
        if var profile = json["profile"] as? [String: Any] {
            // Already handled above
            _ = profile
        }
        if let outData = try? JSONSerialization.data(withJSONObject: json, options: []) {
            try? outData.write(to: URL(fileURLWithPath: prefsPath))
            log("Preferences patched for clean exit")
        }
    }

    /// Encuentra el PID real del Chrome dedicado (el hijo con ventana visible).
    private func findRealChromePID() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        task.arguments = ["-f", "MuseJailbreak/ChromeProfile"]
        let pipe = Pipe()
        task.standardOutput = pipe
        do {
            try task.run()
            task.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            guard let output = String(data: data, encoding: .utf8) else { return }
            let pids = output.components(separatedBy: .whitespacesAndNewlines)
                .compactMap { Int32($0) }.filter { $0 > 0 }
            // Quedarse con el que tiene ventana visible (no un helper).
            // Por simplicidad: el primero que tenga ventanas en CGWindowList.
            guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return }
            for pid in pids {
                for w in list {
                    if (w[kCGWindowOwnerPID as String] as? Int32) == pid,
                       (w[kCGWindowLayer as String] as? Int) == 0 {
                        self.chromeRealPID = pid
                        self.log("Real Chrome PID: \(pid)")
                        // Guardar para matar al apagar aunque la app se reinicie
                        let pidFile = (Config.chromeProfileDir as NSString).appendingPathComponent("musejailbreak.pid")
                        try? String(pid).write(toFile: pidFile, atomically: true, encoding: .utf8)
                        return
                    }
                }
            }
        } catch {
            log("ERROR finding real PID: \(error)")
        }
    }

    /// Espera al CDP y arranca el modo Quick Tunnel (sin relay).
    private func waitForCDPThenMaximize(epoch e: Int, deadline: Date) {
        guard epoch == e else { return }
        pollCDPForMaximize(hosts: ["127.0.0.1", "::1"], epoch: e, deadline: deadline)
    }

    private func pollCDPForMaximize(hosts: [String], epoch e: Int, deadline: Date) {
        guard epoch == e else { return }
        guard let host = hosts.first else {
            if Date() < deadline {
                netQueue.asyncAfter(deadline: .now() + 0.5) {
                    self.waitForCDPThenMaximize(epoch: e, deadline: deadline)
                }
            } else {
                self.terminateChrome()
                self.setState(.error("Chrome did not open CDP port in time"))
                self.log("ERROR: CDP not responding on 127.0.0.1/[::1]:\(Config.cdpPort)")
            }
            return
        }
        let hostPart = host.contains(":") ? "[\(host)]" : host
        var req = URLRequest(url: URL(string: "http://\(hostPart):\(Config.cdpPort)/json/version")!)
        req.timeoutInterval = 2
        URLSession.shared.dataTask(with: req) { [weak self] _, resp, _ in
            guard let self, self.epoch == e else { return }
            if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                Config.cdpHost = host
                self.log("CDP ready on \(hostPart):\(Config.cdpPort)")
                DispatchQueue.main.sync {
                    self.maximizeChromeWindow()
                }
                // Tunnel already running from Phase 1 — just mark ON
                self.setState(.on)
                self.log("Bridge ON — waiting for Muse…")
            } else {
                self.pollCDPForMaximize(hosts: Array(hosts.dropFirst()), epoch: e, deadline: deadline)
            }
        }.resume()
    }

    func turnOff() {
        epoch += 1
        stopPing()
        for (_, conn) in streams { conn.cancel() }
        streams.removeAll()
        // Modo túnel: parar servidor, cloudflared y sish
        cloudflared?.stop()
        cloudflared = nil
        sish?.stop()
        sish = nil
        tunnelProvider = nil
        sishRestartScheduled = false
        tunnelShownAt = nil
        copiedAt = nil
        tunnelServer?.stop()
        tunnelServer = nil
        tunnelURL = nil
        if let ws = webSocket {
            webSocket = nil
            ws.cancel(with: .normalClosure, reason: nil)
        }
        session?.invalidateAndCancel()
        session = nil
        terminateChrome()
        setCode(nil)
        setPeerConnected(false)
        reconnectAttempts = 0
        setState(.off)
        log("Bridge off")
    }

    /// Abre el perfil dedicado en ventana visible para iniciar sesión a mano
    /// una vez (webs con login, etc.). El perfil no puede abrirse dos veces a la vez.
    func loginMode() {
        if case .on = state {
            log("Turning off bridge to open login window…")
            turnOff()
        }
        // Si quedó un Chrome de login colgado (ventana cerrada pero proceso
        // vivo: Chrome no muere al cerrar la ventana), lo matamos en vez de
        // bloquear con "ya hay una ventana abierta".
        if let old = loginProcess, old.isRunning {
            log("Closing leftover login window…")
            loginProcess = nil
            old.terminate()
            let pid = old.processIdentifier
            netQueue.asyncAfter(deadline: .now() + 2) {
                if old.isRunning { kill(pid, SIGKILL) }
            }
            // Los cerrojos Singleton* de la sesión muerta harían que el nuevo
            // Chrome abortase al arrancar.
            for name in ["SingletonLock", "SingletonSocket", "SingletonCookie"] {
                let p = (Config.chromeProfileDir as NSString).appendingPathComponent(name)
                try? FileManager.default.removeItem(atPath: p)
            }
            Thread.sleep(forTimeInterval: 1.0)
        } else {
            loginProcess = nil
        }
        guard FileManager.default.fileExists(atPath: Config.chromeExecutablePath) else {
            notifyChromeMissing()
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: Config.chromeExecutablePath)
        proc.arguments = [
            "--user-data-dir=\(Config.chromeProfileDir)",
            "--no-first-run",
            "--disable-default-apps",
            "--disable-component-update",
            "--no-default-browser-check",
        ]
        do {
            try proc.run()
            loginProcess = proc
            log("Login window open: log in and close it when done")
            proc.terminationHandler = { [weak self] _ in
                DispatchQueue.main.async { self?.log("Login window closed") }
            }
        } catch {
            log("Could not open Chrome: \(error.localizedDescription)")
        }
    }

    func copyCode() {
        guard let code else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        log("Code copied to clipboard")
    }

    // MARK: - Chrome

    private func terminateChrome() {
        // Matar por el PID real (el hijo con la ventana), no solo el lanzador.
        if chromeRealPID != 0 {
            kill(chromeRealPID, SIGTERM)
            let pid = chromeRealPID
            netQueue.asyncAfter(deadline: .now() + 2) {
                // SIGKILL si sigue vivo
                if kill(pid, 0) == 0 {
                    kill(pid, SIGKILL)
                }
            }
            chromeRealPID = 0
            // Limpiar el fichero PID
            let pidFile = (Config.chromeProfileDir as NSString).appendingPathComponent("musejailbreak.pid")
            try? FileManager.default.removeItem(atPath: pidFile)
        }
        guard let proc = chromeProcess else { return }
        chromeProcess = nil
        guard proc.isRunning else { return }
        proc.terminate()
        let pid = proc.processIdentifier
        netQueue.asyncAfter(deadline: .now() + 2) {
            if proc.isRunning {
                kill(pid, SIGKILL)
            }
        }
    }

    private func waitForCDPThenConnect(code: String, epoch e: Int, deadline: Date) {
        guard epoch == e else { return }
        // Chrome puede atar el puerto a IPv4 (127.0.0.1) o IPv6 (::1) según
        // la máquina; se sondea con ambos y se recuerda el que responda.
        pollCDP(hosts: ["127.0.0.1", "::1"], code: code, epoch: e, deadline: deadline)
    }

    private func pollCDP(hosts: [String], code: String, epoch e: Int, deadline: Date) {
        guard epoch == e else { return }
        guard let host = hosts.first else {
            // Ningún host respondió en esta ronda.
            if Date() < deadline {
                netQueue.asyncAfter(deadline: .now() + 0.5) {
                    self.waitForCDPThenConnect(code: code, epoch: e, deadline: deadline)
                }
            } else {
                // Sin CDP no hay nada que puentear: matar el Chrome zombie para
                // no dejar el perfil bloqueado al siguiente intento.
                self.terminateChrome()
                self.setState(.error("Chrome did not open the CDP port in time"))
                self.log("ERROR: CDP not responding on 127.0.0.1/[::1]:\(Config.cdpPort)")
            }
            return
        }
        let hostPart = host.contains(":") ? "[\(host)]" : host
        var req = URLRequest(url: URL(string: "http://\(hostPart):\(Config.cdpPort)/json/version")!)
        req.timeoutInterval = 2
        URLSession.shared.dataTask(with: req) { [weak self] _, resp, _ in
            guard let self, self.epoch == e else { return }
            if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                Config.cdpHost = host
                self.log("CDP ready on \(hostPart):\(Config.cdpPort)")
                // Maximizar la ventana al área visible (con menu bar visible).
                DispatchQueue.main.sync {
                    self.maximizeChromeWindow()
                }
                self.connectWebSocket(code: code, epoch: e)
            } else {
                self.pollCDP(hosts: Array(hosts.dropFirst()), code: code, epoch: e, deadline: deadline)
            }
        }.resume()
    }

    /// Maximiza la ventana del Chrome al área visible de la pantalla
    /// (ocupa todo el escritorio pero se sigue viendo el menu bar).
    private func maximizeChromeWindow() {
        // Usar el PID real del Chrome (no el del lanzador, por el fork).
        // findRealChromePID() lo guarda en chromeRealPID.
        findRealChromePID()
        let pid: pid_t
        if chromeRealPID > 0 {
            pid = chromeRealPID
        } else if let proc = chromeProcess {
            pid = proc.processIdentifier
        } else {
            return
        }
        guard let screen = NSScreen.main else { return }
        let frame = screen.visibleFrame
        let app = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement],
              let win = windows.first else {
            log("maximizar: no encuentro ventanas AX")
            return
        }
        var pos = frame.origin
        if let posValue = AXValueCreate(.cgPoint, &pos) {
            AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posValue)
        }
        var size = frame.size
        if let sizeValue = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeValue)
        }
        log("Chrome maximized (\(Int(frame.width))×\(Int(frame.height)))")
    }

    // MARK: - WebSocket (relay)

    /// Conecta al relay candidato actual (federación: los candidatos se
    /// prueban en orden; si uno cae, el siguiente intento usa el siguiente).
    private func connectWebSocket(code: String, epoch e: Int) {
        guard epoch == e else { return }
        if session == nil { session = URLSession(configuration: .default) }
        let candidates = Config.relayCandidates()
        guard !candidates.isEmpty else {
            setState(.error("No hay relays configurados"))
            log("ERROR: lista de relays vacía")
            return
        }
        let base = candidates[relayIndex % candidates.count]
        guard let url = URL(string: "\(base)/p/\(code)?role=host") else {
            log("URL de relay inválida, la salto: \(base)")
            relayIndex += 1
            socketDown(reason: "URL de relay inválida", closeCode: -1, epoch: e)
            return
        }
        setState(.starting("Conectando al relay…"))
        log("Probando relay: \(base)")
        let task = session!.webSocketTask(with: url)
        webSocket = task
        task.resume()

        // Timeout de handshake: si en 10s no hay ping OK, el handshake está
        // colgado (URLSessionWebSocketTask no falla solo). Reintentar.
        let timeoutWork = DispatchWorkItem { [weak self] in
            guard let self, self.epoch == e, self.webSocket === task else { return }
            self.log("Timeout de handshake (10s), reintentando…")
            self.webSocket = nil
            task.cancel(with: .goingAway, reason: nil)
            self.socketDown(reason: "timeout de handshake", closeCode: -1, epoch: e)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: timeoutWork)

        // Ping inmediato: si responde, el handshake completó de verdad.
        // Solo entonces se anuncia "Puente ON".
        task.sendPing { [weak self] err in
            guard let self, self.epoch == e, self.webSocket === task else { return }
            timeoutWork.cancel()
            if let err = err {
                self.socketDown(reason: "ping inicial: \(err.localizedDescription)",
                                closeCode: -1, epoch: e)
                return
            }
            self.startPing(epoch: e)
            self.setState(.on)
            self.log("Puente ON vía \(base) — esperando a Muse (código \(code))…")
            self.receiveLoop(epoch: e)
        }
    }

    private func receiveLoop(epoch e: Int) {
        webSocket?.receive { [weak self] result in
            guard let self, self.epoch == e else { return }
            switch result {
            case .success(let message):
                switch message {
                case .data(let data):
                    self.handleFrame(Data(data), epoch: e)
                case .string(let text):
                    self.handleControl(text, epoch: e)
                @unknown default:
                    break
                }
                self.receiveLoop(epoch: e)
            case .failure(let error):
                let cc = self.webSocket?.closeCode.rawValue ?? -1
                self.webSocket = nil
                self.socketDown(reason: "código \(cc): \(error.localizedDescription)",
                                closeCode: cc, epoch: e)
            }
        }
    }

    private func handleControl(_ text: String, epoch e: Int) {
        guard epoch == e else { return }
        // El relay avisa con {"type":"paired"} cuando el guest se une.
        if text.contains("\"paired\"") {
            setPeerConnected(true)
            log("Muse conectado ✓")
            return
        }
        // Clic de sistema: {"type":"osClick","x":400,"y":300,"id":"abc"}
        // El guest lo envía por el canal de control (texto). Se ejecuta como
        // clic REAL del SO via CGEvent y se responde {"type":"osClickResult",...}.
        if text.contains("\"getVersion\"") {
            let resp = "{\"type\":\"version\",\"version\":\"\(Config.version)\"}"
            if let data = resp.data(using: .utf8) {
                tunnelServer?.broadcastBinary(data)
            }
            return
        }
        if text.contains("\"getLogs\"") {
            let logs = logLines.suffix(50).joined(separator: "\\n")
            let escaped = logs.replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n")
            let resp = "{\"type\":\"logs\",\"logs\":\"\(escaped)\"}"
            if let data = resp.data(using: .utf8) {
                tunnelServer?.broadcastBinary(data)
            }
            return
        }
        if text.contains("\"osClick\"") {
            handleOsClickControl(text, epoch: e)
            return
        }
        // Typing real por teclado: {"type":"osType","text":"hola","id":"abc"}
        if text.contains("\"osType\"") {
            handleOsTypeControl(text, epoch: e)
            return
        }
        // Tecla especial: {"type":"osKey","key":"enter","id":"abc"}
        if text.contains("\"osKey\"") {
            handleOsKeyControl(text, epoch: e)
            return
        }
    }

    /// Maneja MuseJailbreak.osClick vía CDP (canal que sí funciona).
    /// Formato: {"id":123,"method":"MuseJailbreak.osClick","params":{"x":100,"y":200,"vh":688}}
    private func handleOsClickCDP(_ text: String, streamID: UInt32, epoch e: Int) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["id"] as? Int,
              let params = json["params"] as? [String: Any],
              let x = params["x"] as? Double,
              let y = params["y"] as? Double else {
            log("osClickCDP: mensaje malformado")
            return
        }
        let vh = params["vh"] as? Double ?? 688.0
        let (ok, reason) = postSystemClick(viewportX: x, viewportY: y, viewportH: vh)
        log("osClickCDP x=\(Int(x)) y=\(Int(y)) -> \(ok ? "OK" : "FALLO: \(reason)")")
        // Respuesta CDP via Frame
        let resp = "{\"id\":\(id),\"result\":{\"ok\":\(ok ? "true" : "false"),\"reason\":\"\(reason)\"}}"
        if let respData = resp.data(using: .utf8) {
            let frame = Frame.encode(streamID: streamID, flags: FrameFlags.data, payload: respData)
            tunnelServer?.broadcastBinary(frame)
        }
    }

    /// Maneja MuseJailbreak.getVersion vía CDP.
    private func handleGetVersionCDP(_ text: String, streamID: UInt32, epoch e: Int) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["id"] as? Int else {
            return
        }
        let resp = "{\"id\":\(id),\"result\":{\"version\":\"\(Config.version)\"}}"
        if let respData = resp.data(using: .utf8) {
            let frame = Frame.encode(streamID: streamID, flags: FrameFlags.data, payload: respData)
            tunnelServer?.broadcastBinary(frame)
        }
    }

    /// Ejecuta un osClick recibido por el canal de control.
    private func handleOsClickControl(_ text: String, epoch e: Int) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let x = json["x"] as? Double,
              let y = json["y"] as? Double else {
            log("osClick: mensaje malformado")
            return
        }
        let id = json["id"] as? String ?? ""
        // vh: alto del viewport (lo envía el guest; fallback 613 para compat).
        let vh = json["vh"] as? Double ?? 613.0
        let (ok, reason) = postSystemClick(viewportX: x, viewportY: y, viewportH: vh)
        log("osClick x=\(Int(x)) y=\(Int(y)) -> \(ok ? "OK" : "FALLO: \(reason)")")
        let resp = "{\"type\":\"osClickResult\",\"id\":\"\(id)\",\"ok\":\(ok ? "true" : "false"),\"reason\":\"\(reason)\"}"
        if let data = resp.data(using: .utf8) {
            tunnelServer?.broadcastBinary(data)
        }
    }

    /// Maneja {"type":"osType","text":"...","id":"..."}: escribe texto real via CGEvent.
    private func handleOsTypeControl(_ text: String, epoch e: Int) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let txt = json["text"] as? String else {
            log("osType: mensaje malformado")
            return
        }
        let id = json["id"] as? String ?? ""
        let (ok, reason) = postSystemText(txt)
        log("osType \"\(txt.prefix(20))\" -> \(ok ? "OK" : "FALLO: \(reason)")")
        let resp = "{\"type\":\"osTypeResult\",\"id\":\"\(id)\",\"ok\":\(ok ? "true" : "false"),\"reason\":\"\(reason)\"}"
        if let data = resp.data(using: .utf8) {
            tunnelServer?.broadcastBinary(data)
        }
    }

    /// Maneja {"type":"osKey","key":"enter","id":"..."}: pulsa tecla especial via CGEvent.
    private func handleOsKeyControl(_ text: String, epoch e: Int) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let key = json["key"] as? String else {
            log("osKey: mensaje malformado")
            return
        }
        let id = json["id"] as? String ?? ""
        let (ok, reason) = postSystemKey(key)
        log("osKey \(key) -> \(ok ? "OK" : "FALLO: \(reason)")")
        let resp = "{\"type\":\"osKeyResult\",\"id\":\"\(id)\",\"ok\":\(ok ? "true" : "false"),\"reason\":\"\(reason)\"}"
        if let data = resp.data(using: .utf8) {
            tunnelServer?.broadcastBinary(data)
        }
    }

    /// Escribe texto REAL via CGEvent (kCGHIDEventTap, isTrusted=true).
    private func postSystemText(_ text: String) -> (ok: Bool, reason: String) {
        guard AXIsProcessTrusted() else {
            return (false, "no_accessibility_permission")
        }
        activateDedicatedChrome()
        guard let src = CGEventSource(stateID: .hidSystemState) else {
            return (false, "no_event_source")
        }
        for scalar in text.unicodeScalars {
            var utf16 = Array(String(scalar).utf16)
            // Key down
            if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true) {
                down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                down.post(tap: .cghidEventTap)
            }
            usleep(5_000) // 5ms entre teclas
            // Key up
            if let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                up.post(tap: .cghidEventTap)
            }
            usleep(5_000)
        }
        return (true, "ok")
    }

    /// Pulsa tecla especial REAL via CGEvent.
    private func postSystemKey(_ key: String) -> (ok: Bool, reason: String) {
        guard AXIsProcessTrusted() else {
            return (false, "no_accessibility_permission")
        }
        activateDedicatedChrome()
        guard let src = CGEventSource(stateID: .hidSystemState) else {
            return (false, "no_event_source")
        }
        let vk: CGKeyCode
        switch key.lowercased() {
        case "enter", "return": vk = 36  // kVK_Return
        case "tab": vk = 48
        case "escape", "esc": vk = 53
        case "delete", "backspace": vk = 51
        case "up": vk = 126
        case "down": vk = 125
        case "left": vk = 123
        case "right": vk = 124
        default: return (false, "unknown_key")
        }
        if let down = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: true) {
            down.post(tap: .cghidEventTap)
        }
        usleep(50_000)
        if let up = CGEvent(keyboardEventSource: src, virtualKey: vk, keyDown: false) {
            up.post(tap: .cghidEventTap)
        }
        return (true, "ok")
    }

    /// El socket cayó. 4001 = pair timeout del relay: el guest aún no llegó;
    /// se reintenta indefinidamente con el MISMO código (UX "wormhole
    /// continuo"). Otros fallos: backoff exponencial con tope de intentos.
    private func socketDown(reason: String, closeCode: Int, epoch e: Int) {
        guard epoch == e else { return }
        stopPing()
        for (_, conn) in streams { conn.cancel() }
        streams.removeAll()
        webSocket = nil
        guard let code else { turnOff(); return }

        if closeCode == 4001 {
            // El relay nos echó por timeout esperando al guest: reintentar
            // sin contar como fallo (el código sigue siendo válido).
            reconnectAttempts = 0
            setPeerConnected(false)
            setState(.on)
            log("Sin guest todavía; sigo esperando con el mismo código…")
            netQueue.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, self.epoch == e else { return }
                self.connectWebSocket(code: code, epoch: e)
            }
            return
        }

        reconnectAttempts += 1
        if reconnectAttempts > Config.maxReconnectAttempts {
            setState(.error("No connection to relay: \(reason)"))
            log("ERROR: \(reason). Apaga y enciende para reintentar.")
            return
        }
        // Federación: el siguiente intento prueba el siguiente relay de la lista.
        relayIndex += 1
        let delay = Double(reconnectAttempts) * 2.0
        setPeerConnected(false)
        setState(.starting("Reconectando…"))
        log("Relay caído (\(reason)); reintento en \(Int(delay))s")
        netQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.epoch == e else { return }
            self.connectWebSocket(code: code, epoch: e)
        }
    }

    private func startPing(epoch e: Int) {
        stopPing()
        pingTimer = Timer.scheduledTimer(withTimeInterval: Config.wsPingInterval,
                                         repeats: true) { [weak self] _ in
            guard let self, self.epoch == e else { return }
            self.webSocket?.sendPing { [weak self] err in
                if let err = err {
                    self?.socketDown(reason: "ping falló: \(err.localizedDescription)",
                                     closeCode: -1, epoch: e)
                }
            }
        }
    }

    private func stopPing() {
        pingTimer?.invalidate()
        pingTimer = nil
    }

    // MARK: - Frames <-> TCP (Chrome)

    private func handleFrame(_ data: Data, epoch e: Int) {
        guard epoch == e else { return }
        guard let frame = Frame.decode(data) else {
            log("Frame inválido (\(data.count) bytes)")
            return
        }
        if frame.flags & FrameFlags.open != 0 {
            openTCP(streamID: frame.streamID, epoch: e)
        } else if frame.flags & FrameFlags.data != 0 {
            // Interceptar métodos MuseJailbreak.*: no van a Chrome.
            if let text = String(data: frame.payload, encoding: .utf8) {
                if text.contains("\"MuseJailbreak.osClick\"") {
                    handleOsClickCDP(text, streamID: frame.streamID, epoch: e)
                    return
                }
                if text.contains("\"MuseJailbreak.getVersion\"") {
                    handleGetVersionCDP(text, streamID: frame.streamID, epoch: e)
                    return
                }
            }
            if let conn = streams[frame.streamID] {
                conn.send(content: frame.payload, completion: .contentProcessed { [weak self] err in
                    if let err = err {
                        self?.log("Error escribiendo a Chrome: \(err.localizedDescription)")
                        self?.closeStream(frame.streamID, notifyRelay: true, epoch: e)
                    }
                })
            }
        } else if frame.flags & FrameFlags.close != 0 {
            closeStream(frame.streamID, notifyRelay: false, epoch: e)
        }
    }

    // MARK: - OS-level clicks (indistinguibles de humano)

    /// Clic REAL a nivel de SO via CGEvent con kCGHIDEventTap.
    /// El sistema lo trata como hardware: la web lo ve con isTrusted=true.
    /// Convierte coordenadas de viewport (las que usa CDP) a pantalla usando
    /// la posición de la ventana de Chrome.
    /// Trae el Chrome dedicado al frente y lo activa. Sin esto, el primer
    /// clic lo consume la activación de la ventana (macOS) y el foco de
    /// teclado no llega a los inputs (verificado 2026-10-12: tras 1 clic el
    /// activeElement era BODY; tras activar, INPUT). Decisión de producto:
    /// mientras el agente trabaja, controla el ordenador.
    private func activateDedicatedChrome() {
        if chromeRealPID == 0 {
            findRealChromePID()
        }
        let pid = chromeRealPID
        guard pid > 0 else { return }
        let work = { () -> Bool in
            guard let app = NSRunningApplication(processIdentifier: pid), !app.isActive else {
                return false
            }
            app.activate(options: [])
            return true
        }
        let activated = Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
        if activated {
            usleep(150_000)
        }
    }

    private func postSystemClick(viewportX: Double, viewportY: Double, viewportH: Double) -> (ok: Bool, reason: String) {
        // 1. Permiso de Accesibilidad (imprescindible; sin él el post se ignora).
        guard AXIsProcessTrusted() else {
            log("osClick: no Accessibility permission")
            return (false, "no_accessibility_permission")
        }
        // 1b. Activar Chrome para que el clic no se pierda en la activación.
        activateDedicatedChrome()
        // 2. Localizar la ventana de Chrome en pantalla.
        guard let screenPoint = viewportToScreen(x: viewportX, y: viewportY, vh: viewportH) else {
            log("osClick: Chrome window not found")
            return (false, "no_chrome_window")
        }
        // 3. Crear y postear eventos con fuente HID (hardware real).
        guard let src = CGEventSource(stateID: .hidSystemState) else { return (false, "no_event_source") }
        let pt = CGPoint(x: screenPoint.x, y: screenPoint.y)
        // Mover (opcional pero más humano)
        if let mv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved,
                            mouseCursorPosition: pt, mouseButton: .left) {
            mv.post(tap: .cghidEventTap)
        }
        usleep(80_000) // 80ms: pausa humana antes de pulsar
        guard let dn = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown,
                               mouseCursorPosition: pt, mouseButton: .left) else { return (false, "no_down_event") }
        dn.post(tap: .cghidEventTap)
        usleep(60_000) // 60ms: pulsación
        guard let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp,
                               mouseCursorPosition: pt, mouseButton: .left) else { return (false, "no_up_event") }
        up.post(tap: .cghidEventTap)
        return (true, "ok")
    }

    /// Convierte (x,y) de viewport CDP a coordenadas de pantalla.
    /// ROBUSTO: usa CGWindowList para obtener la posición REAL de la ventana
    /// de Chrome en cada clic (funciona mueva el usuario la ventana donde la
    /// mueva). El offset del viewport se calcula del tamaño real.
    private func viewportToScreen(x: Double, y: Double, vh: Double) -> CGPoint? {
        // Usar el PID real (no el del lanzador, que es otro proceso por el fork).
        let pid = chromeRealPID != 0 ? chromeRealPID : (chromeProcess?.processIdentifier ?? 0)
        guard pid != 0 else {
            log("viewportToScreen: pid=0")
            return nil
        }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var candidates = 0
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? Int32) == pid,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let bounds = w[kCGWindowBounds as String] as? [String: Double],
                  let wx = bounds["X"], let wy = bounds["Y"],
                  let ww = bounds["Width"], let wh = bounds["Height"] else { continue }
            candidates += 1
            // Offset Y = altura ventana - altura viewport (real, no hardcodeado).
            let offY = wh - vh
            log("viewportToScreen: candidato pid=\(pid) wh=\(Int(wh)) vh=\(Int(vh)) offY=\(Int(offY))")
            // Filtro laxo: aceptar offY entre 0 y 300 (toolbar + bookmarks bar variables)
            guard offY > 0, offY < 300 else { continue }
            let sx = wx + x
            let sy = wy + offY + y
            // Seguridad: no clicar fuera de la ventana
            guard sx >= wx, sx <= wx + ww, sy >= wy, sy <= wy + wh else {
                log("viewportToScreen: punto fuera de ventana")
                return nil
            }
            return CGPoint(x: sx, y: sy)
        }
        log("viewportToScreen: \(candidates) candidatos, ninguno válido (pid=\(pid))")
        return nil
    }

    private func axPosition(of el: AXUIElement) -> CGPoint? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &v) == .success,
              let val = v else { return nil }
        // Puede venir como CGPoint directo o como AXValue
        if CFGetTypeID(val) == AXValueGetTypeID() {
            let av = val as! AXValue
            var p = CGPoint.zero
            if AXValueGetValue(av, .cgPoint, &p) { return p }
            return nil
        }
        return nil
    }

    private func axSize(of el: AXUIElement) -> CGSize? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &v) == .success,
              let val = v else { return nil }
        if CFGetTypeID(val) == AXValueGetTypeID() {
            let av = val as! AXValue
            var s = CGSize.zero
            if AXValueGetValue(av, .cgSize, &s) { return s }
        }
        return nil
    }

    private func openTCP(streamID: UInt32, epoch e: Int) {
        guard epoch == e, streams[streamID] == nil else { return }
        guard let port = NWEndpoint.Port(rawValue: Config.cdpPort) else { return }
        let conn = NWConnection(host: NWEndpoint.Host(Config.cdpHost), port: port, using: .tcp)
        streams[streamID] = conn
        conn.stateUpdateHandler = { [weak self] st in
            guard let self, self.epoch == e else { return }
            switch st {
            case .ready:
                self.tcpReceive(streamID: streamID, conn: conn, epoch: e)
            case .failed(let err):
                self.log("Stream \(streamID): TCP a Chrome falló (\(err.localizedDescription))")
                self.closeStream(streamID, notifyRelay: true, epoch: e)
            case .cancelled:
                self.streams.removeValue(forKey: streamID)
            default:
                break
            }
        }
        conn.start(queue: netQueue)
    }

    private func tcpReceive(streamID: UInt32, conn: NWConnection, epoch e: Int) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self] data, _, isComplete, error in
            guard let self, self.epoch == e else { return }
            if let data, !data.isEmpty {
                self.sendFrame(streamID: streamID, flags: FrameFlags.data,
                               payload: data, epoch: e)
            }
            if isComplete || error != nil {
                self.closeStream(streamID, notifyRelay: true, epoch: e)
                return
            }
            self.tcpReceive(streamID: streamID, conn: conn, epoch: e)
        }
    }

    private func sendFrame(streamID: UInt32, flags: UInt8, payload: Data, epoch e: Int) {
        guard epoch == e else { return }
        let data = Frame.encode(streamID: streamID, flags: flags, payload: payload)
        tunnelServer?.broadcastBinary(data)
    }

    private func closeStream(_ id: UInt32, notifyRelay: Bool, epoch e: Int) {
        if let conn = streams.removeValue(forKey: id) {
            conn.cancel()
        }
        if notifyRelay {
            sendFrame(streamID: id, flags: FrameFlags.close, payload: Data(), epoch: e)
        }
    }

    // MARK: - helpers UI

    private func setState(_ s: State) {
        DispatchQueue.main.async { [weak self] in self?.state = s }
    }

    private func setCode(_ c: String?) {
        DispatchQueue.main.async { [weak self] in self?.code = c }
    }

    private func setPeerConnected(_ v: Bool, immediate: Bool = false) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Cancelar debounce pendiente
            self.disconnectDebounceTimer?.invalidate()
            self.disconnectDebounceTimer = nil
            if v {
                // Conectado: verde inmediato
                self.peerConnected = true
            } else if immediate {
                // Desconexión deliberada (p. ej. cambio de transporte): el
                // agente debe reconectar por otra URL; mostrarlo al instante,
                // sin la ventana de gracia de las reconexiones breves.
                self.peerConnected = false
            } else {
                // Desconectado: esperar 15s por si es una reconexión breve.
                // El UI se queda verde durante la ventana (invisible para el usuario).
                self.disconnectDebounceTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
                    self?.peerConnected = false
                    self?.disconnectDebounceTimer = nil
                }
            }
        }
    }

    private func log(_ line: String) {
        let entry = "[\(Self.timeFmt.string(from: Date()))] \(line)"
        // DEBUG: también a fichero para tail -f en tiempo real
        let logPath = "/tmp/musejailbreak.log"
        if let fh = try? FileHandle(forWritingTo: URL(fileURLWithPath: logPath)) {
            fh.seekToEndOfFile()
            fh.write((entry + "\n").data(using: .utf8) ?? Data())
            try? fh.close()
        } else {
            try? (entry + "\n").write(to: URL(fileURLWithPath: logPath), atomically: true, encoding: .utf8)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.logLines.append(entry)
            if self.logLines.count > 300 {
                self.logLines.removeFirst(self.logLines.count - 300)
            }
        }
    }

    private func notifyChromeMissing() {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "No encuentro Google Chrome"
            alert.informativeText = "Muse Jailbreak necesita Google Chrome instalado en /Applications para crear su navegador dedicado. Instálalo y vuelve a encender el puente."
            alert.alertStyle = .warning
            alert.runModal()
        }
    }
}
