import Foundation
import XCTest
@testable import BridgeCore

@MainActor
private final class Client {
    let simulator = SimulatedTransport()
    let robot: RobotController
    let bridge: Dispatcher
    var messages: [Object] = []
    var channel: UUID!
    var target = ""

    init(mode: Dispatcher.Channel = .embedded) {
        let simulator = self.simulator
        robot = RobotController(physical: { simulator })
        bridge = Dispatcher(robot: robot)
        channel = bridge.open(origin: "Test", channel: mode) { [weak self] in self?.collect($0) }
    }

    func collect(_ text: String) {
        do { messages.append(try RPC.decode(text, limit: RPC.maximum)) }
        catch { XCTFail("Invalid bridge message") }
    }

    @discardableResult
    func call(_ method: String, _ params: Object = [:], id: String = UUID().uuidString) throws -> Object {
        let start = messages.count
        bridge.receive(try RPC.encode(RPC.request(id, method, params)), from: channel)
        let message = try XCTUnwrap(messages.dropFirst(start).first)
        XCTAssertEqual(message["id"] as? String, id, method)
        if let result = message["result"] as? Object { return result }
        return try XCTUnwrap(message["error"] as? Object)
    }

    func hello(paired: Bool = false) throws {
        let local = try scenario("local")
        let request = try XCTUnwrap(local[0]["message"] as? Object)
        var params = try XCTUnwrap(request["params"] as? Object)
        if paired { params["versions"] = [RPC.version] }
        let response = try call("bridge.hello", params)
        XCTAssertEqual(response["version"] as? String, RPC.version)
        let expected = try XCTUnwrap(local[3]["message"] as? Object)
        XCTAssertEqual(try call("bridge.getCapabilities") as NSDictionary, expected["result"] as? NSDictionary)
    }

    func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        throw RPCError(-32015)
    }

    func connect() async throws {
        let scan = try call("robot.scan.start")
        XCTAssertEqual(try call("robot.scan.start")["code"] as? Int, -32018)
        try await waitFor { !robot.robots.isEmpty }
        let entry = try XCTUnwrap(messages.first { $0["method"] as? String == "robot.discovered" })
        let info = try XCTUnwrap((entry["params"] as? Object)?["robot"] as? Object)
        target = try info.identifier("robotId")
        try call("robot.scan.stop", scan)
        XCTAssertEqual(try call("robot.connect", ["robotId": "stale"])["code"] as? Int, -32005)
        try call("robot.connect", ["robotId": target])
        try await waitFor { robot.session.phase == .monitoring }
    }

    func program(_ id: String, _ source: String = "pass") -> Object {
        ["uploadId": id, "robotId": target, "language": "micropython", "name": "Klasse 7", "source": source]
    }

    func events(_ method: String) -> [Object] {
        messages.filter { $0["method"] as? String == method }.compactMap { $0["params"] as? Object }
    }

    var states: [String] { events("program.upload.status").compactMap { $0["state"] as? String } }
}

final class DispatcherTests: XCTestCase {
    @MainActor
    func testNegotiationAndInvalidRequests() async throws {
        let client = Client()
        XCTAssertEqual(try client.call("bridge.ping")["code"] as? Int, -32018)
        let message = try XCTUnwrap(scenario("incompatible")[0]["message"] as? Object)
        XCTAssertEqual(try client.call("bridge.hello", XCTUnwrap(message["params"] as? Object))["code"] as? Int, -32001)
        try client.hello()
        XCTAssertEqual(try client.call("bridge.hello")["code"] as? Int, -32018)
        XCTAssertEqual(try client.call("robot.erase")["code"] as? Int, -32601)
        XCTAssertEqual(try client.call("robot.scan.start", ["extra": true])["code"] as? Int, -32602)
        XCTAssertFalse(client.robot.scanning)
        client.bridge.receive("[]", from: client.channel)
        XCTAssertEqual((client.messages.last?["error"] as? Object)?["code"] as? Int, -32600)
        try client.call("bridge.ping", id: "duplicate")
        let count = client.messages.count
        client.bridge.receive(try RPC.encode(RPC.request("duplicate", "robot.scan.start", [:])), from: client.channel)
        XCTAssertEqual(client.messages.count, count)
        XCTAssertFalse(client.robot.scanning)
        XCTAssertNil(client.bridge.open(origin: "Other", send: { _ in }))
    }

