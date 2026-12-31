import Foundation

/// Only fixed, localized descriptions reach the UI. Raw payloads, broker
/// messages, addresses from malformed QR codes and credentials stay out.
enum BrokerFailure: Error, Equatable {
    case invalidPairing, invalidAddress, forbiddenAddress, nonLocal, dns, peerMismatch
    case localNetwork, unreachable, refused, timeout, tls, handshake, interrupted
    case expired, incompatible, rejected, invalidReply

    var message: String {
        switch self {
        case .invalidPairing: return "Kopplungsdaten ungültig. Angaben prüfen oder einen neuen QR-Code scannen."
        case .invalidAddress: return "Broker-Adresse ungültig. ws:// oder wss://, Rechnername oder IP und Port prüfen."
        case .forbiddenAddress: return "Diese Adresse ist nicht erlaubt. Am Computer die erreichbare LAN-Adresse wählen."
        case .nonLocal: return "Unverschlüsselt nur im privaten Netz möglich. Lokale Adresse oder WSS am Computer einrichten."
        case .dns: return "Adresse nicht auflösbar. Rechnernamen und WLAN prüfen oder die LAN-IP am Computer einrichten."
        case .peerMismatch: return "Gegenstelle oder Port stimmt nicht mit der geprüften Adresse überein. Broker prüfen."
        case .localNetwork: return "Netzwerkzugriff blockiert. In Einstellungen → Datenschutz & Sicherheit → Lokales Netzwerk die App zulassen."
        case .unreachable: return "Computer nicht erreichbar. WLAN, LAN-Adresse und Firewall prüfen."
        case .refused: return "Verbindung abgelehnt. Broker starten und den LAN-Port am Computer prüfen."
        case .timeout: return "Zeitlimit erreicht. WLAN, Port und Firewall prüfen. Bei Bedarf neu koppeln."
        case .tls: return "TLS-Verbindung fehlgeschlagen. Zertifikat, Vertrauen und Rechnernamen am Computer prüfen."
        case .handshake: return "WebSocket-Verbindungsaufbau fehlgeschlagen. Dienst, Port und ws:// oder wss:// am Computer prüfen."
        case .interrupted: return "Verbindung unterbrochen. WLAN und Broker prüfen."
        case .expired: return "Kopplung ungültig oder abgelaufen. Neuen QR-Code am Computer anfordern."
        case .incompatible: return "Protokollversion passt nicht. Am Computer Version \(RPC.version) verwenden."
        case .rejected: return "Broker hat die Anfrage abgelehnt. Sitzung am Computer prüfen."
        case .invalidReply: return "Antwort des Brokers ungültig. Adresse und Dienst am Computer prüfen."
        }
    }

    static func posix(_ code: POSIXErrorCode, opening: Bool) -> BrokerFailure {
        switch code {
        case .EACCES, .EPERM: return .localNetwork
        case .ECONNREFUSED: return .refused
        case .ENETDOWN, .ENETUNREACH, .EHOSTDOWN, .EHOSTUNREACH, .ENOTCONN: return .unreachable
        case .ETIMEDOUT: return .timeout
        case .EPROTO, .EPROTOTYPE: return .handshake
        case .ECANCELED: return .interrupted
        default: return opening ? .handshake : .interrupted
        }
    }

    static func broker(_ code: Int) -> BrokerFailure {
        switch code {
        case -32012, -32013, -32014: return .expired
        case -32001: return .incompatible
        case -32015: return .timeout
        case -32600, -32700: return .invalidReply
        default: return .rejected
        }
    }
}

struct BrokerDiagnostics {
    private(set) var failure: BrokerFailure?

    // .waiting may be the only event carrying a useful cause. Keep it
    // through a later timeout, a cancelled socket and cleanup.
    mutating func record(_ cause: BrokerFailure) {
        if failure != nil && (cause == .timeout || cause == .interrupted) { return }
        failure = cause
    }

    mutating func reset() { failure = nil }
}
