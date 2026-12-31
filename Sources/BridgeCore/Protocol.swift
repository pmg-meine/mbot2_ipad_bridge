import Foundation
import CoreFoundation

typealias Object = [String: Any]

struct RPCError: Error {
    let code: Int
    init(_ code: Int = -32602) { self.code = code }

    var object: Object {
        let messages = [
            -32700: "Ungültiges JSON", -32600: "Ungültige Anfrage", -32601: "Unbekannte Methode",
            -32602: "Ungültige Parameter", -32001: "Protokollversion nicht unterstützt",
            -32002: "Nicht unterstützt", -32003: "Bluetooth nicht verfügbar",
            -32004: "Bluetooth-Zugriff verweigert", -32005: "Roboter unbekannt",
            -32006: "Roboter bereits verbunden", -32007: "Roboter nicht verbunden",
            -32008: "Upload läuft bereits", -32009: "Upload abgelehnt",
            -32010: "Übertragung nicht bestätigt. Datei möglicherweise unvollständig.",
            -32011: "Upload abgebrochen", -32015: "Zeitlimit erreicht",
            -32016: "Abbruch nicht mehr sicher", -32017: "Limit überschritten",
            -32018: "Vorgang gerade nicht möglich", -32019: "Unbekannte Kennung"
        ]
        return ["code": code, "message": messages[code] ?? "Protokollfehler"]
    }
}

enum RPC {
    static let version = "0.2.0"
    static let bootstrap = 4096
    static let maximum = 1_048_576
    // Each console chunk contains at most 4,096 decoded bytes. Even when
    // every queued message is output, stay within the 64 KiB console budget.
    static let queueLimit = 16

    static func encode(_ object: Object) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]), as: UTF8.self)
    }

    static func decode(_ text: String, limit: Int = bootstrap) throws -> Object {
        guard text.utf8.count <= limit else { throw RPCError(-32017) }
        let bytes = Array(text.utf8)
        guard !bytes.starts(with: [0xef, 0xbb, 0xbf]), !bytes.contains(0) else { throw RPCError(-32700) }
        // Foundation accepts duplicate keys and trailing commas. Check the original
        // tokens before dictionary conversion, including escaped key spellings.
        var keys: [Set<String>] = []
        var previous: UInt8?
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            i += 1
            switch byte {
            case 9, 10, 13, 32: continue
            case 123, 91:
                guard keys.count < 16 else { throw RPCError(-32700) }
                keys.append([])
            case 125, 93:
                guard keys.popLast() != nil, previous != 44 else { throw RPCError(-32700) }
            case 34:
                let start = i - 1
                while i < bytes.count, bytes[i] != 34 { i += bytes[i] == 92 ? 2 : 1 }
                guard i < bytes.count else { throw RPCError(-32700) }
                i += 1
                var next = i
                while next < bytes.count && [9, 10, 13, 32].contains(bytes[next]) { next += 1 }
                if next < bytes.count, bytes[next] == 58 {
                    guard !keys.isEmpty, let key = try? JSONDecoder().decode(String.self, from: Data(bytes[start..<i])),
                          keys[keys.count - 1].insert(key).inserted else { throw RPCError(-32700) }
                }
            default: break
            }
            previous = byte
        }
        guard let value = try? JSONSerialization.jsonObject(with: Data(bytes), options: [.fragmentsAllowed]) else {
            throw RPCError(-32700)
        }
        guard let object = value as? Object else { throw RPCError(-32600) }
        return object
    }

    static func id(_ value: Any?, token: Bool = false) -> String? {
        guard let string = value as? String, (token ? 22...64 : 1...128).contains(string.utf8.count),
              string.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                  (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        return string
    }

    static func request(_ id: String, _ method: String, _ params: Object) -> Object {
        ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
    }
}

extension Dictionary where Key == String, Value == Any {
    func exact(_ keys: String...) throws {
        guard count == keys.count, keys.allSatisfy({ self[$0] != nil }) else { throw RPCError() }
    }

    func identifier(_ key: String, token: Bool = false) throws -> String {
        guard let value = RPC.id(self[key], token: token) else { throw RPCError() }
        return value
    }

    func integer(_ key: String, _ range: ClosedRange<Int>) throws -> Int {
        guard let number = self[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let value = number as? Int, range.contains(value) else { throw RPCError() }
        return value
    }

    func label(_ key: String) throws -> String {
        guard let string = self[key] as? String, (1...128).contains(string.unicodeScalars.count) else { throw RPCError() }
        return string
    }
}

struct Hello {
    let name: String
    let limit: Int

    init(_ params: Object, remote: Bool) throws {
        try params.exact("versions", "limits", "component")
        guard let versions = params["versions"] as? [String], (1...32).contains(versions.count),
              Set(versions).count == versions.count,
              versions.allSatisfy({ $0.utf8.count <= 32 &&
                  $0.range(of: #"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\z"#, options: .regularExpression) != nil }),
              let component = params["component"] as? Object, let limits = params["limits"] as? Object else { throw RPCError() }
        try component.exact("name", "version", "platform")
        name = try component.label("name")
        _ = try component.label("version")
        _ = try component.label("platform")
        try limits.exact("maxMessageBytes")
        limit = try limits.integer("maxMessageBytes", RPC.bootstrap...RPC.maximum)
        guard versions.contains(RPC.version), !remote || versions.count == 1 else { throw RPCError(-32001) }
    }
}
