import XCTest
@testable import SketchCore

final class SongRecordingTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var store: SongRecordings { SongRecordings(directory: folder) }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func feed(_ mix: SongMix, _ source: SongMix.Source, _ start: Int, _ left: [Float], _ right: [Float]) {
        left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in
                mix.append(source, at: 100 + Double(start) / Double(mix.rate), left: l, right: r)
            }
        }
    }

    func testAlignedStereoAcrossDifferentTapSizesAndClipping() throws {
        let mix = try store.start(song: 42, rate: 48000)
        feed(mix, .master, 0, [0.5, 0.75, -0.75], [0, 0.25, -0.25])
        feed(mix, .clips, 1, [0.5], [0.25])
        feed(mix, .clips, 2, [-0.5], [0.25])
        XCTAssertTrue(try store.read().isEmpty)
        XCTAssertEqual(mix.meter().peak, 1.25)
        XCTAssertTrue(try mix.finish())
        XCTAssertFalse(try mix.finish())
        let take = try XCTUnwrap(store.read().first)
        XCTAssertEqual(take.seconds, 3.0 / 48000)
        let data = try Data(contentsOf: take.id)
        XCTAssertEqual(Array(data[22..<28]), [2, 0, 128, 187, 0, 0])
        XCTAssertEqual(Array(data[40...]), [12, 0, 0, 0, 0, 64, 0, 0, 255, 127, 0, 64, 0, 128, 0, 0])
    }

    func testMultiMinuteSongSurvivesReopenAndOtherTakes() throws {
        let samples = [Float](repeating: 0.125, count: 8000)
        for id in [17, 18, 17] {
            let mix = try store.start(song: id, rate: 8000)
            for n in 0..<(id == 18 ? 1 : 181) {
                feed(mix, .clips, n * 8000, samples, samples)
                feed(mix, .master, n * 8000, samples, samples)
            }
            XCTAssertFalse(mix.meter().failed)
            XCTAssertTrue(try mix.finish())
        }
        let items = try store.read()
        XCTAssertEqual(Set(items.map(\.id)).count, 3)
        XCTAssertEqual(items.filter { $0.song == 17 }.map(\.seconds), [181, 181])
        XCTAssertEqual(items.filter { $0.song == 18 }.map(\.seconds), [1])
        XCTAssertThrowsError(try store.start(song: 0, rate: 44100))
    }

    func testInterruptedRecordingKeepsOnlyCompletedAudio() throws {
        let empty = try store.start(song: 1, rate: 44100)
        XCTAssertFalse(try empty.finish())
        let mix = try store.start(song: 1, rate: 44100)
        feed(mix, .clips, 1, [0], [0])
        feed(mix, .master, 0, [1, 0.125], [1, 0.25])
        let gap = [Float](repeating: 0, count: 88201)
        feed(mix, .master, 2, gap, gap)
        XCTAssertTrue(mix.meter().failed)
        XCTAssertTrue(try mix.finish())
        XCTAssertEqual(try store.read().count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.read().first).id).suffix(4), Data([0, 16, 0, 32]))
    }
}
