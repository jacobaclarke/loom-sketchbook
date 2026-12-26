import XCTest
@testable import SketchCore

final class SlotSaveTests: XCTestCase {
    /// active slot (0 = working), occupancy mask, block, loaded song, songs in 1...3, pins.
    private func slots(_ active: UInt8, _ mask: UInt8, block: UInt8 = 0, loaded: UInt8 = 0,
                       songs: [UInt8] = [0, 0, 0], pins: UInt8 = 0) throws -> FollowProjectSlots {
        try XCTUnwrap(FollowProjectSlots([active, mask, block, 1, loaded, 0, 0, 0] +
            songs.flatMap { [$0, 0, 0, 0] } + [pins]))
    }

    func testUnnamedWorkingProjectIntoEmptySlot() throws {
        var plan = try XCTUnwrap(SlotSave(slot: 2, slots: slots(0, 0b101, songs: [7, 0, 9])))
        XCTAssertFalse(plan.replaces)
        XCTAssertEqual(plan.next(try slots(0, 0b101, songs: [7, 0, 9])), .name)
        plan.copied(song: 5, slots: try slots(0, 0b101, loaded: 5, songs: [7, 0, 9]))
        XCTAssertEqual(plan.next(try slots(0, 0b101, loaded: 5, songs: [7, 0, 9])), .install(2))
        plan.installed()
        XCTAssertEqual(plan.next(try slots(2, 0b111, loaded: 5, songs: [7, 5, 9])), .done)
    }

    func testNamedWorkingProjectReplacesFullSlot() throws {
        let full = try slots(0, 0b111, loaded: 5, songs: [7, 8, 9])
        var plan = try XCTUnwrap(SlotSave(slot: 2, slots: full))
        XCTAssertTrue(plan.replaces)
        XCTAssertEqual(plan.next(full), .copy)
        plan.copied(song: 5, slots: full)
        XCTAssertEqual(plan.next(full), .open(2))
        plan.opened()
        XCTAssertEqual(plan.next(full), .stopped("LOOM changed during the move. The working project is saved on this iPhone."),
                       "A repeated open is never sent from a stale readout")
        let opened = try slots(2, 0b111, loaded: 8, songs: [7, 8, 9])
        XCTAssertEqual(plan.next(opened), .unload(2))
        plan.unloaded()
        let emptied = try slots(0, 0b101, songs: [7, 0, 9])
        XCTAssertEqual(plan.next(emptied), .install(2))
        plan.installed()
        XCTAssertEqual(plan.next(try slots(2, 0b111, loaded: 5, songs: [7, 5, 9])), .done)
    }

    func testStopsInsteadOfUnloadingAnotherSongOrProtectedSamples() throws {
        let full = try slots(0, 0b111, loaded: 5, songs: [7, 8, 9])
        var plan = try XCTUnwrap(SlotSave(slot: 2, slots: full))
        plan.copied(song: 5, slots: full)
        plan.opened()
        if case .stopped = plan.next(try slots(2, 0b111, loaded: 4, songs: [7, 4, 9])) {} else {
            XCTFail("A different song in the slot must not be unloaded")
        }
        if case .stopped = plan.next(try slots(2, 0b111, loaded: 8, songs: [7, 8, 9], pins: 1)) {} else {
            XCTFail("Protected samples block the unload")
        }
    }

    func testWaitsForTransportAndRejectsSlottedProject() throws {
        XCTAssertNil(SlotSave(slot: 1, slots: try slots(3, 0b111, loaded: 9, songs: [7, 8, 9])))
        let plan = try XCTUnwrap(SlotSave(slot: 1, slots: try slots(0, 0b110, loaded: 5, songs: [0, 8, 9])))
        XCTAssertEqual(plan.next(try slots(0, 0b110, block: 1, loaded: 5, songs: [0, 8, 9])), .wait)
        if case .stopped = plan.next(try slots(0, 0b110, loaded: 6, songs: [0, 8, 9])) {} else {
            XCTFail("A different working song stops before any copy")
        }
    }
}
