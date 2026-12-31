import Foundation

struct Robot: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int

    var label: String { "\(name) · \(id.uuidString.suffix(6))" }
}

enum BluetoothStatus: String {
    case inactive = "Bluetooth noch nicht angefragt"
    case waiting = "Bluetooth wird geprüft …"
    case available = "Bluetooth verfügbar"
    case restricted = "Bluetooth ist auf diesem Gerät eingeschränkt."
    case denied = "Bluetooth-Zugriff fehlt. Zugriff in den iPad-Einstellungen erlauben."
    case off = "Bluetooth ist ausgeschaltet."
    case unavailable = "Bluetooth LE ist hier nicht verfügbar."
    case simulated = "Simulation · Bluetooth aus diesem Ablauf ausgeschlossen"

    var canScan: Bool { self == .available || self == .inactive || self == .simulated }
    var canConnect: Bool { self == .available || self == .simulated }
}

enum TransportEvent {
    case bluetooth(BluetoothStatus)
    case scanning(Bool)
    case found(Robot)
    case ready(UUID)
    case lost(UUID, String)
    case written(UUID, UUID)
    case writeFailed(UUID, UUID, String)
    case bytes(link: UUID, responseTo: UUID?, [UInt8])
}

@MainActor
protocol RobotTransport: AnyObject {
    var onEvent: ((TransportEvent) -> Void)? { get set }
    func prepare()
    func scan()
    func stopScan()
    func connect(robot: UUID, link: UUID)
    func close()
    func write(_ bytes: [UInt8], link: UUID, id: UUID)
}
