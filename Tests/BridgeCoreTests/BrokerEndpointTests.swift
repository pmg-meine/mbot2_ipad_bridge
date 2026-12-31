import Foundation
import XCTest
@testable import BridgeCore

final class BrokerEndpointTests: XCTestCase {
    func testSharedEndpointCasesThroughQRAndManualEntry() throws {
        let cases = try JSONDecoder().decode([String: [String: Bool]].self, from: fixture("examples/endpoints"))
        var payload = try RPC.decode(String(decoding: fixture("examples/pairing-ws"), as: UTF8.self))
        for (role, endpoints) in cases {
            for (address, permitted) in endpoints {
                payload["endpoint"] = address
                let qr = try RPC.encode(payload)
                let manual = {
                    try Pairing(endpoint: address, sessionID: "room-7", token: "ZXhhbXBsZS1wYWlyaW5nLXRva2VuLTE", seconds: "120")
                }
                // A browser-only positive case still cannot be used by an iPad.
                if role == "bridge" && permitted {
                    let pairing = try Pairing(qr)
                    XCTAssertEqual(pairing.endpoint.address, address)
                    XCTAssertEqual(try manual().endpoint, pairing.endpoint)
                    XCTAssertEqual(pairing.endpoint.transport, address.hasPrefix("ws://") ? .ws : .wss)
                } else if role == "bridge" || permitted {
                    XCTAssertThrowsError(try Pairing(qr), address)
                    XCTAssertThrowsError(try manual(), address)
                }
            }
        }
        let secure = try BrokerEndpoint("wss://Room1.School.Example:80")
        XCTAssertEqual(secure.transport, .wss)
        XCTAssertEqual(secure.transport.label, "Verschlüsselt mit TLS")
        XCTAssertEqual(secure.hostHeader, "Room1.School.Example:80")
        XCTAssertEqual(secure.host, "Room1.School.Example")
        let plain = try BrokerEndpoint("ws://10.2.3.4:443")
        XCTAssertEqual(plain.transport, .ws)
        XCTAssertEqual(plain.transport.label, "Unverschlüsselt")
        XCTAssertNil(plain.hostHeader)
    }

    func testWebSocketURLUsesCheckedAddressAndRootPath() throws {
        let plain = try BrokerEndpoint("ws://192.168.1.101:8766")
        let direct = try plain.resolve(answers: [])
        XCTAssertEqual(direct.webSocketURL?.absoluteString, "ws://192.168.1.101:8766/")
        XCTAssertEqual(plain.address, "ws://192.168.1.101:8766")
        XCTAssertThrowsError(try BrokerEndpoint("ws://192.168.1.101:8766/"))

        let named = try BrokerEndpoint("wss://room.school.example:8766")
        let ip = try XCTUnwrap(BrokerIP("fd00::7"))
        let resolved = try named.resolve(answers: [ip])
        XCTAssertEqual(resolved.webSocketURL?.absoluteString, "wss://[fd00::7]:8766/")
        XCTAssertEqual(resolved.endpoint.hostHeader, "room.school.example:8766")
        XCTAssertEqual(resolved.endpoint.host, "room.school.example")
        XCTAssertThrowsError(try resolved.verify(peer: ip, port: 8765))
    }

    func testExpiredManualDataAndLiteralResolution() throws {
        let raw = String(decoding: try fixture("examples/pairing-ws"), as: UTF8.self)
        let pairing = try Pairing(raw)
        let endpoint = pairing.endpoint
        let resolution = try endpoint.resolve()
        XCTAssertEqual(resolution.destination, BrokerIP("192.168.1.23"))
        XCTAssertThrowsError(try Pairing(endpoint: endpoint.address, sessionID: pairing.sessionID,
                                         token: pairing.token, seconds: "0")) {
            XCTAssertEqual($0 as? BrokerFailure, .expired)
        }
    }

    func testSharedDNSAndConnectedPeerChecks() throws {
        struct Connection: Decodable {
            let endpoint: String
            let resolved: [String]?
            let peer: String
            let port: UInt16
            let allowed: Bool
        }
        let cases = try JSONDecoder().decode([Connection].self, from: fixture("examples/connections"))
        for item in cases {
            let endpoint = try BrokerEndpoint(item.endpoint)
            let answers = try (item.resolved ?? []).map { try XCTUnwrap(BrokerIP($0)) }
            let peer = try XCTUnwrap(BrokerIP(item.peer))
            let check = {
                let resolution = try endpoint.resolve(answers: answers)
                try resolution.verify(peer: peer, port: item.port)
            }
            if item.allowed { XCTAssertNoThrow(try check(), item.endpoint) }
            else { XCTAssertThrowsError(try check(), item.endpoint) }
        }
    }

