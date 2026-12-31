import Foundation
import XCTest
@testable import BridgeCore

func fixture(_ path: String) throws -> Data {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    return try Data(contentsOf: root.appendingPathComponent("Vendor/mbot2_protocol/" + path + ".json"))
}

func scenario(_ name: String) throws -> [Object] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("examples/scenarios/" + name)) as? [Object])
}

final class ProtocolTests: XCTestCase {
    func testSharedMessagesRoundTrip() throws {
        for name in ["local", "pairing", "resume", "resume-ws", "monitor", "discovery", "upload-confirmed", "upload-unverified",
                     "upload-cancelled", "upload-interrupted", "upload-rejected", "incompatible", "termination"] {
            for step in try scenario(name) {
                guard let message = step["message"] as? Object else { continue }
                let object = try RPC.decode(RPC.encode(message))
                XCTAssertEqual(message as NSDictionary, object as NSDictionary)
            }
        }
    }

    func testStrictWireDecoder() throws {
        for bad in [#"{"a":1,"\u0061":2}"#, #"{"a":{"b":1,"b":2}}"#, #"{"a":true,}"#,
                    #"{"x":"\ud800"}"#, #"{"x":1e9999}"#, "[]", "\u{feff}{}",
                    String(repeating: "[", count: 17) + String(repeating: "]", count: 17)] {
            XCTAssertThrowsError(try RPC.decode(bad), bad)
        }
        XCTAssertThrowsError(try RPC.decode("{}", limit: 1))
        XCTAssertNil(RPC.id("r\n"))
        XCTAssertNil(RPC.id(true))
    }

    func testPairingSchemaAndAddresses() throws {
        let data = try fixture("examples/pairing")
        let pairing = try Pairing(String(decoding: data, as: UTF8.self))
        XCTAssertEqual(pairing.endpoint.host, "room1.school.example")
        XCTAssertEqual(pairing.endpoint.port, 8766)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
        let invalid = try XCTUnwrap(JSONSerialization.jsonObject(with: fixture("examples/invalid/pairing")) as? [String: Object])
        for (name, value) in invalid { XCTAssertThrowsError(try Pairing(RPC.encode(value)), name) }
        for host in ["localhost", "a.localhost", "127.1", "127.0.0.2", "0127.0.0.1", "0x7f000001",
                     "169.254.1.1", "224.1.1.1", "[::ffff:7f00:1]", "[fe80::a]", "[ff02::1]",
                     "host.example/path", "example.org?x", "user@example.org", "[abc]"] {
            object["endpoint"] = "wss://\(host):443"
            XCTAssertThrowsError(try Pairing(RPC.encode(object)), host)
        }
        for host in ["192.168.10.1", "[fd00::1]", "broker.school.example"] {
            object["endpoint"] = "wss://\(host):443"
            XCTAssertNoThrow(try Pairing(RPC.encode(object)))
        }
        object["version"] = true
        XCTAssertThrowsError(try Pairing(RPC.encode(object)))
    }

    func testPMGPagesAllowsAllPathsButOnlyTheSimulatorCanUseTheBridge() throws {
        let host = "pmg-meine.github.io"
        let site = try XCTUnwrap(Deployment("PMG", "https://pmg-meine.github.io/pmg_digital_toolbox/"))
        for address in [
            "https://pmg-meine.github.io/",
            "https://pmg-meine.github.io/pmg_digital_toolbox/previews/pr-84/",
            "https://pmg-meine.github.io:443/another-project/build/index.html?version=42"
        ] {
            XCTAssertTrue(site.contains(URL(string: address)), address)
            let simulator = URL(string: address + "#" + Deployment.route)
            XCTAssertTrue(site.permits(simulator, scheme: "https", host: host, port: 0), address)
            XCTAssertTrue(site.permits(simulator, scheme: "https", host: host, port: 443), address)
            XCTAssertFalse(site.permits(URL(string: address + "#/"), scheme: "https", host: host, port: 443))
            XCTAssertFalse(site.permits(simulator, scheme: "https", host: "other.github.io", port: 443))
        }
        for address in [
            "http://pmg-meine.github.io/", "https://pmg-meine.github.io:8443/",
            "https://pmg-meine.github.io.example.org/", "https://sub.pmg-meine.github.io/",
            "https://pmg-meine.github.io@other.github.io/", "https://user@pmg-meine.github.io/"
        ] {
            XCTAssertFalse(site.contains(URL(string: address)), address)
        }
    }

    func testTrustIncludesDeploymentAndOrigin() throws {
        let site = try XCTUnwrap(Deployment("Test", "https://school.test/toolbox/"))
        XCTAssertTrue(site.permits(site.start, scheme: "https", host: "school.test", port: 0))
        XCTAssertFalse(site.permits(site.start, scheme: "https", host: "evil.test", port: 0))
        XCTAssertFalse(site.permits(site.start, scheme: "http", host: "school.test", port: 0))
        XCTAssertFalse(site.permits(site.start, scheme: "https", host: "school.test", port: 8443))
        XCTAssertFalse(site.contains(URL(string: "https://school.test/toolbox/previews/pr-84/")))
        XCTAssertFalse(site.contains(URL(string: "https://school.test/toolbox/?redirect=elsewhere")))
        XCTAssertFalse(site.permits(site.base, scheme: "https", host: "school.test", port: 443))
        XCTAssertNil(Deployment("Test", "http://school.test/toolbox/"))
    }