    @MainActor
    func testPairedUploadsStartWithoutPromptAndKeepLedgerChecks() async throws {
        let client = Client(mode: .pairedComputer(maxMessageBytes: RPC.maximum))
        try client.hello(paired: true)
        try await client.connect()
        var wrong = client.program("wrong")
        wrong["robotId"] = "other"
        XCTAssertEqual(try client.call("program.upload", wrong)["code"] as? Int, -32007)
        XCTAssertTrue(client.states.isEmpty)
        let first = client.program("first", "print(42)")
        XCTAssertEqual(try client.call("program.upload", first)["state"] as? String, "awaitingConfirmation")
        XCTAssertNil(client.robot.confirmation)
        XCTAssertEqual(client.states, ["preparing"])
        XCTAssertEqual(try client.call("program.upload", first)["state"] as? String, "preparing")
        XCTAssertEqual(try client.call("program.upload", client.program("second"))["code"] as? Int, -32008)
        try await client.waitFor { client.robot.session.phase == .unverified }
        XCTAssertEqual(client.simulator.lastFile, Wire.pad(Array("print(42)".utf8)))
        XCTAssertEqual(try client.call("program.upload", first)["state"] as? String, "executionUnverified")
        XCTAssertEqual(client.states.filter { $0 == "preparing" }.count, 1)
        try client.call("program.upload", client.program("second"))
        XCTAssertNil(client.robot.confirmation)
        XCTAssertEqual(client.states.last, "preparing")
        try client.call("program.upload.cancel", ["uploadId": "second"])
        XCTAssertEqual(client.states.last, "cancelled")
        client.bridge.close(client.channel)
    }

    @MainActor
    func testDiagnosticsRestoreFreshHeartbeatsWithoutReplacingLink() async throws {
        let client = Client()
        try client.hello()
        try await client.connect()
        let robot = client.robot
        let originalLink = try XCTUnwrap(robot.session.link)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        for sample in RobotController.Sample.allCases {
            let path = root.appendingPathComponent("App/Samples/Example\(sample.rawValue).py")
            let source = try String(contentsOf: path, encoding: .utf8)
            robot.requestUpload(name: sample.title, source: source, origin: "Diagnose", sample: sample)
            let prompt = try XCTUnwrap(robot.confirmation)
            robot.answer(prompt.id, accept: true)
            try await client.waitFor { robot.session.phase == .confirmed }
            XCTAssertEqual(robot.session.link, originalLink)
            XCTAssertEqual(robot.session.sample, sample.rawValue)
            let token = try XCTUnwrap(prompt.token)
            XCTAssertTrue(robot.entries.contains { $0.line.hasPrefix("\(sample.rawValue) \(token) ") })
        }
        client.bridge.close(client.channel)
    }

    @MainActor
    func testActualDropDuringSettlingFallsBackToReconnect() async throws {
        let client = Client(mode: .pairedComputer(maxMessageBytes: RPC.maximum))
        try client.hello(paired: true)
        try await client.connect()
        let originalLink = try XCTUnwrap(client.robot.session.link)
        try client.call("program.upload", client.program("fallback"))
        try await client.waitFor { client.robot.session.phase == .settlingAfterRestart }
        client.simulator.simulateLoss()
        try await client.waitFor { client.robot.session.phase == .unverified }
        XCTAssertNotEqual(client.robot.session.link, originalLink)
        XCTAssertEqual(client.events("robot.disconnected").count, 1)
        XCTAssertEqual(client.events("robot.reconnected").count, 1)
        XCTAssertEqual(client.states.suffix(3), ["restarting", "reconnecting", "executionUnverified"])
        XCTAssertEqual(client.states.filter { $0 == "preparing" }.count, 1)
        client.bridge.close(client.channel)
    }

