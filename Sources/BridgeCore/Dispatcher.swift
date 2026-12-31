import Foundation

/// One logical owner per controller. A suspended broker keeps its ledger but
/// cannot receive or issue commands until a new generation negotiates hello.
@MainActor
final class Dispatcher {
    private unowned let robot: RobotController
    private var send: ((String) -> Void)?
    private var origin = ""
    enum Channel {
        case embedded
        case pairedComputer(maxMessageBytes: Int)
    }
    private var channel: Channel = .embedded
    private(set) var owner: UUID?
    private(set) var client: String?
    private(set) var limit = RPC.bootstrap
    private var seen = Set<String>()
    private var scan: String?
    private var discovered = Set<String>()
    private var connection: Object?
    private var connectionState = ""
    private var subscription: ConsoleStream?
    private var ledger = UploadLedger()
    private var lastProgress = -1
    private var lastStatus: [String: String] = [:]
    private var window = Date()
    private var requests = 0

    init(robot: RobotController) {
        self.robot = robot
        robot.onEvent = { [weak self] in self?.handle($0) }
    }

    func open(origin: String, channel: Channel = .embedded, resuming: UUID? = nil,
              send: @escaping (String) -> Void) -> UUID? {
        guard owner == resuming, self.send == nil else { return nil }
        self.origin = origin
        self.channel = channel
        self.send = send
        let key = UUID()
        owner = key
        robot.prepare()
        return key
    }

    func suspend(_ key: UUID) {
        guard key == owner else { return }
        send = nil
        client = nil
        limit = RPC.bootstrap
        subscription = nil
        scan = nil
        robot.stopScan()
        if ledger.active?.state.cancellable == true { cancel() }
        robot.changed()
    }

    func close(_ key: UUID) {
        guard owner == key else { return }
        suspend(key)
        owner = nil
        seen.removeAll()
        ledger = UploadLedger()
        discovered.removeAll()
        connection = nil
        robot.disconnect()
        robot.clearLog()
    }

    private var capabilities: Object {
        ["features": ["robot", "program.upload", "console", "robot.reconnect"],
         "languages": ["micropython"], "maxProgramBytes": UploadSession.maxProgramBytes]
    }

    private var status: [String: String] {
        let value = robot.bluetooth
        let permission: String
        switch value {
        case .inactive, .waiting: permission = "undetermined"
        case .denied: permission = "denied"
        case .restricted: permission = "restricted"
        default: permission = "granted"
        }
        return ["availability": value.canConnect ? "available" : "unavailable",
                "permission": permission, "bluetooth": value.canConnect ? "ready" : value == .off ? "off" : "unavailable"]
    }

    private func emit(_ object: Object) {
        guard let send, let text = try? RPC.encode(object), text.utf8.count <= limit else { return }
        send(text)
    }

    private func notify(_ method: String, _ params: Object) {
        guard client != nil else { return }
        emit(["jsonrpc": "2.0", "method": method, "params": params])
    }

    func receive(_ text: String, from key: UUID) {
        guard key == owner, send != nil else { return }
        var id: String?
        do {
            // A correlated oversize request can be refused without terminating
            // the channel. The adapter enforces the absolute ceiling.
            let request = try RPC.decode(text, limit: RPC.maximum)
            guard request["result"] == nil, request["error"] == nil else { return }
            if request["id"] == nil, request["method"] != nil { return }
            id = RPC.id(request["id"])
            guard let id, request["jsonrpc"] as? String == "2.0", let method = request["method"] as? String,
                  request.count == 4, request["params"] != nil else { throw RPCError(-32600) }
            guard !seen.contains(id) else { return }
            guard seen.count < 65_536 else { throw RPCError(-32017) }
            seen.insert(id)
            if Date().timeIntervalSince(window) >= 1 { window = Date(); requests = 0 }
            requests += 1
            guard requests <= 100, text.utf8.count <= limit else { throw RPCError(-32017) }
            guard let params = request["params"] as? Object else { throw RPCError() }
            try dispatch(method, params) { result in
                emit(["jsonrpc": "2.0", "id": id, "result": result])
            }
        } catch {
            let failure = error as? RPCError ?? RPCError(-32603)
            emit(["jsonrpc": "2.0", "id": id as Any? ?? NSNull(), "error": failure.object])
        }
    }

    private func requireReady() throws {
        if robot.bluetooth == .denied || robot.bluetooth == .restricted { throw RPCError(-32004) }
        guard robot.bluetooth.canConnect else { throw RPCError(-32003) }
    }

