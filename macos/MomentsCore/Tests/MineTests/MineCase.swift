import MinePublisher
import MineStore
import XCTest

/// Fixed days on paper: two devices replay their acts on one Mine, in the
/// order iCloud would have taken them. The friend is `f`.
class MineCase: XCTestCase {
    /// What iCloud holds; `phone` and `mac` are what each device last read.
    var mine = Mine()
    var numbers: [MineID: Int] = [:]

    override func setUp() {
        mine = Mine()
        numbers = [:]
        does(.connect(Connection(id: "f")))
        does(.add(Chapter(id: "x", name: "lake")))
        does(.add(Chapter(id: "private")))
    }

    func does(_ kinds: Act.Kind..., on device: MineID = "phone") {
        for kind in kinds {
            numbers[device, default: 0] += 1
            mine.replay(Act(device: device, number: numbers[device, default: 0], kind: kind), state: mine.state + 1)
            mine.state += 1
        }
    }

    func found(_ photo: MineID, in chapter: MineID = "x", on device: MineID = "phone") {
        does(.found(Photo(id: photo), chapter: chapter), on: device)
    }

    var friend: Set<MineID> { Set(publish(mine, to: "f").keys) }

    func photos(of connection: MineID) -> Set<MineID> {
        Set(publish(mine, to: connection).keys).subtracting(["x"])
    }

    /// Carries out a closing and hands it over for the undo.
    func doesClosing(_ kind: Act.Kind, on device: MineID = "phone") throws -> Closing {
        does(kind, on: device)
        guard case .takeBack(let closing) = kind else { throw CocoaError(.featureUnsupported) }
        return closing
    }
}
