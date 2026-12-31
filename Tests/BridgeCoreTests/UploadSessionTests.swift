import Foundation
import XCTest
@testable import BridgeCore

final class UploadSessionTests: XCTestCase {
    private let source = "RUN = \"__BRIDGE_RUN__\"\n"
    private let scriptAck: [UInt8] = [0x28, 4, 0, 0, 0, 0]
    private let fileAck: [UInt8] = [1, 0, 0x5E, 0]

    func testWaitsForWriteAndProtocolAckInEitherOrder() throws {
        var session = UploadSession()
        let link = try begin(&session)
        let ping = try XCTUnwrap(session.upload(source: source, sample: "A", token: "one").first)
        guard case let .write(_, pingID, bytes) = ping else { return XCTFail("Expected upload-mode write") }
        XCTAssertEqual(bytes, Wire.uploadMode)
        XCTAssertEqual(session.written(link: link, id: pingID), [])
        XCTAssertEqual(session.transactionID, pingID)
        XCTAssertEqual(session.frame(scriptAck, link: link, receivedFor: pingID), [])
        let effects = session.frame([0x0D, 0, 0], link: link, receivedFor: pingID)

        guard case let .write(_, importID, importBytes)? = effects.first else { return XCTFail("Expected import") }
        XCTAssertEqual(importBytes, Wire.importConfig)
        XCTAssertEqual(session.frame(scriptAck, link: link, receivedFor: pingID), [])
        XCTAssertEqual(session.frame(scriptAck, link: UUID(), receivedFor: importID), [])
        XCTAssertEqual(session.frame(scriptAck, link: link, receivedFor: importID), [])
        XCTAssertEqual(session.transactionID, importID)
        XCTAssertNotEqual(session.written(link: link, id: importID), [])
    }

    func testTimeoutAndInterruptedTransferRequireExplicitRetry() throws {
        var session = UploadSession()
        let link = try begin(&session)
        _ = session.upload(source: source, sample: "A", token: "one")
        try drive(&session, link: link, steps: 7)
        XCTAssertEqual(session.transferred, 1)
        XCTAssertEqual(session.linkLost(link, reason: "out of range"), [.close])
        guard case let .failed(failure) = session.phase else { return XCTFail("Expected failure") }
        XCTAssertTrue(failure.contains("Dateiblock ab Byte 0"))
        XCTAssertFalse(session.canUpload)

        let newLink = try begin(&session)
        _ = session.upload(source: source, sample: "A", token: "two")
        XCTAssertEqual(session.timedOut(UUID()), [])
        let expiry = try XCTUnwrap(session.deadline?.id)
        XCTAssertEqual(session.timedOut(expiry), [.close])
        XCTAssertEqual(session.linkLost(newLink, reason: "stale"), [])
    }

    func testEarlyRebootDoesNotSkipSingleResetAndSameLinkEnablesPrint() throws {
        var session = UploadSession()
        let link = try begin(&session)
        _ = session.upload(source: source, sample: "A", token: "one")
        XCTAssertEqual(session.line("PYB: fast reboot", complete: true, link: link), [])
        XCTAssertEqual(session.frame([8, 0], link: link, receivedFor: nil), [])
        try finishTransfer(&session, link: link)
        XCTAssertEqual(session.phase, .waitingForRestart)
        let expiry = try XCTUnwrap(session.deadline?.id)
        let resetEffects = session.timedOut(expiry)
        guard case let .write(_, id, reset)? = resetEffects.first else { return XCTFail("Expected reset") }
        XCTAssertEqual(reset, Wire.reset)
        XCTAssertEqual(session.written(link: link, id: id), [])
        XCTAssertEqual(session.phase, .requestingRestart)
        XCTAssertEqual(session.line("PYB: fast reboot", complete: true, link: link), [])
        try probe(&session, link: link)
        _ = try ack(&session, link: link, body: scriptAck)
        XCTAssertEqual(session.phase, .waitingForHeartbeat)
        XCTAssertEqual(session.line("A one 1", complete: true, link: UUID()), [])
        XCTAssertEqual(session.phase, .waitingForHeartbeat)
        _ = session.line("A one 2", complete: true, link: link)
        XCTAssertEqual(session.phase, .confirmed)
    }

