// CyberPi sequence adapted from Coletronix/mbot2-ble (MIT, see LICENSE-Coletronix).
import Foundation

struct UploadSession {
    static let maxProgramBytes = 65_536
    enum Phase: Equatable {
        case idle, connecting, connected, preparing, sending, finishing
        case waitingForRestart, requestingRestart, settlingAfterRestart, reconnectDelay
        case enablingPrint, waitingForHeartbeat, heartbeatTimedOut, monitoring, confirmed
        case unverified, cancelled, failed(String)
    }

    enum Effect: Equatable {
        case connect(UUID)
        case close
        case write(link: UUID, id: UUID, bytes: [UInt8])
    }

    struct Deadline: Equatable {
        let id = UUID()
        let seconds: UInt64
    }

    private enum Reply: Equatable {
        case mode, script, file, none

        func matches(_ body: [UInt8]) -> Bool {
            switch self {
            case .mode: return body == [0x0D, 0, 0]
            case .script:
                guard body.count >= 6, body[0] == 0x28, body[2] == 0, body[3] == 0 else { return false }
                let length = Int(body[4]) | (Int(body[5]) << 8)
                return body.count == 6 + length
            case .file: return body.starts(with: [0x01, 0, 0x5E])
            case .none: return false
            }
        }
    }

    private struct Step {
        let label: String
        let bytes: [UInt8]
        let reply: Reply
        var countsTowardTransfer: Bool { reply == .file }
    }

    private struct Transaction {
        let id: UUID
        let step: Step
        var written = false
        var acknowledged = false
    }

    private struct Run {
        let sample: String
        let token: String

        func matches(_ line: String) -> Bool {
            let fields = line.split(separator: " ", omittingEmptySubsequences: false)
            return fields.count == 3 && fields[0] == sample && fields[1] == token
                && (Int(fields[2]) ?? 0) > 0
        }
    }

    private static let preparation = [
        Step(label: "Upload-Modus", bytes: Wire.uploadMode, reply: .mode),
        Step(label: "Konfiguration importieren", bytes: Wire.importConfig, reply: .script),
        Step(label: "REPL deaktivieren", bytes: Wire.disableREPL, reply: .script)
    ]

    private(set) var phase: Phase = .idle
    private(set) var link: UUID?
    private(set) var ready = false
    private(set) var deadline: Deadline?
    private(set) var transferred = 0
    private(set) var total = 0
    private(set) var sourceBytes = 0
    var acknowledgedBytes: Int { min(sourceBytes, max(0, transferred - 1) * Wire.blockSize) }
    // The last block can complete the staged file even if its ACK is lost.
    var committing: Bool { phase == .sending && transferred + 1 == total }
    var cancellable: Bool { phase == .preparing || (phase == .sending && !committing) }
    var restartObserved: Bool { rebootSeen }
    private var transaction: Transaction?
    private var remaining: ArraySlice<Step> = []
    private var run: Run?
    private var rebootSeen = false
    private var reconnecting = false
    private var reconnectAttempts = 0
    private var startMonitor = false

    var stepLabel: String? { transaction?.step.label }
    var sample: String? { run?.sample }
    var transactionID: UUID? { transaction?.id }
    var canUpload: Bool {
        ready && transaction == nil && [.connected, .monitoring, .confirmed, .heartbeatTimedOut, .unverified].contains(phase)
    }
    var transferComplete: Bool { total > 0 && transferred == total }

    mutating func start(monitor: Bool) -> [Effect] {
        self = UploadSession()
        startMonitor = monitor
        return open()
    }

    mutating func stop() -> [Effect] {
        self = UploadSession()
        return [.close]
    }

    mutating func connected(_ id: UUID) -> [Effect] {
        guard id == link, phase == .connecting else { return [] }
        ready = true
        if startMonitor { return enablePrint() }
        set(.connected)
        return []
    }

