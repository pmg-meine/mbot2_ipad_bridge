import Foundation

@MainActor
class RobotController {
    enum Event {
        case bluetooth, scanEnded, discovery(Robot), session, console([UInt8])
        case confirmation(Confirmation, Bool)
    }
    var onEvent: ((Event) -> Void)?
    func changed() {}
    enum Sample: String, CaseIterable, Identifiable {
        case a = "A"
        case b = "B"

        var id: String { rawValue }
        var title: String { "Beispiel \(rawValue)" }

        var source: String? {
            guard let url = Bundle.main.url(forResource: "Example\(rawValue)", withExtension: "py") else { return nil }
            return try? String(contentsOf: url, encoding: .utf8)
        }
    }

    struct Entry: Identifiable {
        let id = UUID()
        let timestamp = Date()
        let line: String
    }

    struct Confirmation: Identifiable {
        let id = UUID()
        let robot: Robot
        let sample: Sample?
        let token: String?
        let name: String
        let source: String
        let origin: String
        let uploadID: String?
        let simulated: Bool
    }

    private(set) var simulated = false { willSet { changed() } }
    private(set) var bluetooth: BluetoothStatus = .inactive { willSet { changed() } }
    private(set) var scanning = false { willSet { changed() } }
    private(set) var robots: [Robot] = [] { willSet { changed() } }
    private(set) var chosen: Robot? { willSet { changed() } }
    private(set) var target: Robot? { willSet { changed() } }
    private(set) var session = UploadSession() { willSet { changed() } }
    private(set) var entries: [Entry] = [] { willSet { changed() } }
    private(set) var notice: String? { willSet { changed() } }
    var sample: Sample = .a { willSet { changed() } }
    private(set) var confirmation: Confirmation? { willSet { changed() } }

    private let physical: @MainActor () -> any RobotTransport
    private var transport: any RobotTransport
    private var expiry: Task<Void, Never>?
    private var recovery: Task<Void, Never>?
    private var transportID = UUID()
    private var reader = StreamReader()
    private var logRobot: UUID?
    private var timeout: Task<Void, Never>?
    private var scanLimit: Task<Void, Never>?

    init(physical: @escaping @MainActor () -> any RobotTransport) {
        self.physical = physical
        transport = physical()
        bindTransport()
    }

    func prepare() { transport.prepare() }

    var busy: Bool {
        switch session.phase {
        case .idle, .connected, .monitoring, .confirmed, .failed, .heartbeatTimedOut, .unverified, .cancelled: return false
        default: return true
        }
    }

    var retryConnection: Bool {
        if case .failed = session.phase { return true }
        return false
    }

    var canConnect: Bool {
        bluetooth.canConnect && chosen != nil && !busy && !session.ready
    }

    var status: String {
        switch session.phase {
        case .idle: return "Getrennt"
        case .connecting: return "Verbinden und Benachrichtigungen abonnieren …"
        case .connected: return "Verbunden"
        case .preparing: return "Vorbereitung · \(session.stepLabel ?? "")"
        case .sending: return "Übertragung · \(session.stepLabel ?? "")"
        case .finishing: return "Übertragung abgeschlossen · Abschlusssequenz"
        case .waitingForRestart: return "Warte auf automatischen Neustart …"
        case .requestingRestart: return "Neustart einmalig angefordert …"
        case .settlingAfterRestart: return "Neustart erkannt. Bluetooth-Verbindung wird geprüft …"
        case .reconnectDelay:
            return session.transferComplete ? "Programm übertragen. Bluetooth wird erneut verbunden …" :
                "Derselbe Roboter wird erneut verbunden …"
        case .enablingPrint: return "Print-Weiterleitung wird aktiviert …"
        case .waitingForHeartbeat: return "Warte auf Heartbeat von Beispiel \(session.sample ?? "") …"
        case .heartbeatTimedOut: return "Zeitlimit für den ersten Heartbeat. Die Konsole bleibt verbunden."
        case .monitoring: return "Live-Monitor verbunden"
        case .confirmed: return "Ausführung von Beispiel \(session.sample ?? "") bestätigt"
        case .unverified:
            let restart = session.restartObserved ? "Neustart erkannt." : "Verbindung wiederhergestellt."
            return "Programm übertragen. " + restart + " Prüfe am Roboter, ob es läuft."
        case .cancelled: return "Upload abgebrochen. Für einen neuen Versuch erneut verbinden."
        case let .failed(reason):
            return session.transferComplete ? "Übertragen. Ausführung unbestätigt. " + reason : reason
        }
    }

    func setSimulation(_ on: Bool) {
        guard on != simulated else { return }
        disconnect()
        transport.onEvent = nil
        if on { transport = SimulatedTransport() } else { transport = physical() }
        simulated = on
        bluetooth = on ? .simulated : .inactive
        robots = []
        chosen = nil
        notice = nil
        clearLog()
        logRobot = nil
        bindTransport()
    }

