import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct Pairing {
    let endpoint: BrokerEndpoint
    let sessionID: String
    let token: String
    let validity: Int

    init(_ text: String) throws {
        let p = try RPC.decode(text)
        try p.exact("type", "version", "endpoint", "sessionId", "pairingToken", "expiresIn")
        _ = try p.integer("version", 1...1)
        guard p["type"] as? String == "mbot2-pairing", let address = p["endpoint"] as? String else {
            throw BrokerFailure.invalidPairing
        }
        endpoint = try BrokerEndpoint(address)
        sessionID = try p.identifier("sessionId")
        token = try p.identifier("pairingToken", token: true)
        validity = try p.integer("expiresIn", 0...120)
        guard validity > 0 else { throw BrokerFailure.expired }
    }

    init(endpoint: String, sessionID: String, token: String, seconds: String) throws {
        guard let validity = Int(seconds) else { throw BrokerFailure.invalidPairing }
        try self.init(RPC.encode(["version": 1, "type": "mbot2-pairing", "endpoint": endpoint,
                                  "sessionId": sessionID, "pairingToken": token, "expiresIn": validity]))
    }
}

/// Keep the advertised authority verbatim for display, the WebSocket Host
/// header, TLS identity and session recovery. Never infer a scheme from a port.
struct BrokerEndpoint: Equatable {
    enum Transport: String {
        case ws, wss

        var label: String {
            switch self {
            case .ws: return "Unverschlüsselt"
            case .wss: return "Verschlüsselt mit TLS"
            }
        }
    }

    let address: String
    let transport: Transport
    let authority: String
    let host: String
    let port: UInt16
    private let literal: BrokerIP?

    // The system constructs the Host header for canonical IPv4 literals.
    // Preserve DNS names and the original spelling of IPv6 authorities.
    var hostHeader: String? { literal == nil || host.contains(":") ? authority : nil }

    init(_ address: String) throws {
        guard address.utf8.count <= 300, address.utf8.allSatisfy({ (33...126).contains($0) }),
              let prefix = address.range(of: "://"),
              let transport = Transport(rawValue: String(address[..<prefix.lowerBound])) else {
            throw BrokerFailure.invalidAddress
        }
        let authority = String(address[prefix.upperBound...])
        guard let separator = authority.lastIndex(of: ":"),
              let port = UInt16(authority[authority.index(after: separator)...]), port > 0,
              authority.hasSuffix(":\(port)") else { throw BrokerFailure.invalidAddress }
        let name = String(authority[..<separator])
        if name.hasPrefix("["), name.hasSuffix("]") {
            host = String(name.dropFirst().dropLast())
            guard host.contains(":"), let ip = BrokerIP(host) else { throw BrokerFailure.invalidAddress }
            literal = ip
        } else {
            host = name
            if !host.contains(":"), let ip = BrokerIP(host) {
                literal = ip
            } else {
                guard Self.validDNS(host) else { throw BrokerFailure.invalidAddress }
                literal = nil
            }
        }
        if let literal { try literal.validate(for: transport) }
        self.address = address
        self.authority = authority
        self.port = port
        self.transport = transport
    }

