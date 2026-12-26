import XCTest
@testable import SketchCore

final class ClipRowsTests: XCTestCase {
    private let head: [UInt8] = [0xf0, 0x7d, 0x4c, 0x43, 1, 31]
    private func row(_ lane: UInt8, _ fill: UInt8) -> [UInt8] {
        head + [0, lane] + [1, 2, 0] + [UInt8](repeating: fill, count: 74) + [0xf7]
    }

    func testSwapReturnsTheSavedRowsThenTheirReplacement() {
        var rows = ClipRows()
        XCTAssertEqual(rows.receive(row(4, 9)), [])
        XCTAssertEqual(rows.receive(head + [1, 7, 0xf7]), [])
        XCTAssertEqual(rows.receive(row(4, 10)), [])
        XCTAssertEqual(rows.receive(row(5, 11)), [])

        let undo = rows.receive(head + [2, 7, 0xf7])
        XCTAssertEqual(undo.first, head + [3, 7, 0xf7])
        XCTAssertEqual(undo.last, head + [4, 7, 0xf7])
        XCTAssertEqual(undo.count, 3)
        XCTAssertEqual(undo[1], head + [0, 7, 4, 1, 2, 0] + [UInt8](repeating: 9, count: 74) + [0xf7])
        XCTAssertEqual(undo[1].count - 2, 7 + 1 + 3 + 74)  // the firmware's CR_ROW length, without F0 and F7

        let redo = rows.receive(head + [2, 7, 0xf7])
        XCTAssertEqual(redo.count, 4)
        XCTAssertEqual(redo[1].last(where: { $0 != 0xf7 }), 10)
        XCTAssertEqual(redo[2][8], 5)
    }

    func testEmptyRowsUnknownGenerationsAndDamagedFrames() {
        var rows = ClipRows()
        _ = rows.receive(row(2, 3))
        _ = rows.receive(head + [1, 1, 0xf7])
        _ = rows.receive(head + [0, 2, 0xf7])  // lane 2 emptied after the undo point
        XCTAssertEqual(rows.receive(head + [2, 9, 0xf7]), [head + [5, 9, 0xf7]])
        XCTAssertEqual(rows.receive(row(200, 1)), [])
        XCTAssertEqual(rows.receive(head + [2, 0x81, 0xf7]), [])
        XCTAssertEqual(rows.receive(head + [2, 1, 0xf7]).count, 3)
        rows.reset()
        XCTAssertEqual(rows.receive(head + [2, 1, 0xf7]), [head + [5, 1, 0xf7]])
    }
}
