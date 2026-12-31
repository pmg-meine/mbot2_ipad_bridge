import Foundation

struct Upload {
    enum State: String {
        case awaitingConfirmation, preparing, transferring, finalizing, transferCompleted
        case restarting, reconnecting, executionConfirmed, executionUnverified, cancelled, rejected, failed

        var failure: Int? {
            switch self {
            case .failed: return -32010
            case .cancelled: return -32011
            case .rejected: return -32009
            default: return nil
            }
        }

        var cancellable: Bool { [.awaitingConfirmation, .preparing, .transferring].contains(self) }
        var terminal: Bool { failure != nil || self == .executionConfirmed || self == .executionUnverified }
    }

    let id: String
    let robot: String
    let name: String
    let source: String
    var state = State.awaitingConfirmation

    init(_ params: Object) throws {
        try params.exact("uploadId", "robotId", "name", "language", "source")
        id = try params.identifier("uploadId")
        robot = try params.identifier("robotId")
        name = try params.label("name")
        guard let source = params["source"] as? String, let language = params["language"] as? String else { throw RPCError() }
        guard language == "micropython" else { throw RPCError(-32002) }
        self.source = source
    }

    func matches(_ other: Upload) -> Bool {
        // String equality would fold canonically equivalent Unicode spellings.
        robot == other.robot && name.utf8.elementsEqual(other.name.utf8) && source.utf8.elementsEqual(other.source.utf8)
    }

    var snapshot: Object {
        var result: Object = ["uploadId": id, "robotId": robot, "state": state.rawValue]
        if let code = state.failure { result["error"] = RPCError(code).object }
        return result
    }
}

struct UploadLedger {
    private var records: [String: Upload] = [:]
    private(set) var current: String?
    var active: Upload? { current.flatMap { records[$0] } }
    subscript(id: String) -> Upload? { records[id] }

    mutating func reserve(_ upload: Upload) throws {
        guard current == nil else { throw RPCError(-32008) }
        guard records.count < 64, upload.source.utf8.count <= UploadSession.maxProgramBytes else { throw RPCError(-32017) }
        records[upload.id] = upload
        current = upload.id
    }

    mutating func advance(_ state: Upload.State) -> Object? {
        guard let id = current, records[id]?.state != state else { return nil }
        records[id]?.state = state
        if state.terminal { current = nil }
        return records[id]?.snapshot
    }
}

// Decode across BLE reads. Leave an incomplete trailing scalar for the next read.
// Delivery is synchronous into a bounded adapter queue. Overflow closes the
// channel instead of silently dropping subscribed output.
struct ConsoleStream {
    let id = UUID().uuidString
    private var pending: [UInt8] = []

    mutating func append(_ bytes: [UInt8], limit: Int) -> [Object] {
        pending += bytes
        var end = pending.count
        if let i = pending.indices.reversed().prefix(3).first(where: { pending[$0] & 0xc0 != 0x80 }) {
            let first = pending[i]
            let length = (0xc2...0xdf).contains(first) ? 2 : (0xe0...0xef).contains(first) ? 3 :
                (0xf0...0xf4).contains(first) ? 4 : 1
            if end - i < length { end = i }
        }
        let text = String(decoding: pending[..<end], as: UTF8.self)
        pending.removeFirst(end)
        var chunks: [Object] = []
        var chunk = ""
        var size = 0
        func flush() {
            if !chunk.isEmpty { chunks.append(["subscriptionId": id, "text": chunk, "droppedBytes": 0]) }
            chunk = ""
            size = 0
        }
        // Worst case for JSON escaping is six bytes per byte (e.g. U+0000).
        let budget = min(4096, (limit - 256) / 6)
        for scalar in text.unicodeScalars {
            if size + scalar.utf8.count > budget { flush() }
            chunk.unicodeScalars.append(scalar)
            size += scalar.utf8.count
        }
        flush()
        return chunks
    }

    mutating func resetPartial() { pending.removeAll() }
}