    func testFinalAckAndBootCanArriveBeforeWriteCompletion() throws {
        var session = UploadSession()
        let link = try begin(&session)
        _ = session.upload(source: source, sample: "A", token: "run")
        let priorSteps = 6 + session.total - 1
        try drive(&session, link: link, steps: priorSteps)
        let finalID = try XCTUnwrap(session.transactionID)
        XCTAssertEqual(session.frame(fileAck, link: link, receivedFor: finalID), [])
        XCTAssertFalse(session.transferComplete)
        XCTAssertEqual(session.line("PYB: fast reboot", complete: true, link: link), [])
        _ = session.written(link: link, id: finalID)
        XCTAssertTrue(session.transferComplete)
        try drive(&session, link: link, steps: 3)
        try probe(&session, link: link)
    }

    func testRebootBeforeResetWriteCallbackWaitsForOutstandingWrite() throws {
        var session = UploadSession()
        let link = try begin(&session)
        _ = session.upload(source: "pass")
        try finishTransfer(&session, link: link)
        _ = session.timedOut(try XCTUnwrap(session.deadline?.id))
        let reset = try XCTUnwrap(session.transactionID)
        XCTAssertEqual(session.frame([8, 0], link: link, receivedFor: nil), [])
        XCTAssertEqual(session.phase, .requestingRestart)
        XCTAssertEqual(session.written(link: link, id: reset), [])
        try probe(&session, link: link)
        XCTAssertEqual(session.frame(scriptAck, link: link, receivedFor: reset), [])
        _ = try ack(&session, link: link, body: scriptAck)
        XCTAssertEqual(session.phase, .unverified)
        XCTAssertTrue(session.canUpload)
    }

    func testFailedOrSilentPrintProbeOnlyReconnectsAndRestoresPrint() throws {
        for silent in [true, false] {
            var session = UploadSession()
            let link = try begin(&session)
            _ = session.upload(source: "pass")
            try finishTransfer(&session, link: link)
            XCTAssertEqual(session.frame([8, 0], link: link, receivedFor: nil), [])
            try probe(&session, link: link)
            let id = try XCTUnwrap(session.transactionID)
            if silent {
                _ = session.written(link: link, id: id)
                XCTAssertEqual(session.timedOut(try XCTUnwrap(session.deadline?.id)), [.close])
            } else {
                XCTAssertEqual(session.writeFailed(link: link, id: id, reason: "write failed"), [.close])
            }
            let newLink = try reconnect(&session)
            XCTAssertNotEqual(newLink, link)
            _ = try ack(&session, link: newLink, body: scriptAck)
            XCTAssertEqual(session.phase, .unverified)
        }
    }

    private func probe(_ session: inout UploadSession, link: UUID) throws {
        XCTAssertEqual(session.phase, .settlingAfterRestart)
        XCTAssertEqual(session.link, link)
        XCTAssertFalse(session.canUpload)
        let timer = try XCTUnwrap(session.deadline)
        XCTAssertEqual(timer.seconds, 2)
        let effects = session.timedOut(timer.id)
        XCTAssertEqual(effects, [.write(link: link, id: try XCTUnwrap(session.transactionID), bytes: Wire.forwardPrint)])
        XCTAssertEqual(session.phase, .enablingPrint)
    }

    func testRebootDuringFinishAndReconnectRetriesNeverResendUpload() throws {
        var session = UploadSession()
        let initialLink = try begin(&session)
        _ = session.upload(source: source, sample: "A", token: "run")
        let beforeFinish = 6 + session.total
        try drive(&session, link: initialLink, steps: beforeFinish)
        XCTAssertTrue(session.transferComplete)
        XCTAssertEqual(session.phase, .finishing)
        _ = session.frame([8, 0], link: initialLink, receivedFor: nil)
        try drive(&session, link: initialLink, steps: 3)
        try probe(&session, link: initialLink)
        XCTAssertEqual(session.linkLost(initialLink, reason: "dropped"), [.close])
        XCTAssertEqual(session.phase, .reconnectDelay)
        for attempt in 1...3 {
            let id = try openReconnect(&session)
            XCTAssertEqual(session.linkLost(id, reason: "connect failed"), [.close])
            if attempt < 3 { XCTAssertEqual(session.phase, .reconnectDelay) }
        }
        guard case .failed = session.phase else { return XCTFail("Expected bounded reconnect failure") }
    }

