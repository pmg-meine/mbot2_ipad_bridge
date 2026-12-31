import Foundation

@MainActor
final class SimulatedTransport: RobotTransport {
    var onEvent: ((TransportEvent) -> Void)?
    private let robots = [
        Robot(id: UUID(), name: "Demo-CyberPi Grün", rssi: -45),
        Robot(id: UUID(), name: "Demo-CyberPi Blau", rssi: -63)
    ]
    private struct Program {
        let marker: String
        var number = 1

        mutating func nextLine() -> String {
            defer { number += 1 }
            return "\(marker) \(number)\r\n"
        }
    }

    private var selected: UUID?
    private var link: UUID?
    private var staging: [UInt8] = []
    private var programs: [UUID: Program] = [:]
    private var delayedLine: [UUID: String] = [:]
    private var heartbeat: Task<Void, Never>?
    private var scanID: UUID?

    private(set) var lastFile: [UInt8]?
    func prepare() { onEvent?(.bluetooth(.simulated)) }

    func simulateLoss() {
        guard let link else { return }
        close()
        onEvent?(.lost(link, "Simulierte Unterbrechung"))
    }

    func scan() {
        let id = UUID()
        scanID = id
        onEvent?(.scanning(true))
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard let self, self.scanID == id else { return }
            for robot in self.robots { self.onEvent?(.found(robot)) }
        }
    }

    func stopScan() {
        scanID = nil
        onEvent?(.scanning(false))
    }

    func connect(robot: UUID, link: UUID) {
        guard robots.contains(where: { $0.id == robot }) else { return }
        selected = robot
        self.link = link
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, self.link == link else { return }
            self.onEvent?(.ready(link))
        }
    }

    func close() {
        selected = nil
        link = nil
        staging = []
        heartbeat?.cancel()
        heartbeat = nil
    }

    func write(_ bytes: [UInt8], link: UUID, id: UUID) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 115_000_000)
            guard let self, self.link == link, let robot = self.selected else { return }
            self.respond(to: bytes, robot: robot, link: link, id: id)
        }
    }

    private func respond(to bytes: [UInt8], robot: UUID, link: UUID, id: UUID) {
        var reader = StreamReader()
        guard case let .frame(body)? = reader.feed(bytes).first else { return }
        let reply: [UInt8]
        if bytes == Wire.reset {
            heartbeat?.cancel()
            lastFile = staging
            delayedLine[robot] = programs[robot]?.nextLine()
            programs[robot] = programFromStaging()
            onEvent?(.written(link, id))
            onEvent?(.bytes(link: link, responseTo: id, Array("PYB: fast reboot\r\n".utf8)))
            return
        } else if body == [0x0D, 0, 0] {
            reply = bytes
        } else if body.first == 0x28 {
            reply = Wire.frame([0x28, 4, 0, 0, 0, 0])
        } else if body.starts(with: [0x01, 0, 0x5E, 1]) {
            staging.removeAll(keepingCapacity: true)
            reply = Wire.frame([0x01, 0, 0x5E, 0])
        } else if body.starts(with: [0x01, 0, 0x5E, 2]), body.count >= 10 {
            staging += body.dropFirst(10)
            reply = Wire.frame([0x01, 0, 0x5E, 0])
        } else {
            return
        }

        // Exercise robot ACK reception before the transport write callback.
        onEvent?(.bytes(link: link, responseTo: id, Array(reply.prefix(3))))
        onEvent?(.bytes(link: link, responseTo: id, Array(reply.dropFirst(3))))
        onEvent?(.written(link, id))
        if bytes == Wire.forwardPrint, self.link == link { startHeartbeat(robot: robot, link: link) }
    }

    private func programFromStaging() -> Program? {
        let source = String(decoding: staging, as: UTF8.self)
        guard let tokenRange = source.range(of: #"RUN = "[a-fA-F0-9-]+""#, options: .regularExpression),
              let sampleRange = source.range(of: #"print\("[AB]", RUN, number\)"#, options: .regularExpression)
        else { return nil }
        let token = source[tokenRange].split(separator: "\"")[1]
        let sample = source[sampleRange].split(separator: "\"")[1]
        return Program(marker: "\(sample) \(token)")
    }

    private func startHeartbeat(robot: UUID, link: UUID) {
        heartbeat?.cancel()
        if let delayed = delayedLine.removeValue(forKey: robot) {
            onEvent?(.bytes(link: link, responseTo: nil, Array(delayed.utf8)))
        }
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let self, self.link == link, let line = self.programs[robot]?.nextLine() else { return }
                self.onEvent?(.bytes(link: link, responseTo: nil, Array(line.utf8)))
            }
        }
    }
}
