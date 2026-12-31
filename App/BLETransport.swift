import CoreBluetooth
import Foundation

// Core Bluetooth delivers all delegate calls on the main queue.
@MainActor
final class BLETransport: NSObject, RobotTransport, CBCentralManagerDelegate, CBPeripheralDelegate {
    private static let service = CBUUID(string: "FFE1")
    private static let writeUUID = CBUUID(string: "FFE3")
    private static let notifyUUID = CBUUID(string: "FFE2")

    private struct Connection {
        let peripheral: CBPeripheral
        let link: UUID
    }

    private struct PendingWrite {
        let id: UUID
        let data: [UInt8]
        var offset = 0
        var sentLength = 0
    }

    var onEvent: ((TransportEvent) -> Void)?
    private var central: CBCentralManager?
    private var found: [UUID: CBPeripheral] = [:]
    private var scanRequested = false
    private var active: Connection?
    private var closing: CBPeripheral?
    private var waiting: Connection?
    private var sink: CBCharacteristic?
    private var source: CBCharacteristic?
    private var writeType = CBCharacteristicWriteType.withResponse
    private var subscribed = false
    private var safeWrites = false
    private var pending: PendingWrite?
    private var responseID: UUID?

    func prepare() {
        if central == nil {
            onEvent?(.bluetooth(.waiting))
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    func scan() {
        scanRequested = true
        if let central {
            updateBluetooth(central)
        } else {
            prepare()
        }
    }

    func stopScan() {
        scanRequested = false
        central?.stopScan()
        onEvent?(.scanning(false))
    }

    func connect(robot: UUID, link: UUID) {
        guard let central, central.state == .poweredOn, let peripheral = found[robot] else {
            onEvent?(.lost(link, "Roboter nicht verfügbar. Bluetooth und Suche prüfen."))
            return
        }
        let connection = Connection(peripheral: peripheral, link: link)
        if closing != nil {
            waiting = connection
        } else if active == nil {
            open(connection, using: central)
        } else {
            onEvent?(.lost(link, "Eine Verbindung ist bereits aktiv."))
        }
    }

    private func open(_ connection: Connection, using central: CBCentralManager) {
        #if DEBUG
        print("[mBot2] Opening BLE connection")
        #endif
        active = connection
        connection.peripheral.delegate = self
        central.connect(connection.peripheral)
    }

    func close() {
        waiting = nil
        guard let active else { return }
        let peripheral = active.peripheral
        clearActive()
        if let central, central.state == .poweredOn {
            closing = peripheral
            #if DEBUG
            print("[mBot2] App requested BLE disconnect")
            #endif
            central.cancelPeripheralConnection(peripheral)
        }
    }

    private func clearActive() {
        active?.peripheral.delegate = nil
        active = nil
        sink = nil
        source = nil
        subscribed = false
        pending = nil
        responseID = nil
        safeWrites = false
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        updateBluetooth(central)
    }

    private func updateBluetooth(_ central: CBCentralManager) {
        let status: BluetoothStatus
        switch central.state {
        case .poweredOn: status = .available
        case .poweredOff: status = .off
        case .unauthorized: status = CBManager.authorization == .restricted ? .restricted : .denied
        case .unsupported: status = .unavailable
        case .resetting, .unknown: status = .waiting
        @unknown default: status = .unavailable
        }
        onEvent?(.bluetooth(status))
        if central.state == .poweredOn {
            if scanRequested, !central.isScanning {
                found.removeAll(keepingCapacity: true)
                central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
                onEvent?(.scanning(true))
            }
        } else if central.state != .unknown {
            stopScan()
            let link = active?.link ?? waiting?.link
            clearActive()
            closing = nil
            waiting = nil
            if let link { onEvent?(.lost(link, status.rawValue)) }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard scanRequested else { return }
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]
        guard name?.lowercased().hasPrefix("makeblock") == true || services?.contains(Self.service) == true else { return }
        found[peripheral.identifier] = peripheral
        onEvent?(.found(Robot(id: peripheral.identifier, name: name ?? "Unbenannt", rssi: RSSI.intValue)))
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard active?.peripheral === peripheral else { return }
        peripheral.discoverServices([Self.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        ended(peripheral, central: central, reason: error?.localizedDescription ?? "Verbindung fehlgeschlagen.")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        #if DEBUG
        print(closing === peripheral ? "[mBot2] App disconnect completed" : "[mBot2] BLE disconnected without app request")
        #endif
        ended(peripheral, central: central, reason: error?.localizedDescription ?? "Roboter wurde getrennt.")
    }

    private func ended(_ peripheral: CBPeripheral, central: CBCentralManager, reason: String) {
        if closing === peripheral {
            closing = nil
            if let waiting {
                self.waiting = nil
                open(waiting, using: central)
            }
        } else if let active, active.peripheral === peripheral {
            clearActive()
            onEvent?(.lost(active.link, reason))
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard active?.peripheral === peripheral else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == Self.service }) else {
            incompatible("Dienst FFE1 fehlt.", error: error)
            return
        }
        peripheral.discoverCharacteristics([Self.writeUUID, Self.notifyUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard active?.peripheral === peripheral, service.uuid == Self.service else { return }
        guard error == nil,
              let sink = service.characteristics?.first(where: { $0.uuid == Self.writeUUID }),
              let source = service.characteristics?.first(where: { $0.uuid == Self.notifyUUID }),
              source.properties.contains(.notify) || source.properties.contains(.indicate) else {
            incompatible("FFE3 oder FFE2 fehlt bzw. unterstützt keine Benachrichtigungen.", error: error)
            return
        }
        if sink.properties.contains(.write) {
            writeType = .withResponse
        } else if sink.properties.contains(.writeWithoutResponse) {
            writeType = .withoutResponse
        } else {
            incompatible("FFE3 kann nicht beschrieben werden.", error: nil)
            return
        }
        self.sink = sink
        self.source = source
        peripheral.setNotifyValue(true, for: source)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard let active, active.peripheral === peripheral, source === characteristic else { return }
        guard error == nil, characteristic.isNotifying else {
            incompatible("Benachrichtigungen konnten nicht abonniert werden.", error: error)
            return
        }
        guard !subscribed else { return }
        subscribed = true
        onEvent?(.ready(active.link))
    }

    private func incompatible(_ message: String, error: Error?) {
        guard let active else { return }
        close()
        onEvent?(.lost(active.link, error?.localizedDescription ?? "Inkompatibles Gerät. \(message)"))
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let active, active.peripheral === peripheral, subscribed, source === characteristic else { return }
        if let error {
            let link = active.link
            close()
            onEvent?(.lost(link, error.localizedDescription))
        } else if let data = characteristic.value {
            onEvent?(.bytes(link: active.link, responseTo: responseID, Array(data)))
        }
    }

    func write(_ bytes: [UInt8], link: UUID, id: UUID) {
        guard let active, active.link == link, subscribed, sink != nil, pending == nil else {
            onEvent?(.writeFailed(link, id, "BLE-Schreibkanal nicht bereit."))
            return
        }
        responseID = nil
        pending = PendingWrite(id: id, data: bytes)
        pump(active)
    }

    private func pump(_ connection: Connection) {
        guard let sink else { return }
        let peripheral = connection.peripheral
        let maximum = peripheral.maximumWriteValueLength(for: writeType)
        let limit = min(safeWrites || writeType == .withoutResponse ? 20 : 64, maximum > 0 ? maximum : 20)

        while var job = pending {
            if job.offset == job.data.count {
                pending = nil
                onEvent?(.written(connection.link, job.id))
                return
            }
            if writeType == .withoutResponse, !peripheral.canSendWriteWithoutResponse { return }
            let end = min(job.offset + limit, job.data.count)
            let piece = Data(job.data[job.offset..<end])
            job.sentLength = piece.count
            if end == job.data.count { responseID = job.id }
            pending = job
            peripheral.writeValue(piece, for: sink, type: writeType)
            if writeType == .withResponse { return }
            pending?.offset = end
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard let active, active.peripheral === peripheral, writeType == .withoutResponse else { return }
        pump(active)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let active, active.peripheral === peripheral, sink === characteristic, writeType == .withResponse,
              let job = pending else { return }
        if let error {
            let attError = error as NSError
            if job.offset == 0, job.sentLength > 20, attError.domain == CBATTErrorDomain,
               attError.code == CBATTError.Code.invalidAttributeValueLength.rawValue {
                // A rejected first fragment delivered no prefix. Retrying other failures
                // could duplicate an accepted frame or append to a partial one.
                safeWrites = true
                responseID = nil
                pump(active)
            } else {
                pending = nil
                responseID = nil
                onEvent?(.writeFailed(active.link, job.id, error.localizedDescription))
            }
        } else {
            pending?.offset += job.sentLength
            pump(active)
        }
    }
}
