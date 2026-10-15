import Foundation
import Network
import CryptoKit

/// Servidor WebSocket local (solo frameworks de Apple) para el modo Quick Tunnel.
/// Escucha en 127.0.0.1:PUERTO, acepta conexiones WebSocket con token auth,
/// y las puentea al protocolo del relay (los mismos mensajes que antes iban
/// por el Worker de Cloudflare).
///
/// El túnel `cloudflared` expone este puerto vía trycloudflare.com; el agente
/// remoto se conecta directamente con `?token=<pairing-token>`.
final class TunnelServer {
    private var listener: NWListener?
    private var connections: [UUID: TunnelConnection] = [:]
    private let queue = DispatchQueue(label: "musejailbreak.tunnel", qos: .userInitiated)
    /// Timer de heartbeat: ping cada 10s para mantener vivo el túnel
    /// (evita que proxies/NAT cierren la conexión por inactividad).
    private var heartbeatTimer: DispatchSourceTimer?

    /// Llamado por cada mensaje de texto recibido de un guest autenticado.
    var onMessage: ((String) -> Void)?
    /// Llamado por cada mensaje binario (frames CDP multiplexados).
    var onBinary: ((Data) -> Void)?
    /// Llamado cuando se conecta/desconecta un guest.
    var onPeerChange: ((Bool) -> Void)?

    private(set) var port: UInt16 = 0
    private(set) var token: String = ""
    /// Clave E2E de 256 bits. NUNCA viaja por la red: solo aparece en el UI
    /// de la app y en el "Copy details". El operador del túnel solo ve bytes
    /// opacos (ver E2E.md).
    private(set) var e2eKey: Data = Data()

