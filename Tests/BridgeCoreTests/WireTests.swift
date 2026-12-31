// mBlock capture fixtures from Coletronix/mbot2-ble tests (MIT, see LICENSE-Coletronix).
import Foundation
import XCTest
@testable import BridgeCore

final class WireTests: XCTestCase {
    func testCapturedPreamble() {
        XCTAssertEqual(hex(Wire.uploadMode), "f3f603000d00000df4")
        XCTAssertEqual(hex(Wire.importConfig),
                       "f3202d002804000027007472793a0a20202020696d706f727420636f6e6669670a6578636570743a0a2020202070617373b5f4")
        XCTAssertEqual(hex(Wire.disableREPL),
                       "f33c49002804000043007472793a0a20202020636f6e6669672e77726974655f636f6e66696728227265706c5f656e61626c65"
                       + "222c2046616c7365290a6578636570743a0a202020207061737389f4")
    }

    func testPaddingAndFileFrames() {
        for length in [0, 1, 4, 5, 79, 80, 84, 85, 163, 164, 1000] {
            let source = Array(repeating: UInt8(0x61), count: length)
            let data = Wire.pad(source)
            XCTAssertTrue(data.starts(with: source))
            XCTAssertTrue(data.dropFirst(length).allSatisfy { $0 == 10 })
            XCTAssertEqual(data.count % 80, 4)
            let blocks = Wire.blocks(data)
            var reader = StreamReader()
            let payloads = blocks.compactMap { part -> [UInt8]? in
                guard case let .frame(body)? = reader.feed(part.bytes).first else { return nil }
                XCTAssertEqual(Array(body.prefix(4)), [1, 0, 0x5E, 2])
                let offset = body[6..<10].enumerated().reduce(0) { $0 | (Int($1.element) << (8 * $1.offset)) }
                XCTAssertEqual(offset, part.offset)
                return Array(body.dropFirst(10))
            }
            XCTAssertEqual(payloads.flatMap { $0 }, data)
            XCTAssertTrue(payloads.dropLast().allSatisfy { $0.count == 80 })
            XCTAssertEqual(payloads.last?.count, 4)
            XCTAssertEqual(blocks.map(\.offset), Array(stride(from: 0, to: data.count, by: 80)))
        }

        let header = Wire.header([1, 2, 3, 4])
        XCTAssertEqual(hex(header), "f314210001005e011b000004000000010203042f666c6173682f5f78785f6d61696e2e70795ff4")
        XCTAssertEqual(hex(Wire.blocks([1, 2, 3, 4])[0].bytes), "f3010e0001005e020800000000000102030473f4")
    }

    func testXorLittleEndianAndZeroPadding() {
        XCTAssertEqual(Wire.xor32([1, 2, 3, 4, 5, 6, 7, 8, 0xFF]), 0x0C0404FB)
        XCTAssertEqual(Wire.xor32([]), 0)
    }

    func testFragmentedAndCoalescedFramesWithSplitUTF8() {
        let reply: [UInt8] = [0x28, 4, 0, 0, 0, 0]
        let bytes = Array("Grü".utf8) + Wire.frame(reply) + Array("ße\r\n".utf8)
            + Wire.frame([0x08, 0]) + Wire.uploadMode + Array("fertig\n".utf8)
        let expected: [StreamReader.Item] = [
            .frame(reply), .line("Grüße", complete: true), .frame([8, 0]),
            .frame([0x0D, 0, 0]), .line("fertig", complete: true)
        ]
        for width in [1, 2, 3, 7, 64, bytes.count] {
            var reader = StreamReader()
            let items = stride(from: 0, to: bytes.count, by: width).flatMap {
                reader.feed(Array(bytes[$0..<min($0 + width, bytes.count)]))
            }
            XCTAssertEqual(items, expected)
        }
    }

    func testMalformedFramesRecoverAndLongLinesDoNotConfirm() {
        var reader = StreamReader()
        var corrupted = Wire.uploadMode
        corrupted[corrupted.count - 2] ^= 0x01
        var wrongTail = Wire.uploadMode
        wrongTail[wrongTail.count - 1] = 0
        let oversized: [UInt8] = [0xF3, 0x04, 0x01, 0x10]
        let invalid = corrupted + wrongTail + oversized + [UInt8(10)]
        XCTAssertEqual(reader.feed(invalid).count, 1)
        let items = reader.feed(Array(repeating: 0x61, count: 8000) + [10] + Wire.uploadMode)
        XCTAssertEqual(items, [.line(String(repeating: "a", count: 1024) + " …", complete: false), .frame([13, 0, 0])])
    }

    private func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