    private static func validDNS(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count > 1, !host.lowercased().hasSuffix(".localhost"),
              labels.last?.first?.isLetter == true else { return false }
        return labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
        }
    }

    /// Take a fresh snapshot for each attempt. Only pass a numeric member of
    /// this snapshot to Network.framework, avoiding a second DNS lookup.
    func resolve() throws -> Resolution {
        let answers = literal == nil ? try Self.lookup(host) : []
        return try resolve(answers: answers, broadcasts: BrokerIP.localBroadcasts())
    }

    func resolve(answers: [BrokerIP], broadcasts: Set<BrokerIP> = []) throws -> Resolution {
        let candidates = literal.map { [$0] } ?? answers
        guard let first = candidates.first else { throw BrokerFailure.dns }
        for ip in candidates {
            try ip.validate(for: transport)
            guard !broadcasts.contains(ip) else { throw BrokerFailure.forbiddenAddress }
        }
        return Resolution(endpoint: self, destination: first, approved: Set(candidates))
    }

    struct Resolution {
        let endpoint: BrokerEndpoint
        let destination: BrokerIP
        fileprivate let approved: Set<BrokerIP>

        // Give the WebSocket stack a request target without re-resolving DNS.
        // The root path is internal to the connection, never part of the QR.
        var webSocketURL: URL? {
            let bytes = destination.bytes
            let family = bytes.count == 4 ? AF_INET : AF_INET6
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let size = socklen_t(buffer.count)
            let formatted = bytes.withUnsafeBytes { raw in
                guard let address = raw.baseAddress else { return false }
                return inet_ntop(family, address, &buffer, size) != nil
            }
            guard formatted else { return nil }
            let ip = String(cString: buffer)
            let host = family == AF_INET6 ? "[\(ip)]" : ip
            return URL(string: "\(endpoint.transport.rawValue)://\(host):\(endpoint.port)/")
        }

        func verify(peer: BrokerIP, port: UInt16) throws {
            guard port == endpoint.port, approved.contains(peer) else { throw BrokerFailure.peerMismatch }
        }
    }

    private static func lookup(_ host: String) throws -> [BrokerIP] {
        var result: UnsafeMutablePointer<addrinfo>?
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_protocol = Int32(IPPROTO_TCP)
        guard getaddrinfo(host, nil, &hints, &result) == 0, let head = result else { throw BrokerFailure.dns }
        defer { freeaddrinfo(head) }
        var addresses = [BrokerIP]()
        var current = result
        while let record = current?.pointee {
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(record.ai_addr, record.ai_addrlen, &name, socklen_t(name.count),
                              nil, 0, NI_NUMERICHOST) == 0,
                  let ip = BrokerIP(String(cString: name)) else { throw BrokerFailure.forbiddenAddress }
            addresses.append(ip)
            current = record.ai_next
        }
        return addresses
    }
}

struct BrokerIP: Hashable {
    let bytes: [UInt8]

    init?(_ host: String) {
        guard !host.utf8.contains(0), !host.contains("%") else { return nil }
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let bytes = withUnsafeBytes(of: v4) { Array($0) }
            guard host == bytes.map(String.init).joined(separator: ".") else { return nil }
            self.init(bytes: bytes)
        } else if inet_pton(AF_INET6, host, &v6) == 1 {
            self.init(bytes: withUnsafeBytes(of: v6) { Array($0) })
        } else { return nil }
    }

    init?(bytes: [UInt8]) {
        guard bytes.count == 4 || bytes.count == 16 else { return nil }
        if bytes.count == 16 && bytes.prefix(10).allSatisfy({ $0 == 0 }) && bytes[10...11].allSatisfy({ $0 == 255 }) {
            self.bytes = Array(bytes.suffix(4))
        } else {
            self.bytes = bytes
        }
    }

    func validate(for transport: BrokerEndpoint.Transport) throws {
        let b = bytes
        let local: Bool
        if b.count == 4 {
            guard b[0] != 0, b[0] != 127, b[0] < 224, !(b[0] == 169 && b[1] == 254) else {
                throw BrokerFailure.forbiddenAddress
            }
            local = b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
        } else {
            guard b[0] != 0xff, !(b[0] == 0xfe && b[1] & 0xc0 == 0x80),
                  !b.prefix(12).allSatisfy({ $0 == 0 }) else { throw BrokerFailure.forbiddenAddress }
            local = b[0] & 0xfe == 0xfc
        }
        if transport == .ws && !local { throw BrokerFailure.nonLocal }
    }

    // Only interfaces with a broadcast domain have a directed broadcast address.
    static func localBroadcasts() -> Set<BrokerIP> {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }
        var result = Set<BrokerIP>()
        var current: UnsafeMutablePointer<ifaddrs>? = head
        while let entry = current?.pointee {
            current = entry.ifa_next
            guard entry.ifa_flags & UInt32(IFF_BROADCAST) != 0,
                  let address = entry.ifa_addr, address.pointee.sa_family == AF_INET,
                  let mask = entry.ifa_netmask else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let bits = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            guard bits.nonzeroBitCount < 31 else { continue }
            let broadcast = withUnsafeBytes(of: ip | ~bits) { BrokerIP(bytes: Array($0)) }
            if let broadcast { result.insert(broadcast) }
        }
        return result
    }
}