    private func requireTarget(_ id: String) throws {
        guard connectionState == "connected", connection?["robotId"] as? String == id,
              robot.session.ready else { throw RPCError(-32007) }
        try requireReady()
    }

    private func dispatch(_ method: String, _ p: Object, reply: (Object) -> Void) throws {
        guard client != nil || method == "bridge.hello" else { throw RPCError(-32018) }
        switch method {
        case "bridge.hello":
            guard client == nil else { throw RPCError(-32018) }
            let remoteLimit: Int?
            switch channel {
            case .embedded: remoteLimit = nil
            case .pairedComputer(let maximum): remoteLimit = maximum
            }
            let hello = try Hello(p, remote: remoteLimit != nil)
            limit = min(hello.limit, remoteLimit ?? RPC.maximum)
            client = hello.name
            lastStatus = status
            robot.changed()
            reply(["version": RPC.version, "limits": ["maxMessageBytes": limit],
                   "component": ["name": "mBot2 Bridge", "version": "0.1.0", "platform": "iPadOS"],
                   "capabilities": capabilities])
        case "bridge.ping", "bridge.getStatus", "bridge.getCapabilities":
            try p.exact()
            reply(method == "bridge.ping" ? [:] : method == "bridge.getStatus" ? status : capabilities)
        case "robot.getStatus":
            try p.exact()
            var info = connection
            info?["state"] = connectionState
            reply(["scanId": scan as Any? ?? NSNull(), "connection": info as Any? ?? NSNull()])
        case "robot.scan.start":
            try p.exact()
            try requireReady()
            guard scan == nil, connection == nil else { throw RPCError(-32018) }
            let id = UUID().uuidString
            scan = id
            discovered.removeAll()
            reply(["scanId": id])
            robot.scan()
        case "robot.scan.stop":
            try p.exact("scanId")
            guard try p.identifier("scanId") == scan else { throw RPCError(-32019) }
            reply([:])
            finishScan("stopped")
            robot.stopScan()
        case "robot.connect":
            try p.exact("robotId")
            let id = try p.identifier("robotId")
            try requireReady()
            guard connection == nil else { throw RPCError(-32006) }
            guard scan == nil else { throw RPCError(-32018) }
            guard discovered.contains(id), let target = robot.robots.first(where: { $0.id.uuidString == id }) else {
                throw RPCError(-32005)
            }
            let pair = ["robotId": id, "connectionId": UUID().uuidString]
            connection = pair
            connectionState = "connecting"
            reply(pair)
            notify("robot.connecting", pair)
            robot.choose(target)
            robot.connect(monitor: true)
        case "robot.disconnect":
            try p.exact("robotId", "connectionId")
            let id = try p.identifier("robotId")
            let link = try p.identifier("connectionId")
            guard connection?["robotId"] as? String == id, connection?["connectionId"] as? String == link else {
                throw RPCError(-32007)
            }
            guard ledger.active == nil else { throw RPCError(-32008) }
            reply([:])
            disconnect()
        case "console.subscribe":
            try p.exact("robotId")
            try requireTarget(p.identifier("robotId"))
            guard subscription == nil else { throw RPCError(-32018) }
            let stream = ConsoleStream()
            subscription = stream
            reply(["subscriptionId": stream.id])
        case "console.unsubscribe":
            try p.exact("subscriptionId")
            guard try p.identifier("subscriptionId") == subscription?.id else { throw RPCError(-32019) }
            subscription = nil
            reply([:])
        case "program.upload":
            let upload = try Upload(p)
            if let prior = ledger[upload.id] {
                guard prior.matches(upload) else { throw RPCError() }
                return reply(prior.snapshot)
            }
            guard ledger.active == nil else { throw RPCError(-32008) }
            try requireTarget(upload.robot)
            guard robot.session.canUpload, robot.confirmation == nil else { throw RPCError(-32018) }
            try ledger.reserve(upload)
            lastProgress = -1
            reply(upload.snapshot)
            guard ledger.current == upload.id else { return }
            if case .pairedComputer = channel {
                // Keep the 0.2.0 response and event order. Pairing authorizes the transfer.
                advance(.preparing)
                guard ledger.current == upload.id else { return }
                robot.startUpload(source: upload.source)
            } else {
                robot.requestUpload(name: upload.name, source: upload.source, origin: origin, uploadID: upload.id)
            }
        case "program.upload.getStatus", "program.upload.cancel":
            try p.exact("uploadId")
            guard var upload = try ledger[p.identifier("uploadId")] else { throw RPCError(-32019) }
            if method == "program.upload.cancel", upload.state != .cancelled {
                guard upload.state.cancellable else { throw RPCError(-32016) }
                upload.state = .cancelled
                reply(upload.snapshot)
                cancel()
            } else {
                reply(upload.snapshot)
            }
        default: throw RPCError(-32601)
        }
    }