    @MainActor
    func testConfirmationRejectionCancellationAndResumeLedger() async throws {
        let client = Client()
        try client.hello()
        try await client.connect()
        let oversize = client.program("large", String(repeating: "ü", count: 32_769))
        XCTAssertEqual(try client.call("program.upload", oversize)["code"] as? Int, -32017)
        XCTAssertNil(client.robot.confirmation)
        let original = client.program("first", "é")
        XCTAssertEqual(try client.call("program.upload", original)["state"] as? String, "awaitingConfirmation")
        let first = try XCTUnwrap(client.robot.confirmation)
        XCTAssertEqual(first.origin, "Test")
        XCTAssertEqual(try client.call("program.upload", client.program("first", "e\u{301}"))["code"] as? Int, -32602)
        XCTAssertEqual(try client.call("program.upload", client.program("second"))["code"] as? Int, -32008)
        client.robot.answer(first.id, accept: false)
        XCTAssertEqual(client.states, ["rejected"])
        XCTAssertNil(client.simulator.lastFile)
        try client.call("program.upload", client.program("second"))
        let old = try XCTUnwrap(client.robot.confirmation)
        client.robot.answer(first.id, accept: true)
        XCTAssertEqual(client.robot.confirmation?.id, old.id)
        let staleChannel = try XCTUnwrap(client.channel)
        client.bridge.suspend(staleChannel)
        XCTAssertNil(client.robot.confirmation)
        client.robot.answer(old.id, accept: true)
        XCTAssertEqual(client.robot.session.phase, .monitoring)
        client.channel = client.bridge.open(origin: "Test", resuming: staleChannel) { [weak client] in client?.collect($0) }
        try client.hello()
        let count = client.messages.count
        client.bridge.receive(try RPC.encode(RPC.request("old", "bridge.ping", [:])), from: staleChannel)
        XCTAssertEqual(client.messages.count, count)
        XCTAssertEqual(try client.call("program.upload", original)["state"] as? String, "rejected")
        XCTAssertEqual(try client.call("program.upload", client.program("second"))["state"] as? String, "cancelled")
        try client.call("program.upload", client.program("third"))
        client.robot.answer(try XCTUnwrap(client.robot.confirmation).id, accept: true)
        let cancel = ["uploadId": "third"]
        for _ in 0..<2 {
            XCTAssertEqual(try client.call("program.upload.cancel", cancel)["state"] as? String, "cancelled")
        }
        XCTAssertEqual(client.states, ["rejected", "preparing", "cancelled"])
        XCTAssertEqual(client.robot.session.phase, .cancelled)
        XCTAssertNil(client.simulator.lastFile)
    }

