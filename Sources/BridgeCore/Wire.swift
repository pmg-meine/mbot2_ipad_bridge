// Wire format and fixed firmware commands adapted from Coletronix/mbot2-ble.
// Copyright (c) 2026 Coletronix. MIT license, see LICENSE-Coletronix.
import Foundation

enum Wire {
    static let maxBody = 4096
    static let blockSize = 80
    static let uploadMode = frame([0x0D, 0, 0])
    static let importConfig = script("try:\n    import config\nexcept:\n    pass")
    static let disableREPL = script("try:\n    config.write_config(\"repl_enable\", False)\nexcept:\n    pass")
    static let reset = script("import machine\nmachine.reset()")
    static let forwardPrint = script("import global_objects\nglobal_objects.makeblock.set_ble_print_flag(1)")

    static func checksum(_ body: [UInt8]) -> UInt8 {
        body.reduce(0, &+)
    }

    static func frame(_ body: [UInt8]) -> [UInt8] {
        precondition(body.count <= maxBody)
        let size = littleEndian(UInt32(body.count), width: 2)
        return [0xF3, 0xF3 &+ size[0] &+ size[1]] + size + body + [checksum(body), 0xF4]
    }

    private static func littleEndian(_ value: UInt32, width: Int) -> [UInt8] {
        (0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    private static func script(_ code: String) -> [UInt8] {
        let bytes = Array(code.utf8)
        return frame([0x28, 4, 0, 0] + littleEndian(UInt32(bytes.count), width: 2) + bytes)
    }

    static func pad(_ source: [UInt8]) -> [UInt8] {
        source + Array(repeating: 0x0A, count: (blockSize + 4 - source.count % blockSize) % blockSize)
    }

    static func xor32(_ data: [UInt8]) -> UInt32 {
        data.enumerated().reduce(0) { checksum, byte in
            checksum ^ (UInt32(byte.element) << (8 * (byte.offset % 4)))
        }
    }

    private static func file(_ command: UInt8, _ payload: [UInt8]) -> [UInt8] {
        frame([0x01, 0, 0x5E, command] + littleEndian(UInt32(payload.count), width: 2) + payload)
    }

    static func header(_ padded: [UInt8]) -> [UInt8] {
        var payload: [UInt8] = [0]
        payload += littleEndian(UInt32(padded.count), width: 4)
        payload += littleEndian(xor32(padded), width: 4)
        payload += Array("/flash/_xx_main.py".utf8)
        return file(1, payload)
    }

    static func blocks(_ padded: [UInt8]) -> [(offset: Int, bytes: [UInt8])] {
        stride(from: 0, to: padded.count, by: blockSize).map { offset in
            let end = min(offset + blockSize, padded.count)
            return (offset, file(2, littleEndian(UInt32(offset), width: 4) + Array(padded[offset..<end])))
        }
    }
}

struct StreamReader {
    enum Item: Equatable {
        case frame([UInt8])
        case line(String, complete: Bool)
    }

    // Protocol subscriptions receive the original text bytes independently
    // of the diagnostic line limit and heartbeat parser.
    private(set) var textBytes: [UInt8] = []
    private var buffer: [UInt8] = []
    private var line: [UInt8] = []
    private var truncated = false
    private static let lineLimit = 1024

    mutating func discardPartialLine() {
        line.removeAll(keepingCapacity: true)
        truncated = false
    }

    mutating func feed(_ bytes: [UInt8]) -> [Item] {
        textBytes.removeAll(keepingCapacity: true)
        // Drain incrementally to bound the pending frame even for unusually large input.
        var items: [Item] = []
        for start in stride(from: 0, to: bytes.count, by: 512) {
            buffer.append(contentsOf: bytes[start..<min(start + 512, bytes.count)])
            drain(into: &items)
        }
        return items
    }

    private mutating func drain(into items: inout [Item]) {
        var cursor = 0
        while cursor < buffer.count {
            if buffer[cursor] != 0xF3 {
                consumeText(buffer[cursor], into: &items)
                cursor += 1
                continue
            }
            guard buffer.count - cursor >= 4 else { break }
            let low = buffer[cursor + 2]
            let high = buffer[cursor + 3]
            let count = Int(low) | (Int(high) << 8)
            guard buffer[cursor + 1] == (0xF3 &+ low &+ high), count <= Wire.maxBody else {
                consumeText(buffer[cursor], into: &items)
                cursor += 1
                continue
            }
            guard buffer.count - cursor >= count + 6 else { break }
            let end = cursor + count + 4
            let body = Array(buffer[(cursor + 4)..<end])
            guard buffer[end] == Wire.checksum(body), buffer[end + 1] == 0xF4 else {
                consumeText(buffer[cursor], into: &items)
                cursor += 1
                continue
            }
            items.append(.frame(body))
            cursor = end + 2
        }
        buffer.removeFirst(cursor)
    }

    private mutating func consumeText(_ byte: UInt8, into items: inout [Item]) {
        textBytes.append(byte)
        if byte == 10 {
            if line.last == 13 { line.removeLast() }
            let text = String(decoding: line, as: UTF8.self)
            items.append(.line(truncated ? text + " …" : text, complete: !truncated))
            discardPartialLine()
        } else if line.count < Self.lineLimit {
            line.append(byte)
        } else {
            truncated = true
        }
    }
}