    func cancel() {
        guard ledger.active?.state.cancellable == true else { return }
        robot.invalidatePrompt()
        advance(.cancelled)
        robot.cancelTransfer()
    }

    func disconnect() {
        guard ledger.active == nil else { return }
        disconnected("requested", reconnect: false)
        robot.disconnect()
    }

    private func finishScan(_ reason: String) {
        guard let scan else { return }
        self.scan = nil
        notify("robot.scan.completed", ["scanId": scan, "reason": reason])
    }

    private func disconnected(_ reason: String, reconnect: Bool) {
        guard var pair = connection else { return }
        pair["reason"] = reason
        pair["willReconnect"] = reconnect
        if !reconnect { connection = nil; subscription = nil }
        notify("robot.disconnected", pair)
    }

    private func handle(_ event: RobotController.Event) {
        guard owner != nil else { return }
        switch event {
        case .bluetooth:
            let next = status
            for field in ["permission", "bluetooth", "availability"] where next[field] != lastStatus[field] {
                if let value = next[field] { notify("bridge." + field + "Changed", [field: value]) }
            }
            lastStatus = next
            if !robot.bluetooth.canConnect { finishScan("unavailable") }
        case .scanEnded: finishScan("timeout")
        case let .discovery(found):
            guard let scan else { return }
            let id = found.id.uuidString
            var info: Object = ["robotId": id, "name": found.name.isEmpty ? "CyberPi" : String(found.name.unicodeScalars.prefix(128))]
            if (-127...20).contains(found.rssi) { info["rssi"] = found.rssi }
            notify(discovered.insert(id).inserted ? "robot.discovered" : "robot.discoveryUpdated",
                   ["scanId": scan, "robot": info])
        case let .confirmation(request, accepted):
            guard request.uploadID == ledger.current else { return }
            advance(accepted ? .preparing : .rejected)
        case .session: sessionChanged()
        case let .console(bytes):
            guard connectionState == "connected", let chunks = subscription?.append(bytes, limit: limit) else { return }
            for chunk in chunks { notify("console.output", chunk) }
        }
    }

    private func advance(_ state: Upload.State) {
        if let snapshot = ledger.advance(state) { notify("program.upload.status", snapshot) }
    }

    private func sessionChanged() {
        guard let pair = connection else { return }
        let session = robot.session
        switch session.phase {
        case .monitoring, .unverified:
            if connectionState != "connected" {
                let event = connectionState == "connecting" ? "robot.connected" : "robot.reconnected"
                connectionState = "connected"
                notify(event, pair)
            }
            if session.phase == .unverified, let state = ledger.active?.state,
               state == .restarting || state == .reconnecting {
                advance(.executionUnverified)
            }
        case .settlingAfterRestart:
            subscription?.resetPartial()
        case .sending, .finishing:
            guard let upload = ledger.active else { return }
            if upload.state == .preparing { advance(.transferring) }
            if session.acknowledgedBytes > lastProgress {
                lastProgress = session.acknowledgedBytes
                notify("program.upload.progress", ["uploadId": upload.id, "totalBytes": session.sourceBytes,
                                                    "transferredBytes": lastProgress])
            }
            if session.committing { advance(.finalizing) }
            if session.transferComplete && upload.state == .finalizing {
                advance(.transferCompleted)
                advance(.restarting)
            }
        case .reconnectDelay:
            guard connectionState != "reconnecting" else { return }
            let restarting = ledger.active?.state == .restarting
            if ledger.active?.state == .awaitingConfirmation { advance(.failed) }
            subscription?.resetPartial()
            connectionState = "reconnecting"
            disconnected(restarting ? "restart" : "lost", reconnect: true)
            if restarting { advance(.reconnecting) }
            notify("robot.reconnecting", pair)
        case .failed(let reason):
            if let state = ledger.active?.state {
                advance([.transferCompleted, .restarting, .reconnecting].contains(state) ? .executionUnverified : .failed)
            }
            if connectionState == "connected" {
                disconnected(robot.bluetooth.canConnect ? "lost" : "unavailable", reconnect: false)
            } else {
                var failure = pair
                failure["error"] = RPCError(reason.contains("Zeitlimit") ? -32015 : -32007).object
                connection = nil
                subscription = nil
                notify("robot.connectionFailed", failure)
            }
        case .cancelled: disconnected("requested", reconnect: false)
        default: break
        }
    }
}