    func scan() {
        guard !busy, !session.ready else { return }
        stopScan()
        confirmation = nil
        notice = nil
        robots = []
        chosen = nil
        transport.scan()
        scanLimit = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { return }
            self?.stopScan()
            guard let self, self.robots.isEmpty, self.bluetooth.canConnect else { return }
            self.notice = "Keine Roboter gefunden. Batterieschalter einschalten und erneut suchen."
        }
    }

    func stopScan() {
        scanLimit?.cancel()
        scanLimit = nil
        transport.stopScan()
    }

    func choose(_ robot: Robot) {
        guard !busy, !session.ready else { return }
        chosen = robot
    }

    func connect(monitor: Bool) {
        guard canConnect, let chosen else { return }
        stopScan()
        notice = nil
        if logRobot != chosen.id { clearLog() }
        logRobot = chosen.id
        target = chosen
        update { $0.start(monitor: monitor) }
    }

    func requestUpload() {
        guard let source = sample.source else { return }
        requestUpload(name: sample.title, source: source, origin: "Diagnose", sample: sample)
    }

    func requestUpload(name: String, source: String, origin: String, sample: Sample? = nil, uploadID: String? = nil) {
        guard session.canUpload, confirmation == nil, let target,
              source.utf8.count <= UploadSession.maxProgramBytes else { return }
        let token = sample.map { _ in UUID().uuidString.lowercased() }
        let preview = token.map { source.replacingOccurrences(of: "__BRIDGE_RUN__", with: $0) } ?? source
        let request = Confirmation(robot: target, sample: sample, token: token, name: name, source: preview,
                                   origin: origin, uploadID: uploadID, simulated: simulated)
        confirmation = request
        expiry = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { return }
            self?.answer(request.id, accept: false)
        }
    }

    func invalidatePrompt() {
        expiry?.cancel()
        expiry = nil
        confirmation = nil
    }

    func answer(_ id: UUID, accept: Bool) {
        guard let request = confirmation, request.id == id, session.canUpload,
              target?.id == request.robot.id, request.simulated == simulated else { return }
        invalidatePrompt()
        onEvent?(.confirmation(request, accept))
        guard accept else { return }
        startUpload(source: request.source, sample: request.sample, token: request.token)
    }

    func startUpload(source: String, sample: Sample? = nil, token: String? = nil) {
        notice = nil
        reader.discardPartialLine()
        if let sample, let token {
            update { $0.upload(source: source, sample: sample.rawValue, token: token) }
        } else {
            update { $0.upload(source: source) }
        }
    }

    func cancelTransfer() {
        guard session.cancellable else { return }
        update { $0.cancel() }
        target = nil
    }

    func disconnect(cancelled: Bool = false) {
        invalidatePrompt()
        stopScan()
        update { $0.stop() }
        target = nil
        notice = cancelled ? "Vorgang abgebrochen. Für einen neuen Upload erneut bestätigen." : nil
    }

    func clearLog() { entries.removeAll() }

    private func bindTransport() {
        transportID = UUID()
        let id = transportID
        transport.onEvent = { [weak self] event in
            guard let self, id == self.transportID else { return }
            self.receive(event)
        }
    }

    private func receive(_ event: TransportEvent) {
        switch event {
        case let .bluetooth(value):
            bluetooth = value
            onEvent?(.bluetooth)
        case let .scanning(value):
            let ended = scanning && !value
            scanning = value
            if ended { onEvent?(.scanEnded) }
        case let .found(robot):
            guard scanning else { return }
            if let index = robots.firstIndex(where: { $0.id == robot.id }) {
                guard robots[index] != robot else { return }
                robots[index] = robot
            } else {
                robots.append(robot)
            }
            onEvent?(.discovery(robot))
        case let .ready(link):
            update { $0.connected(link) }
        case let .lost(link, reason):
            update { $0.linkLost(link, reason: reason, recoverMonitor: bluetooth.canConnect) }
        case let .written(link, id):
            update { $0.written(link: link, id: id) }
        case let .writeFailed(link, id, reason):
            update { $0.writeFailed(link: link, id: id, reason: reason) }
        case let .bytes(link, responseTo, bytes):
            guard link == session.link else { return }
            let items = reader.feed(bytes)
            if !reader.textBytes.isEmpty { onEvent?(.console(reader.textBytes)) }
            for item in items {
                guard link == session.link else { break }
                switch item {
                case let .frame(body):
                    update { $0.frame(body, link: link, receivedFor: responseTo) }
                case let .line(line, complete):
                    if entries.count == 500 { entries.removeFirst() }
                    entries.append(Entry(line: line))
                    update { $0.line(line, complete: complete, link: link) }
                }
            }
        }
    }

    private func update(_ change: (inout UploadSession) -> [UploadSession.Effect]) {
        let previous = session
        var next = session
        let effects = change(&next)
        session = next
        let startedSettling = previous.phase != .settlingAfterRestart && next.phase == .settlingAfterRestart
        if previous.link != next.link || startedSettling { reader = StreamReader() }
        #if DEBUG
        if previous.phase != next.phase && next.transferComplete {
            switch next.phase {
            case .settlingAfterRestart: print("[mBot2] Boot detected, retaining BLE link")
            case .reconnectDelay: print("[mBot2] Falling back to BLE reconnect")
            case .enablingPrint: print("[mBot2] Enabling print forwarding")
            case .unverified, .waitingForHeartbeat: print("[mBot2] Print forwarding acknowledged")
            case .confirmed: print("[mBot2] Diagnostic heartbeat matched")
            default: break
            }
        }
        #endif
        if !previous.transferComplete && next.transferComplete { reader.discardPartialLine() }
        if previous.deadline != next.deadline {
            timeout?.cancel()
            timeout = nil
            if let deadline = next.deadline {
                timeout = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: deadline.seconds * 1_000_000_000) } catch { return }
                    self?.update { $0.timedOut(deadline.id) }
                }
            }
        }
        if (startedSettling || next.phase == .reconnectDelay) && recovery == nil {
            recovery = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 29_000_000_000) } catch { return }
                self?.update { $0.recoveryExpired() }
            }
        }
        if !busy || next.phase == .waitingForHeartbeat {
            recovery?.cancel()
            recovery = nil
        }
        if !next.ready { invalidatePrompt() }
        onEvent?(.session)
        for effect in effects {
            switch effect {
            case let .connect(link):
                if let target { transport.connect(robot: target.id, link: link) }
            case .close:
                transport.close()
            case let .write(link, id, bytes):
                transport.write(bytes, link: link, id: id)
            }
        }
    }
}