    @MainActor
    func testConsecutiveSilentUploadsAndExactWireBytes() async throws {
        let client = Client()
        try client.hello()
        try await client.connect()
        let sub = try client.call("console.subscribe", ["robotId": client.target])
        let originalLink = try XCTUnwrap(client.robot.session.link)
        let source = "# __BRIDGE_RUN__\r\nprint('💚')\n" + String(repeating: "e\u{301}", count: 50)
        let transitions = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("spec/upload-transitions")) as? [String: [String]])
        for (index, value) in [source, ""].enumerated() {
            let id = "u\(index)"
            let program = client.program(id, value)
            try client.call("program.upload", program)
            let prompt = try XCTUnwrap(client.robot.confirmation)
            XCTAssertTrue(prompt.source.utf8.elementsEqual(value.utf8))
            client.robot.answer(prompt.id, accept: true)
            try await client.waitFor { client.robot.session.committing || client.robot.session.transferComplete }
            XCTAssertEqual(try client.call("program.upload.cancel", ["uploadId": id])["code"] as? Int, -32016)
            try await client.waitFor { client.robot.session.phase == .unverified }
            XCTAssertEqual(client.simulator.lastFile, Wire.pad(Array(value.utf8)))
            XCTAssertTrue(client.robot.session.restartObserved)
            XCTAssertEqual(try client.call("program.upload", program)["state"] as? String, "executionUnverified")
            XCTAssertNil(client.robot.confirmation)
            let progress = client.events("program.upload.progress").filter { $0["uploadId"] as? String == id }
                .compactMap { $0["transferredBytes"] as? Int }
            XCTAssertEqual(progress.first, 0)
            XCTAssertEqual(progress.last, value.utf8.count)
            XCTAssertEqual(progress, Array(Set(progress)).sorted())
            let states = ["awaitingConfirmation"] + client.events("program.upload.status")
                .filter { $0["uploadId"] as? String == id }.compactMap { $0["state"] as? String }
            for (from, to) in zip(states, states.dropFirst()) {
                XCTAssertTrue(transitions[from]?.contains(to) == true, "\(from) -> \(to)")
            }
        }
        XCTAssertEqual(client.robot.session.link, originalLink)
        XCTAssertTrue(client.events("robot.disconnected").isEmpty)
        XCTAssertTrue(client.events("robot.reconnecting").isEmpty)
        XCTAssertTrue(client.events("robot.reconnected").isEmpty)
        XCTAssertFalse(client.states.contains("reconnecting"))
        XCTAssertEqual(client.events("console.output").count, 2)
        XCTAssertTrue(try client.call("console.unsubscribe", sub).isEmpty)
        client.bridge.close(client.channel)
    }

    @MainActor
    func testMonitorRecoveryInvalidatesPromptAndPreservesSubscription() async throws {
        let client = Client()
        try client.hello()
        try await client.connect()
        let sub = try client.call("console.subscribe", ["robotId": client.target])
        let first = try XCTUnwrap(client.events("robot.connected").first)
        try client.call("program.upload", client.program("waiting"))
        let prompt = try XCTUnwrap(client.robot.confirmation)
        let oldLink = try XCTUnwrap(client.robot.session.link)
        client.simulator.simulateLoss()
        XCTAssertNil(client.robot.confirmation)
        client.robot.answer(prompt.id, accept: true)
        XCTAssertEqual(client.states, ["failed"])
        XCTAssertNil(client.simulator.lastFile)
        XCTAssertEqual(client.events("robot.disconnected").last?["willReconnect"] as? Bool, true)
        try await client.waitFor { client.robot.session.phase == .monitoring }
        XCTAssertEqual(client.events("robot.reconnected").first as? NSDictionary, first as NSDictionary)
        client.simulator.onEvent?(.bytes(link: oldLink, responseTo: nil, [65, 10]))
        XCTAssertTrue(client.events("console.output").isEmpty)
        let newLink = try XCTUnwrap(client.robot.session.link)
        client.simulator.onEvent?(.bytes(link: newLink, responseTo: nil, [66, 10]))
        XCTAssertEqual(client.events("console.output").first?["subscriptionId"] as? String, sub["subscriptionId"] as? String)
        try client.call("console.unsubscribe", sub)
        client.simulator.onEvent?(.bytes(link: newLink, responseTo: nil, [67, 10]))
        XCTAssertEqual(client.events("console.output").count, 1)
        try client.call("robot.disconnect", first)
        XCTAssertEqual(client.events("robot.disconnected").last?["willReconnect"] as? Bool, false)
    }

    @MainActor
    func testLinkLossAndTransportSwitch() async throws {
        let client = Client()
        try client.hello()
        try await client.connect()
        try client.call("program.upload", client.program("upload"))
        client.robot.answer(try XCTUnwrap(client.robot.confirmation).id, accept: true)
        client.simulator.simulateLoss()
        XCTAssertEqual(client.states, ["preparing", "failed"])
        XCTAssertEqual(client.events("robot.disconnected").count, 1)
        XCTAssertFalse(client.robot.session.canUpload)
        let late = client.simulator.onEvent
        client.bridge.close(client.channel)
        client.robot.setSimulation(true)
        late?(.bluetooth(.denied))
        XCTAssertEqual(client.robot.bluetooth, .simulated)
        XCTAssertTrue(client.robot.robots.isEmpty)
        XCTAssertNil(client.robot.target)
    }
}