    /// Arranca el servidor. Genera un token nuevo en cada arranque.
    /// - Returns: el puerto local donde escucha.
    func start() throws -> UInt16 {
        stop()
        token = generateToken()
        e2eKey = generateE2EKey()
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: 0)!)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleNewConnection(conn)
        }
        listener.stateUpdateHandler = { state in
            // log via BridgeEngine
        }
        listener.start(queue: queue)
        // Obtener el puerto asignado (al enlazar al puerto 0 el sistema elige uno)
        // NWListener.port devuelve el puerto enlazado una vez arrancado.
        // Como el arranque es asíncrono, esperamos brevemente.
        var tries = 0
        while listener.port == nil || listener.port?.rawValue == 0, tries < 50 {
            Thread.sleep(forTimeInterval: 0.1)
            tries += 1
        }
        if let p = listener.port {
            self.port = p.rawValue
        }
        startHeartbeat()
        return self.port
    }

    func stop() {
        stopHeartbeat()
        listener?.cancel()
        listener = nil
        for (_, c) in connections { c.close() }
        connections.removeAll()
        port = 0
    }

    /// Inicia el heartbeat: ping WebSocket cada 10s a todos los peers.
    /// Mantiene vivo el túnel a través de proxies/NAT que matan conexiones idle.
    private func startHeartbeat() {
        stopHeartbeat()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            for (_, c) in self.connections { c.sendPing() }
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func stopHeartbeat() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    /// Envía un mensaje de texto a todos los guests conectados.
    func broadcast(_ text: String) {
        for (_, c) in connections { c.send(text) }
    }

    /// Envía datos binarios a todos los guests conectados.
    func broadcastBinary(_ data: Data) {
        for (_, c) in connections { c.sendBinary(data) }
    }

    var peerConnected: Bool { !connections.isEmpty }

    private func handleNewConnection(_ nwConn: NWConnection) {
        let id = UUID()
        let conn = TunnelConnection(nwConn, id: id, token: token, e2eKey: e2eKey, queue: queue)
        conn.onAuthenticated = { [weak self] in
            self?.connections[id] = conn
            self?.onPeerChange?(true)
        }
        conn.onMessage = { [weak self] text in
            self?.onMessage?(text)
        }
        conn.onBinary = { [weak self] data in
            self?.onBinary?(data)
        }
        conn.onClose = { [weak self] in
            self?.connections.removeValue(forKey: id)
            if self?.connections.isEmpty == true {
                self?.onPeerChange?(false)
            }
        }
        nwConn.start(queue: queue)
    }

    private func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Genera la clave E2E de 256 bits. Ver E2E.md: nunca viaja por la red.
    private func generateE2EKey() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
    }

    /// La clave E2E en base64url para mostrar en el UI / "Copy details".
    var e2eKeyString: String {
        e2eKey.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Una conexión WebSocket individual (handshake HTTP + framing WS manual).
/// Todo payload WS viaja cifrado con AES-256-GCM usando la e2eKey
/// (ver E2E.md). El handshake HTTP con ?token= es solo autenticación.
private final class TunnelConnection {
    private let conn: NWConnection
    private let id: UUID
    private let expectedToken: String
    private let e2eKey: SymmetricKey
    private let queue: DispatchQueue
    private var buffer = Data()
    private var handshakeDone = false
    private var closed = false

    var onAuthenticated: (() -> Void)?
    var onMessage: ((String) -> Void)?
    var onBinary: ((Data) -> Void)?
    var onClose: (() -> Void)?

    init(_ conn: NWConnection, id: UUID, token: String, e2eKey: Data, queue: DispatchQueue) {
        self.conn = conn
        self.id = id
        self.expectedToken = token
        self.e2eKey = SymmetricKey(data: e2eKey)
        self.queue = queue
        conn.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.close() }
            if case .cancelled = state { self?.close() }
        }
        receive()
    }

    func send(_ text: String) {
        guard handshakeDone, !closed else { return }
        let payload = Data(text.utf8)
        guard let encrypted = encrypt(payload) else { return }
        sendFrame(opcode: 0x1, payload: encrypted)
    }

    func sendBinary(_ data: Data) {
        guard handshakeDone, !closed else { return }
        guard let encrypted = encrypt(data) else { return }
        sendFrame(opcode: 0x2, payload: encrypted)
    }

    /// Envía un ping WebSocket (opcode 0x9) para keepalive.
    /// No va cifrado (es un frame de control, no lleva datos).
    func sendPing() {
        guard handshakeDone, !closed else { return }
        sendFrame(opcode: 0x9, payload: Data())
    }

    /// Cifra un payload: [nonce: 12][ciphertext + tag: 16].
    /// Si falla, devuelve nil y el mensaje no se envía (fail-closed).
    private func encrypt(_ plaintext: Data) -> Data? {
        do {
            let sealed = try AES.GCM.seal(plaintext, using: e2eKey)
            var out = Data()
            out.append(contentsOf: sealed.nonce)
            out.append(sealed.ciphertext)
            out.append(sealed.tag)
            return out
        } catch {
            return nil
        }
    }

    /// Descifra un payload recibido. Si falla (clave incorrecta o
    /// manipulación), devuelve nil y el frame se descarta.
    private func decrypt(_ blob: Data) -> Data? {
        guard blob.count >= 12 + 16 else { return nil }
        let nonce = blob[..<12]
        let ciphertext = blob[12..<(blob.count - 16)]
        let tag = blob[(blob.count - 16)...]
        do {
            let sealed = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: nonce),
                ciphertext: ciphertext,
                tag: tag
            )
            return try AES.GCM.open(sealed, using: e2eKey)
        } catch {
            return nil
        }
    }

    private func sendFrame(opcode: UInt8, payload: Data) {
        var frame = Data()
        frame.append(0x80 | opcode) // FIN + opcode
        let len = payload.count
        if len < 126 {
            frame.append(UInt8(len))
        } else if len < 65536 {
            frame.append(126)
            frame.append(UInt8((len >> 8) & 0xFF))
            frame.append(UInt8(len & 0xFF))
        } else {
            frame.append(127)
            for i in (0..<8).reversed() {
                frame.append(UInt8((len >> (i * 8)) & 0xFF))
            }
        }
        frame.append(payload)
        conn.send(content: frame, completion: .contentProcessed { _ in })
    }

    func close() {
        guard !closed else { return }
        closed = true
        conn.cancel()
        onClose?()
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.processBuffer()
            }
            if isComplete || error != nil {
                self.close()
                return
            }
            if !self.closed {
                self.receive()
            }
        }
    }

    private func processBuffer() {
        if !handshakeDone {
            // Buscar el fin de los headers HTTP (\r\n\r\n)
            if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = buffer[..<range.upperBound]
                buffer.removeSubrange(..<range.upperBound)
                handleHandshake(headerData)
            }
            return
        }
        // Parsear frames WebSocket
        while buffer.count >= 2 {
            let b0 = buffer[0]
            let b1 = buffer[1]
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var payloadLen = Int(b1 & 0x7F)
            var headerLen = 2
            if payloadLen == 126 {
                guard buffer.count >= 4 else { return }
                payloadLen = Int(buffer[2]) << 8 | Int(buffer[3])
                headerLen = 4
            } else if payloadLen == 127 {
                guard buffer.count >= 10 else { return }
                payloadLen = 0
                for i in 2..<10 {
                    payloadLen = (payloadLen << 8) | Int(buffer[i])
                }
                headerLen = 10
            }
            let maskLen = masked ? 4 : 0
            guard buffer.count >= headerLen + maskLen + payloadLen else { return }
            var payload = buffer[(headerLen + maskLen)..<(headerLen + maskLen + payloadLen)]
            if masked {
                let mask = buffer[headerLen..<(headerLen + 4)]
                var unmasked = Data(count: payloadLen)
                for i in 0..<payloadLen {
                    unmasked[i] = payload[payload.startIndex + i] ^ mask[mask.startIndex + (i % 4)]
                }
                payload = unmasked[...]
            }
            buffer.removeSubrange(..<(headerLen + maskLen + payloadLen))
            // Procesar opcode
            if opcode == 0x8 { // close
                close()
                return
            } else if opcode == 0x9 { // ping → pong
                sendPong(Data(payload))
            } else if opcode == 0x1 { // text (cifrado E2E)
                if let decrypted = decrypt(Data(payload)),
                   let text = String(data: decrypted, encoding: .utf8) {
                    onMessage?(text)
                }
            } else if opcode == 0x2 { // binary (cifrado E2E)
                if let decrypted = decrypt(Data(payload)) {
                    onBinary?(decrypted)
                }
            }
            // 0xA pong se ignora
        }
    }

    private func handleHandshake(_ headerData: Data) {
        guard let header = String(data: headerData, encoding: .utf8) else {
            close(); return
        }
        let lines = header.components(separatedBy: "\r\n")
        guard let requestLine = lines.first,
              requestLine.hasPrefix("GET ") else {
            close(); return
        }
        // Extraer token del query: GET /?token=xxx HTTP/1.1
        let parts = requestLine.components(separatedBy: " ")
        guard parts.count >= 2 else { close(); return }
        let path = parts[1]
        var token: String?
        if let qIndex = path.firstIndex(of: "?") {
            let query = String(path[path.index(after: qIndex)...])
            for param in query.components(separatedBy: "&") {
                let kv = param.components(separatedBy: "=")
                if kv.count == 2, kv[0] == "token" {
                    token = kv[1]
                }
            }
        }
        // Verificar Upgrade: websocket y token
        let headers = Dictionary(uniqueKeysWithValues: lines.dropFirst().compactMap { line -> (String, String)? in
            let kv = line.components(separatedBy: ": ")
            guard kv.count >= 2 else { return nil }
            return (kv[0].lowercased(), kv[1...].joined(separator: ": "))
        })
        guard headers["upgrade"]?.lowercased() == "websocket",
              let key = headers["sec-websocket-key"],
              token == expectedToken else {
            // 401 o 400
            let resp = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            conn.send(content: Data(resp.utf8), completion: .contentProcessed { [weak self] _ in
                self?.close()
            })
            return
        }
        // Calcular Sec-WebSocket-Accept
        let magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let acceptData = Data((key + magic).utf8)
        let hash = Insecure.SHA1.hash(data: acceptData)
        let accept = Data(hash).base64EncodedString()
        let resp = "HTTP/1.1 101 Switching Protocols\r\n" +
                   "Upgrade: websocket\r\n" +
                   "Connection: Upgrade\r\n" +
                   "Sec-WebSocket-Accept: \(accept)\r\n\r\n"
        conn.send(content: Data(resp.utf8), completion: .contentProcessed { [weak self] _ in
            self?.handshakeDone = true
            self?.onAuthenticated?()
            self?.processBuffer() // por si llegó un frame pegado al handshake
        })
    }

    private func sendPong(_ payload: Data) {
        var frame = Data()
        frame.append(0x8A) // FIN + pong
        frame.append(UInt8(payload.count))
        frame.append(payload)
        conn.send(content: frame, completion: .contentProcessed { _ in })
    }
}