    func testResetTimeoutDoesNotSendASecondReset() throws {
        var session = UploadSession()
        let link = try begin(&session)
        _ = session.upload(source: source, sample: "A", token: "run")
        try finishTransfer(&session, link: link)
        let automaticRestartExpiry = try XCTUnwrap(session.deadline?.id)
        _ = session.timedOut(automaticRestartExpiry)
        let expiry = try XCTUnwrap(session.deadline?.id)
        XCTAssertEqual(session.timedOut(expiry), [.close])
    }

    func testSwitchAToBDoesNotConfirmFromDelayedOutputOrWrongRunToken() throws {
        var session = UploadSession()
        let first = try begin(&session)
        _ = session.upload(source: source, sample: "A", token: "one")
        try finishTransfer(&session, link: first)
        _ = session.linkLost(first, reason: "robot restarted")
        let second = try reconnect(&session)
        _ = try ack(&session, link: second, body: scriptAck)
        _ = session.line("A one 1", complete: true, link: second)
        XCTAssertEqual(session.phase, .confirmed)

        _ = session.upload(source: source, sample: "B", token: "two")
        try finishTransfer(&session, link: second)
        _ = session.frame([8, 0], link: second, receivedFor: nil)
        XCTAssertEqual(session.linkLost(second, reason: "restart"), [.close])
        let third = try reconnect(&session)
        _ = session.line("B two 1", complete: true, link: third)
        _ = try ack(&session, link: third, body: scriptAck)
        for (line, complete, link) in [
            ("A one 5", true, third), ("A two 5", true, third), ("B one 6", true, third),
            ("B two 6", false, third), ("B two 6", true, second), ("B two 0", true, third)
        ] {
            _ = session.line(line, complete: complete, link: link)
            XCTAssertEqual(session.phase, .waitingForHeartbeat)
        }
        _ = session.line("B two 7", complete: true, link: third)
        XCTAssertEqual(session.phase, .confirmed)
    }

    func testMonitorOnlyAndCancellation() throws {
        var session = UploadSession()
        guard case let .connect(link)? = session.start(monitor: true).first else { return XCTFail("Expected connect") }
        guard case let .write(_, _, bytes)? = session.connected(link).first else { return XCTFail("Expected subscription command") }
        XCTAssertEqual(bytes, Wire.forwardPrint)
        _ = try ack(&session, link: link, body: scriptAck)
        XCTAssertEqual(session.phase, .monitoring)
        XCTAssertEqual(session.total, 0)
        XCTAssertEqual(session.stop(), [.close])
        XCTAssertEqual(session.connected(link), [])
        XCTAssertEqual(session.phase, .idle)
    }

    private func begin(_ session: inout UploadSession) throws -> UUID {
        let effects = session.start(monitor: false)
        guard case let .connect(link)? = effects.first else { throw TestError.missingEffect }
        XCTAssertEqual(session.connected(link), [])
        return link
    }

    private func openReconnect(_ session: inout UploadSession) throws -> UUID {
        let id = try XCTUnwrap(session.deadline?.id)
        guard case let .connect(link)? = session.timedOut(id).first else { throw TestError.missingEffect }
        return link
    }

    private func reconnect(_ session: inout UploadSession) throws -> UUID {
        let link = try openReconnect(&session)
        guard case let .write(_, _, bytes)? = session.connected(link).first else { throw TestError.missingEffect }
        XCTAssertEqual(bytes, Wire.forwardPrint)
        return link
    }

    private func finishTransfer(_ session: inout UploadSession, link: UUID) throws {
        let steps = 6 + session.total + 3
        try drive(&session, link: link, steps: steps)
        XCTAssertTrue(session.transferComplete)
    }

    private func drive(_ session: inout UploadSession, link: UUID, steps: Int) throws {
        for _ in 0..<steps {
            let reply: [UInt8]
            if session.stepLabel == "Upload-Modus" {
                reply = [13, 0, 0]
            } else if session.phase == .sending {
                reply = fileAck
            } else {
                reply = scriptAck
            }
            _ = try ack(&session, link: link, body: reply)
        }
    }

    private func ack(_ session: inout UploadSession, link: UUID, body: [UInt8]) throws -> [UploadSession.Effect] {
        let id = try XCTUnwrap(session.transactionID)
        XCTAssertEqual(session.written(link: link, id: id), [])
        return session.frame(body, link: link, receivedFor: id)
    }

    private enum TestError: Error { case missingEffect }
}