    mutating func cancel() -> [Effect] {
        guard cancellable else { return [] }
        self = UploadSession()
        set(.cancelled)
        return [.close]
    }

    mutating func upload(source: String) -> [Effect] {
        beginTransfer(source, diagnostic: nil)
    }

    // Only the native sample picker calls this overload.
    mutating func upload(source: String, sample: String, token: String) -> [Effect] {
        guard ["A", "B"].contains(sample) else { return [] }
        return beginTransfer(source.replacingOccurrences(of: "__BRIDGE_RUN__", with: token),
                             diagnostic: Run(sample: sample, token: token))
    }

    private mutating func beginTransfer(_ source: String, diagnostic: Run?) -> [Effect] {
        guard canUpload, source.utf8.count <= Self.maxProgramBytes else { return [] }
        sourceBytes = source.utf8.count
        let data = Wire.pad(Array(source.utf8))
        var steps = Self.preparation
        steps.append(contentsOf: Self.preparation)
        steps.append(Step(label: "Dateikopf", bytes: Wire.header(data), reply: .file))
        let blocks = Wire.blocks(data)
        for block in blocks {
            steps.append(Step(label: "Dateiblock ab Byte \(block.offset)", bytes: block.bytes, reply: .file))
        }
        steps.append(contentsOf: Self.preparation)
        remaining = steps[...]
        transferred = 0
        total = blocks.count + 1
        run = diagnostic
        reconnecting = false
        reconnectAttempts = 0
        rebootSeen = false
        set(.preparing)
        return sendNext()
    }

    mutating func written(link: UUID, id: UUID) -> [Effect] {
        guard link == self.link, id == transaction?.id else { return [] }
        transaction?.written = true
        if phase == .requestingRestart, rebootSeen { return settleAfterRestart() }
        return advanceIfComplete()
    }

    mutating func frame(_ body: [UInt8], link: UUID, receivedFor: UUID?) -> [Effect] {
        guard link == self.link else { return [] }
        if body.first == 0x08 { return rebooted() }
        guard let current = transaction, current.id == receivedFor,
              current.step.reply.matches(body) else { return [] }
        transaction?.acknowledged = true
        return advanceIfComplete()
    }

    mutating func line(_ value: String, complete: Bool, link: UUID) -> [Effect] {
        guard link == self.link, complete else { return [] }
        if value.contains("PYB: ") && value.contains("reboot") { return rebooted() }
        if phase == .waitingForHeartbeat, run?.matches(value) == true {
            reconnecting = false
            set(.confirmed)
        }
        return []
    }

    mutating func linkLost(_ id: UUID, reason: String, recoverMonitor: Bool = false) -> [Effect] {
        guard id == link else { return [] }
        if recoverMonitor, phase == .monitoring || phase == .unverified {
            reconnectAttempts = 0
            return scheduleReconnect()
        }
        if [.finishing, .waitingForRestart, .requestingRestart].contains(phase) {
            return scheduleReconnect()
        }
        if reconnecting, reconnectAttempts < 3 {
            return scheduleReconnect()
        }
        return fail(reason)
    }

    mutating func writeFailed(link: UUID, id: UUID, reason: String) -> [Effect] {
        guard link == self.link, id == transaction?.id else { return [] }
        if rebootSeen, phase == .finishing || phase == .requestingRestart { return scheduleReconnect() }
        if reconnecting, reconnectAttempts < 3 { return scheduleReconnect() }
        return fail(reason)
    }

    mutating func timedOut(_ id: UUID) -> [Effect] {
        guard id == deadline?.id else { return [] }
        switch phase {
        case .reconnectDelay:
            reconnectAttempts += 1
            return open()
        case .waitingForRestart:
            set(.requestingRestart)
            return send(Step(label: "Einmaligen Neustart auslösen", bytes: Wire.reset, reply: .none))
        case .finishing where rebootSeen, .requestingRestart where rebootSeen:
            return scheduleReconnect()
        case .settlingAfterRestart:
            return enablePrint()
        case .connecting, .enablingPrint:
            if reconnecting, reconnectAttempts < 3 { return scheduleReconnect() }
            return fail("Zeitlimit erreicht.")
        case .waitingForHeartbeat:
            set(.heartbeatTimedOut)
            reconnecting = false
            return []
        default:
            return fail("Zeitlimit erreicht. Batterieschalter und andere BLE-Verbindungen prüfen.")
        }
    }

