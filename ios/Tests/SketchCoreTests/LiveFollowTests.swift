import Foundation
import XCTest
@testable import SketchCore

final class LiveFollowTests: XCTestCase {
    func testSongLocationUsesLiveSlotsAndKeepsAllMatches() throws {
        // Project 2 has a stale ID but its occupancy bit is clear.
        let slots = try XCTUnwrap(FollowProjectSlots([1, 5, 0, 1, 7,0,0,0, 7,0,0,0, 9,0,0,0, 7,0,0,0, 0]))
        XCTAssertEqual(slots.songLocation(7), "Song on LOOM · Projects 1, 3")
        XCTAssertNil(slots.songLocation(9))
        XCTAssertEqual(slots.emptySlots, [2])
        XCTAssertTrue(slots.canInstall(in: 2))

        let working = try XCTUnwrap(FollowProjectSlots([0, 2, 1, 1, 7,0,0,0, 0,0,0,0, 9,0,0,0, 0,0,0,0, 0]))
        XCTAssertEqual(working.songLocation(7), "Song open on LOOM")
        XCTAssertEqual(working.songLocation(9), "Song on LOOM · Project 2")
        XCTAssertEqual(working.emptySlots, [1, 3])
        XCTAssertFalse(working.canInstall(in: 1), "Playback still blocks an empty slot")

        let legacy = try XCTUnwrap(FollowProjectSlots([1, 7, 0]))
        XCTAssertNil(legacy.songLocation(7))
        XCTAssertTrue(legacy.emptySlots.isEmpty)
    }

    func testNewProjectRequiresExplicitSupportAndStoppedTransport() throws {
        let slots: [UInt8] = [1, 1, 2, 65, 0, 3, 0, 0, 1, 7]
        XCTAssertNil(FollowContext(slots + [0, 2]))
        for (index, tail) in [[UInt8(0)], [1, 1], [2, 1], [3, 1]].enumerated() {
            var sent = [[UInt8]]()
            let link = Transfer(persist: { _ in XCTFail("Unexpected backup") }, send: { sent.append($0) })
            link.pollFollow()
            let request = try XCTUnwrap(sent.first.flatMap(Frame.init))
            XCTAssertEqual(request.body, [4])
            sent.removeAll()
            XCTAssertTrue(link.receive(Frame(.context, request.id, slots + tail).bytes))
            guard case .following(let context) = link.followStatus else { return XCTFail("Missing context") }
            XCTAssertEqual(context.projectSlots?.canOpen(2), index == 0)
            XCTAssertEqual(context.projectSlots?.canOpenNewProject, false)
            link.openNewProject(in: context)
            guard case .failed(.target) = link.consumeStatus() else { return XCTFail("Invalid New request") }
            XCTAssertTrue(sent.isEmpty)
        }
    }

    func testMissedReplyDoesNotReserveLinkAndLateReplyIsIgnored() throws {
        var sent = [[UInt8]]()
        let link = Transfer(persist: { _ in XCTFail("Follow must not save") }, send: { sent.append($0) })
        let start = ProcessInfo.processInfo.systemUptime
        link.pollFollow(at: start)
        let request = try XCTUnwrap(sent.last.flatMap(Frame.init))
        XCTAssertEqual(request.command, .context)
        XCTAssertTrue(request.body.isEmpty)
        XCTAssertFalse(link.busy)
        let valid = [UInt8(2), 0, 1] + Array("Engine".utf8) + [0]
        XCTAssertFalse(link.receive(Frame(.context, request.id, [2, 0, 1, 0]).bytes))
        XCTAssertEqual(link.followStatus, .connecting)
        link.pollFollow(at: start + 2)
        XCTAssertEqual(link.followStatus, .unavailable)
        XCTAssertFalse(link.receive(Frame(.context, request.id, valid).bytes))
        let retry = try XCTUnwrap(sent.last.flatMap(Frame.init))
        XCTAssertTrue(link.receive(Frame(.context, retry.id, valid).bytes))
        guard case .following(let context) = link.followStatus else { return XCTFail("Missing context") }
        XCTAssertEqual(context.engineName, "Rayon")
        link.disconnect()
        XCTAssertEqual(link.followStatus, .connecting)
        XCTAssertFalse(link.receive(Frame(.context, retry.id, valid).bytes))
    }

