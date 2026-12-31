import Combine
import SwiftUI
import UIKit

@MainActor
final class BridgeModel: RobotController, ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    lazy var dispatcher = Dispatcher(robot: self)

    init() { super.init(physical: { BLETransport() }) }

    override func changed() { objectWillChange.send() }

    func copyLog() {
        UIPasteboard.general.string = entries.map {
            "\($0.timestamp.formatted(date: .omitted, time: .standard))  \($0.line)"
        }.joined(separator: "\n")
    }
}
