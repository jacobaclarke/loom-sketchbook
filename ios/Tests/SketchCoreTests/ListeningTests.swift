import XCTest
@testable import SketchCore

final class ListeningTests: XCTestCase {
    private func clip(_ sound: ClipCommand? = nil) throws -> ListeningClip {
        let samples = (0..<127).map { Float($0) / 128 }
        return try samples.withUnsafeBufferPointer { try ListeningClip(mono: $0, sound: sound) }
    }

    private func field(_ wav: Data, _ i: Int) -> Int {
        Int(wav[i]) + 256 * Int(wav[i + 1])
    }

    func testSelectionAndSourceSpeed() throws {
        var take = try clip()
        let original = try take.audio(note: 60)
        XCTAssertEqual(field(original, 24), 44_100)
        XCTAssertEqual(original.count, 44 + 127 * 2)
        take.move(start: true, to: 11)
        take.move(start: false, to: 31)
        let selected = try take.audio(note: 48)
        XCTAssertEqual(field(selected, 24), 22_050)
        XCTAssertEqual(field(selected, 40), 40)
        XCTAssertEqual(selected.dropFirst(44), original[66..<106])
        let high = try take.audio(note: 72)
        XCTAssertEqual(field(high, 24) + field(high, 26) * 65536, 88_200)
        take.move(start: true, to: 400)
        XCTAssertEqual(take.trim, 30..<31)
        take.move(start: true, to: -20)
        take.move(start: false, to: 0)
        XCTAssertEqual(take.trim, 0..<1)
        take.move(start: false, to: 900)
        XCTAssertEqual(try take.audio(note: 60), original)
        XCTAssertThrowsError(try take.audio(note: 73))
    }

    func testLaneReverseOnlyReversesSelectedAudio() throws {
        let command = try XCTUnwrap(ClipCommand([240,125,76,67,1,10,2,0,1,0,0,0,17,23,100,64,2,247]))
        var take = try clip(command)
        XCTAssertEqual(take.trim, 17..<23)
        XCTAssertEqual(take.selection.lowerBound, 17.0 / 127)
        XCTAssertEqual(field(try take.audio(note: 60), 44), 22 * 256)
        take.move(start: false, to: 19)
        let cut = try take.audio(note: 60)
        XCTAssertEqual(cut.count, 48)
        XCTAssertEqual(field(cut, 44), 18 * 256)
        XCTAssertEqual(field(cut, 46), 17 * 256)
    }

    func testPCMIsBoundedAndClipped() throws {
        XCTAssertThrowsError(try ListeningPCM.note([]))
        XCTAssertThrowsError(try ListeningPCM.note([.nan]))
        XCTAssertThrowsError(try ListeningPCM.note([.infinity]))
        XCTAssertThrowsError(try ListeningPCM.note([Float](repeating: 0, count: 60 * 44_100 + 1)))
        let wav = try ListeningPCM.note([-1.1, 0, 1.1])
        XCTAssertEqual(wav.suffix(6), Data([0, 128, 0, 0, 255, 127]))
    }

    @MainActor func testSampleIdentityResetsOnStopOrAnotherPreview() {
        let state = Listening(), sampleID = UUID()
        state.request(note: 60, sampleID: sampleID, moving: false, render: { Data() }) { _ in }
        XCTAssertEqual(state.sampleID, sampleID)
        state.fail("Couldn’t play")
        XCTAssertEqual(state.sampleID, sampleID)
        XCTAssertNil(state.note)
        XCTAssertFalse(state.rendering)
        XCTAssertEqual(state.message, "Couldn’t play")
        state.request(note: 60, moving: false, render: { Data() }) { _ in }
        XCTAssertNil(state.sampleID)
        XCTAssertNil(state.message)
        state.stop()
        XCTAssertNil(state.sampleID)
    }

    @MainActor func testHoldOwnershipFollowsLatestRowNotPitch() async throws {
        let state = Listening(), first = UUID(), second = UUID()
        var delivered = [UUID]()
        func hold(_ id: UUID) {
            state.request(note: 60, holdID: id, moving: false, render: { Data() }) { _ in delivered.append(id) }
        }
        hold(first)
        state.beginHold(second, message: "Reading current sound…")
        XCTAssertNil(state.note)
        XCTAssertEqual(state.holdID, second)
        XCTAssertFalse(state.rendering)
        state.stop()
        XCTAssertNil(state.holdID)
        XCTAssertNil(state.message)
        hold(first)
        hold(second)
        XCTAssertEqual(state.holdID, second)
        for _ in 0..<100 where delivered.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(delivered, [second])
        state.fail("Unavailable")
        XCTAssertEqual(state.holdID, second)
        XCTAssertNil(state.note)
        state.request(note: 60, moving: false, render: { Data() }) { _ in }
        XCTAssertNil(state.holdID)
        hold(first)
        state.stop()
        XCTAssertNil(state.holdID)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(delivered, [second])
    }

    @MainActor func testLatestTrimWinsAndStopCancelsPendingAudio() async throws {
        let state = Listening()
        var delivered = [Data]()
        func play(_ key: Int) {
            state.request(note: key, moving: true, render: { Data([UInt8(key)]) }) { result in
                if case let .success(data) = result { delivered.append(data) }
            }
        }
        play(60)
        for _ in 0..<100 where delivered.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(delivered, [Data([60])])
        for i in 61...70 { play(i) }
        for _ in 0..<100 where state.rendering { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(delivered, [Data([60]), Data([70])])
        play(72)
        state.stop()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(state.note)
        XCTAssertFalse(state.rendering)
        XCTAssertEqual(delivered.count, 2)
    }
}