    func testRejectsBroadcastAndNonLocalPlaintextOnEveryResolution() throws {
        let endpoint = try BrokerEndpoint("ws://computer.local:8766")
        let local = try XCTUnwrap(BrokerIP("10.2.3.4"))
        let broadcast = try XCTUnwrap(BrokerIP("10.2.3.255"))
        let external = try XCTUnwrap(BrokerIP("::ffff:8.8.8.8"))
        XCTAssertEqual(try endpoint.resolve(answers: [local]).destination, local)
        XCTAssertThrowsError(try endpoint.resolve(answers: [local, broadcast], broadcasts: [broadcast]))
        XCTAssertThrowsError(try endpoint.resolve(answers: [local, external])) {
            XCTAssertEqual($0 as? BrokerFailure, .nonLocal)
        }
        XCTAssertThrowsError(try endpoint.resolve(answers: [])) {
            XCTAssertEqual($0 as? BrokerFailure, .dns)
        }
        XCTAssertNil(BrokerIP("fd00::1%en0"))
        XCTAssertThrowsError(try BrokerEndpoint("wss://[::192.168.1.2]:8766"))
        XCTAssertEqual(try BrokerEndpoint("ws://[::ffff:192.168.1.23]:8766").resolve(answers: []).destination,
                       BrokerIP("192.168.1.23"))
    }

    func testSpecificErrorsSurviveTimeoutCancellationAndCleanup() {
        let cases: [(BrokerFailure, String)] = [
            (.posix(.ECONNREFUSED, opening: true), "abgelehnt"),
            (.posix(.EHOSTUNREACH, opening: true), "nicht erreichbar"),
            (.posix(.EACCES, opening: true), "Lokales Netzwerk"),
            (.posix(.ETIMEDOUT, opening: true), "Zeitlimit"),
            (.posix(.ECONNABORTED, opening: true), "WebSocket"),
            (.dns, "Rechnernamen"), (.tls, "Zertifikat"),
            (.broker(-32012), "QR-Code"), (.broker(-32013), "abgelaufen"),
            (.broker(-32001), "0.2.0"), (.invalidPairing, "Kopplungsdaten")
        ]
        for (failure, hint) in cases {
            var diagnostics = BrokerDiagnostics()
            diagnostics.record(failure)
            diagnostics.record(.timeout)
            diagnostics.record(.posix(.ECANCELED, opening: true))
            XCTAssertEqual(diagnostics.failure, failure)
            XCTAssertTrue(diagnostics.failure?.message.contains(hint) == true)
            diagnostics.reset()
            XCTAssertNil(diagnostics.failure)
        }
    }

    @MainActor
    func testRejectedBindingCannotResumeOrRevealBrokerErrorText() async throws {
        let qr = String(decoding: try fixture("examples/pairing-ws"), as: UTF8.self)
        let pairing = try Pairing(qr)
        let robot = RobotController(physical: { SimulatedTransport() })
        let dispatcher = Dispatcher(robot: robot)
        let session = BrokerSession(pairing, dispatcher: dispatcher)
        let resolution = try pairing.endpoint.resolve(answers: [])
        var outgoing = [String]()
        let key = session.generation
        try session.connected(key, via: resolution, peer: resolution.destination, port: 8766, now: 1) { outgoing.append($0) }
        let request = try RPC.decode(XCTUnwrap(outgoing.first))
        let error = try RPC.encode(["jsonrpc": "2.0", "id": try request.identifier("id"),
                                    "error": ["code": -32012, "message": qr] as Object])
        XCTAssertThrowsError(try session.receive(error, from: key, now: 2)) {
            let cause = BrokerFailure.broker(($0 as? RPCError)?.code ?? 0)
            XCTAssertEqual(cause, .expired)
            XCTAssertFalse(cause.message.contains(pairing.token))
            XCTAssertFalse(cause.message.contains(pairing.sessionID))
        }
        session.lost(key, now: 3)
        XCTAssertEqual(session.phase, .ended)
        XCTAssertNil(dispatcher.owner)
        XCTAssertEqual(outgoing.count, 1)
    }
}
