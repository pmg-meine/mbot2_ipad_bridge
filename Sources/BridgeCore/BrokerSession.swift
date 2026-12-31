import Foundation

/// Broker control plane. Transport generations are distinct from the logical
/// session and its retained upload ledger. Credentials only live in memory.
@MainActor
final class BrokerSession {
    enum Phase: Equatable {
        case connecting, binding, online, peerOffline, recovering, leaving, ended
    }

    private(set) var phase: Phase = .connecting
    private(set) var generation = UUID()
    private let dispatcher: Dispatcher
    let endpoint: BrokerEndpoint
    private let sessionID: String
    private var pairingToken: String?
    private var resumeToken: String?
    private var channel: UUID?
    private var pending: (id: String, method: String, deadline: TimeInterval)?
    private var lifetime = TimeInterval.infinity
    private var offlineDeadline = TimeInterval.infinity
    private var peerDeadline = TimeInterval.infinity
    private var grace: TimeInterval = 0
    private var maximum = RPC.bootstrap
    private var sender: ((String) -> Void)?

    init(_ pairing: Pairing, dispatcher: Dispatcher) {
        self.dispatcher = dispatcher
        sessionID = pairing.sessionID
        endpoint = pairing.endpoint
        pairingToken = pairing.token
    }

    func connected(_ key: UUID, via resolution: BrokerEndpoint.Resolution, peer: BrokerIP, port: UInt16,
                   now: TimeInterval, send: @escaping (String) -> Void) throws {
        guard key == generation, [.connecting, .recovering].contains(phase) else { return }
        guard !expired(now) else { throw RPCError(-32013) }
        // Check before consuming either credential, including after a reconnect.
        guard resolution.endpoint == endpoint else { throw BrokerFailure.peerMismatch }
        try resolution.verify(peer: peer, port: port)
        sender = send
        phase = .binding
        if let pairingToken {
            self.pairingToken = nil
            try request("session.join", ["versions": [RPC.version], "pairingToken": pairingToken], now)
        } else if let resumeToken {
            try request("session.resume", ["versions": [RPC.version], "role": "bridge", "resumeToken": resumeToken], now)
        } else { throw RPCError(-32014) }
    }

    private func request(_ method: String, _ params: Object, _ now: TimeInterval) throws {
        let id = UUID().uuidString
        var body = params
        body["sessionId"] = sessionID
        pending = (id, method, now + 10)
        sender?(try RPC.encode(RPC.request(id, method, body)))
    }

    func expired(_ now: TimeInterval) -> Bool {
        now >= min(lifetime, offlineDeadline, peerDeadline, pending?.deadline ?? .infinity)
    }

    func lost(_ key: UUID, now: TimeInterval) {
        guard key == generation, phase != .ended else { return }
        // An unanswered binding may have spent the one-time token.
        guard resumeToken != nil, phase != .binding, phase != .leaving, !expired(now) else { return end() }
        generation = UUID()
        sender = nil
        pending = nil
        if let channel { dispatcher.suspend(channel) }
        offlineDeadline = min(offlineDeadline, now + grace)
        phase = .recovering
    }

    func leave(now: TimeInterval) {
        guard phase == .online || phase == .peerOffline else { return end() }
        if let channel { dispatcher.close(channel) }
        channel = nil
        phase = .leaving
        try? request("session.leave", [:], now)
    }

    func end() {
        generation = UUID()
        pending = nil
        pairingToken = nil
        resumeToken = nil
        sender = nil
        if let channel { dispatcher.close(channel) }
        channel = nil
        phase = .ended
    }

    func receive(_ text: String, from key: UUID, now: TimeInterval) throws {
        guard key == generation, phase != .ended, phase != .recovering else { return }
        guard !expired(now) else { throw RPCError(-32013) }
        let message = try RPC.decode(text, limit: phase == .online ? maximum : RPC.bootstrap)
        guard message["jsonrpc"] as? String == "2.0" else { throw RPCError(-32600) }
        if let method = message["method"] as? String {
            if !method.hasPrefix("session.") {
                if phase == .online, let channel { dispatcher.receive(text, from: channel) }
                return
            }
            guard text.utf8.count <= RPC.bootstrap, message.count == 3, message["id"] == nil,
                  let p = message["params"] as? Object, p["sessionId"] as? String == sessionID,
                  phase == .online || phase == .peerOffline else { return }
            if method == "session.closed", p.count == 2,
               ["closed", "clientLeft", "expired", "graceElapsed"].contains(p["reason"] as? String ?? "") {
                end()
            } else if method == "session.participantChanged", p.count == 3, p["role"] as? String == "client" {
                switch p["state"] as? String {
                case "offline": try presence(false, now)
                case "resumed": try presence(true, now)
                case "left": end()
                default: break
                }
            }
            return
        }
        guard let call = pending, message["id"] as? String == call.id else { return }
        guard message.count == 3, text.utf8.count <= RPC.bootstrap else { throw RPCError(-32600) }
        pending = nil
        if let error = message["error"] as? Object {
            throw RPCError(try error.integer("code", -32700 ... -32001))
        }
        guard let result = message["result"] as? Object else { throw RPCError(-32600) }
        if call.method == "session.leave" {
            try result.exact()
            return end()
        }
        guard result["sessionId"] as? String == sessionID, result["version"] as? String == RPC.version else {
            throw RPCError(-32001)
        }
        let seconds = try result.integer("expiresIn", 1...86400)
        let interval = try result.integer("graceSeconds", 1...600)
        let limit = try result.integer("maxMessageBytes", RPC.bootstrap...RPC.maximum)
        lifetime = min(lifetime, now + Double(seconds))
        if call.method == "session.getStatus" {
            guard result.count == 7, result["bridge"] as? String == "online",
                  let client = result["client"] as? String, ["online", "offline"].contains(client) else { throw RPCError() }
            return try presence(client == "online", now)
        }
        try result.exact("sessionId", "version", "expiresIn", "graceSeconds", "maxMessageBytes", "resumeToken")
        let token = try result.identifier("resumeToken", token: true)
        guard token != resumeToken else { throw RPCError(-32014) }
        resumeToken = token
        offlineDeadline = .infinity
        grace = Double(interval)
        maximum = limit
        // The peer's fresh hello may precede the status reply.
        try presence(true, now)
        if call.method == "session.resume" { try request("session.getStatus", [:], now) }
    }

    private func presence(_ online: Bool, _ now: TimeInterval) throws {
        if online {
            if phase == .online { return }
            guard let sender, let id = dispatcher.open(
                origin: endpoint.address, channel: .pairedComputer(maxMessageBytes: maximum),
                resuming: channel, send: sender
            )
            else { throw RPCError(-32018) }
            channel = id
            phase = .online
            peerDeadline = .infinity
        } else {
            if let channel { dispatcher.suspend(channel) }
            peerDeadline = min(peerDeadline, now + grace)
            phase = .peerOffline
        }
    }
}
