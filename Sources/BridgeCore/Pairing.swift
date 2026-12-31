import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct Pairing {
    let endpoint: URL
    let host: String
    let port: UInt16
    let sessionID: String
    let token: String
    let validity: Int

    init(_ text: String) throws {
        let p = try RPC.decode(text)
        try p.exact("type", "version", "endpoint", "sessionId", "pairingToken", "expiresIn")
        _ = try p.integer("version", 1...1)
        guard p["type"] as? String == "mbot2-pairing", let address = p["endpoint"] as? String,
              address.utf8.count <= 300, address.hasPrefix("wss://"),
              let separator = address.lastIndex(of: ":"), separator >= address.index(address.startIndex, offsetBy: 6),
              let port = UInt16(address[address.index(after: separator)...]), port > 0,
              address.hasSuffix(":\(port)"), let url = URL(string: address), url.port == Int(port) else { throw RPCError() }
        let authority = String(address[..<separator].dropFirst(6))
        if authority.hasPrefix("["), authority.hasSuffix("]") {
            host = String(authority.dropFirst().dropLast())
            guard host.contains(":"), !host.contains("."), Self.allowedIP(host) else { throw RPCError() }
        } else {
            host = authority
            guard Self.allowedIP(host) || Self.validDNS(host) else { throw RPCError() }
        }
        endpoint = url
        self.port = port
        sessionID = try p.identifier("sessionId")
        token = try p.identifier("pairingToken", token: true)
        validity = try p.integer("expiresIn", 1...120)
    }

    private static func validDNS(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count > 1, !host.lowercased().hasSuffix(".localhost"),
              let last = labels.last, last.first?.isLetter == true else { return false }
        return labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    // Resolve off the UI thread. Also check NWConnection's actual peer before
    // transmitting credentials in case the answer changes between lookups.
    static func resolvesSafely(_ host: String) -> Bool {
        if allowedIP(host) { return true }
        guard validDNS(host) else { return false }
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, nil, &result) == 0, let head = result else { return false }
        defer { freeaddrinfo(head) }
        var current = result
        while let record = current?.pointee {
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(record.ai_addr, record.ai_addrlen, &name, socklen_t(name.count),
                              nil, 0, NI_NUMERICHOST) == 0,
                  allowedIP(String(cString: name)) else { return false }
            current = record.ai_next
        }
        return true
    }

    static func allowedIP(_ host: String) -> Bool {
        guard !host.utf8.contains(0) else { return false }
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let bytes = withUnsafeBytes(of: v4) { Array($0) }
            return host == bytes.map(String.init).joined(separator: ".") && allowedAddress(bytes)
        }
        guard inet_pton(AF_INET6, host, &v6) == 1 else { return false }
        return withUnsafeBytes(of: v6) { allowedAddress(Array($0)) }
    }

    static func allowedAddress(_ b: [UInt8]) -> Bool {
        if b.count == 4 {
            return b[0] != 0 && b[0] != 127 && b[0] < 224 && !(b[0] == 169 && b[1] == 254)
        }
        guard b.count == 16, b[0] != 0xff, !(b[0] == 0xfe && b[1] & 0xc0 == 0x80) else { return false }
        if b.prefix(10).allSatisfy({ $0 == 0 }) {
            if b[10] == 255 && b[11] == 255 { return allowedAddress(Array(b.suffix(4))) }
            if b[10] == 0 && b[11] == 0 { return false }
        }
        return true
    }
}