    func testConsolePreservesUTF8AndLineEndingsWithinWireLimit() throws {
        var stream = ConsoleStream()
        let input = "💚\r\n" + String(repeating: "\u{0}💚", count: 1400) + "no newline"
        let bytes = Array(input.utf8)
        XCTAssertTrue(stream.append(Array(bytes.prefix(3)), limit: 4096).isEmpty)
        let chunks = stream.append(Array(bytes.dropFirst(3)), limit: 4096)
        XCTAssertEqual(chunks.compactMap { $0["text"] as? String }.joined(), input)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(try RPC.encode(["jsonrpc": "2.0", "method": "console.output", "params": chunk]).utf8.count, 4096)
        }
    }

    @MainActor
    func testJoinResumeAndPeerLossUsingSharedTrace() async throws {
        try replayResume("resume", transport: .wss)
        try replayResume("resume-ws", transport: .ws)
    }

    @MainActor
    private func replayResume(_ name: String, transport: BrokerEndpoint.Transport) throws {
        let steps = try scenario(name)
        let hellos = steps.compactMap { $0["message"] as? Object }.filter { $0["method"] as? String == "bridge.hello" }
        let calls = steps.filter { $0["to"] as? String == "broker" && $0["from"] as? String == "bridge" }
        let bindings = steps.filter { $0["from"] as? String == "broker" && $0["to"] as? String == "bridge" }
        let issued = steps.compactMap { ($0["message"] as? Object)?["result"] as? Object }
            .compactMap { $0["pairing"] as? Object }
        let pairing = try Pairing(RPC.encode(XCTUnwrap(issued.last)))
        XCTAssertEqual(pairing.endpoint.transport, transport)
        let ip = try XCTUnwrap(BrokerIP("192.168.1.23"))
        let robot = RobotController(physical: { SimulatedTransport() })
        let dispatcher = Dispatcher(robot: robot)
        let session = BrokerSession(pairing, dispatcher: dispatcher)
        var output: [String] = []
        let initial = session.generation
        for index in 0...1 {
            let key = session.generation
            let before = output.count
            let wrongPeer = try XCTUnwrap(BrokerIP("192.168.1.24"))
            let resolution = try session.endpoint.resolve(answers: [ip])
            XCTAssertEqual(session.endpoint.address, calls[index]["endpoint"] as? String)
            XCTAssertThrowsError(try session.connected(key, via: resolution, peer: wrongPeer, port: 8766, now: 10) {
                output.append($0)
            })
            // Neither join nor resume may leak a credential to a replacement
            // host or port, even when both names resolve to the same IP.
            for address in ["ws://room1.school.example:8766", "wss://192.168.1.23:8766",
                            "ws://192.168.1.23:8767", "wss://another.local:8766"] {
                let other = try BrokerEndpoint(address).resolve(answers: [ip])
                XCTAssertThrowsError(try session.connected(key, via: other, peer: ip, port: other.endpoint.port, now: 10) {
                    output.append($0)
                })
            }
            XCTAssertEqual(output.count, before)
            try session.connected(key, via: resolution, peer: ip, port: 8766, now: 10) { output.append($0) }
            let request = try RPC.decode(XCTUnwrap(output.last))
            let expected = try XCTUnwrap(calls[index]["message"] as? Object)
            XCTAssertEqual(request["method"] as? String, expected["method"] as? String)
            XCTAssertEqual(request["params"] as? NSDictionary, expected["params"] as? NSDictionary)
            var reply = try XCTUnwrap(bindings[index]["message"] as? Object)
            reply["id"] = request["id"]
            try session.receive(RPC.encode(reply), from: key, now: 11)
            XCTAssertEqual(session.phase, .online)
            XCTAssertNil(dispatcher.client)
            let hello = hellos[index]
            try session.receive(RPC.encode(hello), from: key, now: 12)
            XCTAssertEqual(dispatcher.client, "Toolbox")
            if index == 0 {
                session.lost(key, now: 13)
                XCTAssertEqual(session.phase, .recovering)
                XCTAssertTrue(session.expired(74))
                XCTAssertNil(dispatcher.client)
            }
        }
        let offline = try RPC.encode(["jsonrpc": "2.0", "method": "session.participantChanged",
                                      "params": ["sessionId": pairing.sessionID, "role": "client", "state": "offline"]])
        try session.receive(offline, from: initial, now: 13)
        XCTAssertEqual(session.phase, .online)
        try session.receive(offline, from: session.generation, now: 13)
        XCTAssertEqual(session.phase, .peerOffline)
        XCTAssertNil(dispatcher.client)
        session.leave(now: 14)
        XCTAssertNil(dispatcher.owner)
        XCTAssertEqual(try RPC.decode(XCTUnwrap(output.last))["method"] as? String, "session.leave")
    }
}