    private mutating func set(_ phase: Phase, seconds: UInt64? = nil) {
        self.phase = phase
        deadline = seconds.map { Deadline(seconds: $0) }
    }

    private mutating func open() -> [Effect] {
        let id = UUID()
        link = id
        set(.connecting, seconds: 12)
        return [.connect(id)]
    }

    // A boot indication alone does not establish a lost BLE link. Keep the
    // existing settling interval and probe print forwarding on the same link.
    private mutating func settleAfterRestart() -> [Effect] {
        transaction = nil
        reconnecting = true
        set(.settlingAfterRestart, seconds: 2)
        return []
    }

    private mutating func enablePrint() -> [Effect] {
        set(.enablingPrint)
        return send(Step(label: "Print-Weiterleitung aktivieren", bytes: Wire.forwardPrint, reply: .script))
    }

    private mutating func scheduleReconnect() -> [Effect] {
        link = nil
        ready = false
        transaction = nil
        remaining = []
        startMonitor = true
        reconnecting = true
        set(.reconnectDelay, seconds: 2)
        return [.close]
    }

    private mutating func rebooted() -> [Effect] {
        switch phase {
        case .sending where transferred + 1 == total && transaction?.acknowledged == true:
            // A notification can contain the final ACK and boot message before Core
            // Bluetooth delivers the write callback. Keep the evidence in wire order.
            rebootSeen = true
            return []
        case .finishing:
            rebootSeen = true
            return []
        case .waitingForRestart, .requestingRestart:
            rebootSeen = true
            // The reboot notification can beat the last Core Bluetooth write callback.
            if phase == .requestingRestart, transaction?.written != true { return [] }
            return settleAfterRestart()
        default:
            return []
        }
    }

    private mutating func send(_ step: Step) -> [Effect] {
        guard let link else { return fail("Bluetooth-Verbindung fehlt.") }
        let id = UUID()
        transaction = Transaction(id: id, step: step)
        deadline = Deadline(seconds: step.reply == .none ? 6 : 5)
        return [.write(link: link, id: id, bytes: step.bytes)]
    }

    private mutating func sendNext() -> [Effect] {
        if let step = remaining.popFirst() {
            if step.countsTowardTransfer { set(.sending) }
            return send(step)
        }
        if rebootSeen { return settleAfterRestart() }
        set(.waitingForRestart, seconds: 4)
        return []
    }

    private mutating func advanceIfComplete() -> [Effect] {
        guard let current = transaction, current.written, current.acknowledged else { return [] }
        transaction = nil
        if phase == .enablingPrint {
            if run != nil {
                set(.waitingForHeartbeat, seconds: 12)
            } else if transferComplete {
                reconnecting = false
                set(.unverified)
            } else {
                reconnecting = false
                set(.monitoring)
            }
            return []
        }
        if current.step.countsTowardTransfer {
            transferred += 1
            if transferComplete { set(.finishing) }
        }
        return sendNext()
    }

    mutating func recoveryExpired() -> [Effect] {
        guard reconnecting else { return [] }
        return fail("Zeitlimit für die Wiederverbindung erreicht.")
    }

    private mutating func fail(_ reason: String) -> [Effect] {
        let label: String
        if let stepLabel {
            label = stepLabel
        } else {
            label = phase == .connecting ? "Verbindung / Benachrichtigungen" : "Bluetooth-Verbindung"
        }
        link = nil
        ready = false
        transaction = nil
        remaining = []
        set(.failed("\(label) · \(reason)"))
        return [.close]
    }
}
