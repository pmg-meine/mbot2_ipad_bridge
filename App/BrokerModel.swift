import Foundation
import Combine
import Network

@MainActor
final class BrokerModel: ObservableObject {
    @Published private(set) var status = "Nicht verbunden"
    @Published private(set) var endpoint: String?
    @Published private(set) var joined = false
    private var session: BrokerSession?
    private var host = ""
    private var port: UInt16 = 0
    private var socket: NWConnection?
    private var timer: Task<Void, Never>?
    private var attempts = 0
    private var retryAt: TimeInterval?
    private var connectUntil: TimeInterval = 0
    private var pingAt: TimeInterval = 0
    private var awaitingPong = false
    private var queued = 0
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func join(_ pairing: Pairing, dispatcher: Dispatcher) {
        guard session == nil else { return }
        session = BrokerSession(pairing, dispatcher: dispatcher)
        endpoint = pairing.endpoint.absoluteString
        host = pairing.host
        port = pairing.port
        attempts = 0
        start()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
                self?.tick()
            }
        }
    }

    private func start() {
        guard let session, let port = NWEndpoint.Port(rawValue: port) else { return }
        let key = session.generation
        retryAt = nil
        status = attempts == 0 ? "Broker wird verbunden …" : "Erneuter Verbindungsversuch \(attempts) …"
        connectUntil = now + 10
        Task { [weak self, host] in
            let allowed = await Task.detached { Pairing.resolvesSafely(host) }.value
            guard let self, self.session?.generation == key else { return }
            guard allowed else { return self.lost(key) }
            self.connect(key, port: port)
        }
    }

    private func connect(_ key: UUID, port: NWEndpoint.Port) {
        let parameters = NWParameters.tls
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        options.maximumMessageSize = RPC.maximum
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
        socket = connection
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.session?.generation == key else { return }
                switch state {
                case .ready: self.ready(key)
                case .failed, .cancelled: self.lost(key)
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    private func ready(_ key: UUID) {
        // Use the advertised host for system TLS verification. Validate the
        // actual path after resolution, before sending any session material.
        guard let socket, let session, case let .hostPort(address, remotePort)? = socket.currentPath?.remoteEndpoint,
              remotePort.rawValue == port else { return finish("Broker-Adresse nicht überprüfbar.") }
        let bytes: Data
        switch address {
        case .ipv4(let ip): bytes = ip.rawValue
        case .ipv6(let ip): bytes = ip.rawValue
        default: return finish("Broker-Adresse nicht überprüfbar.")
        }
        guard Pairing.allowedAddress(Array(bytes)) else { return finish("Broker-Adresse nicht erlaubt.") }
        connectUntil = .infinity
        pingAt = now + 8
        awaitingPong = false
        do {
            try session.connected(key, now: now) { [weak self] text in self?.send(text, key: key) }
            status = "Broker verbunden · Sitzung wird geprüft …"
            read(key)
        } catch { finish("Sitzung abgelaufen. Neuen QR-Code anfordern.") }
    }

    private func read(_ key: UUID) {
        socket?.receiveMessage { [weak self] data, context, complete, error in
            Task { @MainActor [weak self] in
                guard let self, let session = self.session, key == session.generation else { return }
                guard error == nil, complete,
                      let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                        as? NWProtocolWebSocket.Metadata else { return self.lost(key) }
                if metadata.opcode == .pong { self.awaitingPong = false; return self.read(key) }
                guard metadata.opcode == .text, let data, let text = String(data: data, encoding: .utf8) else {
                    return self.lost(key)
                }
                do {
                    try session.receive(text, from: key, now: self.now)
                    self.refresh()
                    if self.session != nil { self.read(key) }
                } catch let failure as RPCError {
                    switch failure.code {
                    case -32012, -32013, -32014: self.finish("Code ungültig oder abgelaufen. Neuen QR-Code anfordern.")
                    case -32001: self.finish("Protokollversion des Brokers passt nicht.")
                    default: self.finish("Broker hat die Anfrage abgelehnt. Sitzung prüfen.")
                    }
                } catch { self.finish("Antwort des Brokers ungültig.") }
            }
        }
    }

    private func send(_ text: String?, key: UUID) {
        guard session?.generation == key, let socket else { return }
        guard queued < RPC.queueLimit else {
            Task { @MainActor in self.lost(key) }
            return
        }
        queued += 1
        let metadata = NWProtocolWebSocket.Metadata(opcode: text == nil ? .ping : .text)
        if text == nil {
            metadata.setPongHandler(.main) { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self, self.session?.generation == key else { return }
                    if error == nil { self.awaitingPong = false } else { self.lost(key) }
                }
            }
        }
        let context = NWConnection.ContentContext(identifier: UUID().uuidString, metadata: [metadata])
        socket.send(content: Data((text ?? "").utf8), contentContext: context, isComplete: true,
                    completion: .contentProcessed { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.session?.generation == key else { return }
                self.queued -= 1
                if error != nil { self.lost(key) }
            }
        })
    }

    private func tick() {
        guard let session else { return }
        if session.expired(now) { return finish("Zeitlimit erreicht. Bitte neu koppeln.") }
        if let retryAt {
            if now >= retryAt { start() }
        } else if now >= connectUntil {
            lost(session.generation)
        } else if connectUntil == .infinity && now >= pingAt {
            if awaitingPong { return lost(session.generation) }
            awaitingPong = true
            pingAt = now + 8
            send(nil, key: session.generation)
        }
    }

    private func lost(_ key: UUID) {
        guard let session, session.generation == key else { return }
        session.lost(key, now: now)
        socket?.cancel()
        socket = nil
        queued = 0
        guard session.phase == .recovering, attempts < 4 else {
            return finish("Verbindung beendet. WLAN, Zertifikat und Code prüfen.")
        }
        retryAt = now + Double(1 << attempts)
        attempts += 1
        joined = false
        status = "Broker getrennt · Sitzung wird wiederhergestellt …"
    }

    private func refresh() {
        guard let session else { return }
        switch session.phase {
        case .online:
            attempts = 0
            status = "Broker verbunden · Computer online"
            joined = true
        case .peerOffline:
            status = "Broker verbunden · Warte auf Computer …"
            joined = false
        case .leaving: status = "Sitzung wird beendet …"
        case .ended: finish("Sitzung beendet")
        default: break
        }
    }

    func leave() {
        guard let session, session.phase != .leaving else { return }
        joined = false
        session.leave(now: now)
        refresh()
    }

    private func finish(_ message: String) {
        timer?.cancel()
        session?.end()
        session = nil
        socket?.cancel()
        socket = nil
        queued = 0
        joined = false
        endpoint = nil
        retryAt = nil
        status = message
    }
}