    func testPresetSendKeepsFollowContextUntilPollingCanResume() throws {
        var sent = [[UInt8]]()
        let link = Transfer(persist: { _ in XCTFail("Follow must not save") }, send: { sent.append($0) })
        let start = ProcessInfo.processInfo.systemUptime
        let engine = [UInt8(2), 0, 1] + Array("Engine".utf8) + [0, 1, 0, 0]
        link.pollFollow(at: start)
        let initial = try XCTUnwrap(sent.last.flatMap(Frame.init))
        XCTAssertTrue(link.receive(Frame(.context, initial.id, engine).bytes))
        let context = try XCTUnwrap(FollowContext(engine))
        link.pollFollow(at: start + 0.5)
        let pending = try XCTUnwrap(sent.last.flatMap(Frame.init))
        XCTAssertNotEqual(pending.id, initial.id)

        var bytes = Data(repeating: 0, count: 97)
        bytes[0] = 21
        bytes[4] = 65
        bytes[16] = 1
        link.auditionPreset(try Sketch.captured(bytes, as: .preset), in: context)
        XCTAssertTrue(link.busy)
        let count = sent.count
        link.pollFollow(at: start + 3)
        XCTAssertEqual(link.followStatus, .following(context))
        XCTAssertEqual(sent.count, count)
        XCTAssertFalse(link.receive(Frame(.context, pending.id, engine).bytes))

        link.checkTimeout(at: try XCTUnwrap(link.deadline))
        XCTAssertFalse(link.busy)
        link.pollFollow(at: start + 6)
        XCTAssertEqual(link.followStatus, .following(context))
        let resumed = try XCTUnwrap(sent.last.flatMap(Frame.init))
        XCTAssertEqual(resumed.command, .context)
        XCTAssertNotEqual(resumed.id, pending.id)
        // A matching reply doesn't publish a context change; the same list stays mounted.
        XCTAssertFalse(link.receive(Frame(.context, resumed.id, engine).bytes))
        XCTAssertEqual(link.followStatus, .following(context))
        // Suspending for another owner also gives polling a fresh response window.
        link.pollFollow(canSend: false, at: start + 9)
        XCTAssertEqual(link.followStatus, .following(context))
        link.pollFollow(at: start + 10)
        link.pollFollow(at: start + 12)
        XCTAssertEqual(link.followStatus, .unavailable)
    }

    func testTrailPreservesManualEditsTruncatesRedoAndBoundsHistory() throws {
        func preset(_ value: UInt8) throws -> Sketch {
            var bytes = Data(repeating: 0, count: 97)
            bytes[0] = 21
            bytes[4] = 65
            bytes[16] = 1
            bytes[17] = value
            return try Sketch.captured(bytes, as: .preset)
        }
        let original = try preset(1), sent = try preset(2), tuned = try preset(3), fresh = try preset(4)
        var trail = PresetTrail()
        trail.applied(before: original, after: sent, step: nil)
        XCTAssertEqual(trail.sound(.previous), original)
        trail.applied(before: tuned, after: original, step: .previous)
        XCTAssertEqual(trail.sound(.next), tuned)
        trail.applied(before: original, after: fresh, step: nil)
        XCTAssertNil(trail.sound(.next))
        for value in UInt8(4)..<30 { trail.applied(before: try preset(value), after: try preset(value + 1), step: nil) }
        XCTAssertEqual(trail.entries.count, 12)
    }

    func testClipsPagesShowDeckWithoutLibrarySuggestions() throws {
        for (group, page): (UInt8, String) in [(1, "Clips"), (2, "Clip trim"), (4, "Clip FX")] {
            let context = try XCTUnwrap(FollowContext([group, 14, 127] + Array(page.utf8) + [0]))
            XCTAssertTrue(context.showsClips, page)
            XCTAssertNil(context.primaryKind, page)
            XCTAssertFalse(context.showsSampler, page)
        }
        for (group, track, engine): (UInt8, UInt8, UInt8) in [(2, 1, 6), (2, 8, 127), (7, 14, 127), (0, 14, 127)] {
            let context = try XCTUnwrap(FollowContext([group, track, engine] + Array("Clip trim".utf8) + [0]))
            XCTAssertFalse(context.showsClips)
        }
    }

    func testAuxiliaryAndGlobalPagesDoNotSuggestUnrelatedSounds() throws {
        func context(_ group: UInt8, _ track: UInt8, _ engine: UInt8, _ title: String) throws -> FollowContext {
            try XCTUnwrap(FollowContext([group, track, engine] + Array(title.utf8) + [0]))
        }
        XCTAssertNil(try context(2, 8, 127, "Routing").primaryKind)
        XCTAssertNil(try context(7, 0, 1, "Mix").primaryKind)
        XCTAssertNil(try context(8, 13, 127, "Lanes").primaryKind)
        XCTAssertNil(try context(2, 3, 8, "Sound").primaryKind)
        XCTAssertTrue(try context(2, 4, 7, "Slices").suggestsSamples)
        XCTAssertEqual(try context(0, 0, 1, "Arrange").primaryKind, .project)
    }
}
