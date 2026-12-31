import Foundation
import Combine
import Network
import Security

@MainActor
final class BrokerModel: ObservableObject {
    @Published private(set) var status = "Nicht verbunden"
    @Published private(set) var endpoint: BrokerEndpoint?
    @Published private(set) var diagnostics = BrokerDiagnostics()
    @Published private(set) var joined = false
    private var session: BrokerSession?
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
        endpoint = pairing.endpoint
        diagnostics.reset()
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
        guard let session else { return }
        let key = session.generation
        let endpoint = session.endpoint
        retryAt = nil
        status = attempts == 0 ? "Broker wird verbunden …" : "Erneuter Verbindungsversuch \(attempts) …"
        connectUntil = now + 10
        Task { [weak self] in
            let result = await Task.detached { Result { try endpoint.resolve() } }.value
            guard let self, self.session?.generation == key else { return }
            switch result {
            case .success(let resolution):
                self.connect(key, via: resolution)
            case .failure(let error):
                self.lost(key, cause: error as? BrokerFailure ?? .dns)
            }
        }
    }

    private func connect(_ key: UUID, via resolution: BrokerEndpoint.Resolution) {
        let endpoint = resolution.endpoint
        guard let url = resolution.webSocketURL else { return fail(.invalidAddress) }

        let parameters: NWParameters
        switch endpoint.transport {
        case .ws:
            parameters = .tcp
        case .wss:
            let tls = NWProtocolTLS.Options()
            // Verify against the original name even though we dial a checked IP.
            sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, endpoint.host)
            parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        }
        let options = NWProtocolWebSocket.Options()
        // Handle incoming Ping in read(_:) so exactly one Pong echoes the payload.
        options.autoReplyPing = false
        options.maximumMessageSize = RPC.maximum
        if let authority = endpoint.hostHeader {
            options.setAdditionalHeaders([(name: "Host", value: authority)])
        }
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        let connection = NWConnection(to: .url(url), using: parameters)
        socket = connection
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.session?.generation == key else { return }
                switch state {
                case .ready:
                    #if DEBUG
                    print("[Broker] WebSocket ready")
                    #endif
                    self.ready(key, via: resolution)
                case .waiting(let error):
                    #if DEBUG
                    self.trace("waiting", error)
                    #endif
                    self.diagnostics.record(self.cause(error))
                    self.status = "Warte auf Verbindung …"
                case .failed(let error):
                    #if DEBUG
                    self.trace("failed", error)
                    #endif
                    self.lost(key, cause: self.cause(error))
                case .cancelled: self.lost(key)
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    #if DEBUG
    // Keep pairing credentials, addresses and message bodies out of the console.
    private func trace(_ state: String, _ error: NWError) {
        switch error {
        case .posix(let code): print("[Broker] \(state) POSIX \(code.rawValue)")
        case .dns(let code): print("[Broker] \(state) DNS \(code)")
        case .tls(let code): print("[Broker] \(state) TLS \(code)")
        @unknown default: print("[Broker] \(state) unknown network error")
        }
    }
    #endif

    private func cause(_ error: NWError) -> BrokerFailure {
        if socket?.currentPath?.unsatisfiedReason == .localNetworkDenied { return .localNetwork }
        switch error {
        case .dns: return .dns
        case .tls: return .tls
        case .posix(let code): return .posix(code, opening: connectUntil.isFinite)
        @unknown default: return .interrupted
        }
    }

    private func ready(_ key: UUID, via resolution: BrokerEndpoint.Resolution) {
        guard let socket, let session, case let .hostPort(address, remotePort)? = socket.currentPath?.remoteEndpoint
        else { return fail(.peerMismatch) }
        let bytes: Data
        switch address {
        case .ipv4(let ip): bytes = ip.rawValue
        case .ipv6(let ip) where ip.interface == nil: bytes = ip.rawValue
        default: return fail(.peerMismatch)
        }
        guard let peer = BrokerIP(bytes: Array(bytes)) else { return fail(.peerMismatch) }
        do {
            try session.connected(key, via: resolution, peer: peer, port: remotePort.rawValue, now: now) { [weak self] text in
                self?.send(.text, data: Data(text.utf8), key: key)
            }
            diagnostics.reset()
            connectUntil = .infinity
            pingAt = now + 8
            awaitingPong = false
            status = "Broker verbunden · Sitzung wird geprüft …"
            read(key)
        } catch let failure as BrokerFailure { fail(failure) }
        catch { fail(.expired) }
    }

    private func read(_ key: UUID) {
        socket?.receiveMessage { [weak self] data, context, complete, error in
            Task { @MainActor [weak self] in
                guard let self, let session = self.session, key == session.generation else { return }
                if let error {
                    #if DEBUG
                    self.trace("receive", error)
                    #endif
                    return self.lost(key, cause: self.cause(error))
                }
                guard complete,
                      let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                        as? NWProtocolWebSocket.Metadata else {
                    #if DEBUG
                    print("[Broker] Incomplete message or missing WebSocket metadata")
                    #endif
                    return self.lost(key)
                }
                switch metadata.opcode {
                case .ping:
                    // The broker's Ping is independent of our outstanding Ping.
                    // Never pass control bytes through UTF-8 or the JSON-RPC session.
                    #if DEBUG
                    print("[Broker] Received Ping, sending Pong")
                    #endif
                    self.send(.pong, data: data ?? Data(), key: key)
                    return self.read(key)
                case .pong:
                    self.awaitingPong = false
                    return self.read(key)
                case .text:
                    break
                default:
                    #if DEBUG
                    print("[Broker] Closing on WebSocket opcode \(metadata.opcode)")
                    #endif
                    return self.lost(key)
                }
                guard let data, let text = String(data: data, encoding: .utf8) else {
                    return self.lost(key)
                }
                do {
                    try session.receive(text, from: key, now: self.now)
                    self.refresh()
                    if self.session != nil { self.read(key) }
                } catch let failure as RPCError {
                    self.fail(.broker(failure.code))
                } catch { self.fail(.invalidReply) }
            }
        }
    }

    private func send(_ opcode: NWProtocolWebSocket.Opcode, data: Data, key: UUID) {
        guard session?.generation == key, let socket else { return }
        guard queued < RPC.queueLimit else {
            Task { @MainActor in self.lost(key) }
            return
        }
        queued += 1
        let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
        if opcode == .ping {
            metadata.setPongHandler(.main) { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self, self.session?.generation == key else { return }
                    if let error { self.lost(key, cause: self.cause(error)) } else { self.awaitingPong = false }
                }
            }
        }
        let context = NWConnection.ContentContext(identifier: UUID().uuidString, metadata: [metadata])
        socket.send(content: data, contentContext: context, isComplete: true,
                    completion: .contentProcessed { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.session?.generation == key else { return }
                self.queued -= 1
                if let error { self.lost(key, cause: self.cause(error)) }
            }
        })
    }

    private func tick() {
        guard let session else { return }
        if session.expired(now) { return fail(.timeout) }
        if let retryAt {
            if now >= retryAt { start() }
        } else if now >= connectUntil {
            lost(session.generation, cause: .timeout)
        } else if connectUntil == .infinity && now >= pingAt {
            if awaitingPong {
                #if DEBUG
                print("[Broker] Timed out waiting for Pong")
                #endif
                return lost(session.generation, cause: .timeout)
            }
            awaitingPong = true
            pingAt = now + 8
            send(.ping, data: Data(), key: session.generation)
        }
    }

    private func lost(_ key: UUID, cause: BrokerFailure = .interrupted) {
        guard let session, session.generation == key else { return }
        diagnostics.record(cause)
        session.lost(key, now: now)
        socket?.cancel()
        socket = nil
        queued = 0
        guard session.phase == .recovering, attempts < 4 else {
            return finish("Verbindung beendet")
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

    private func fail(_ cause: BrokerFailure) {
        diagnostics.record(cause)
        finish("Verbindung beendet")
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
