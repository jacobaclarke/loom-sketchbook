import XCTest
@testable import SketchCore

final class SongExportTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }
    private let utc = TimeZone(identifier: "UTC")!
    private func date(_ day: Int) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + Double(day) * 86_400) }

    func testNotesRoundTripAndDropEmptyText() throws {
        let store = SongNotes(file: folder.appendingPathComponent("notes.json"))
        XCTAssertEqual(try store.read(), [:])
        try store.write([5: "Verse one\nVerse two", 6: "  \n", 0: "bad id"])
        XCTAssertEqual(try store.read(), [5: "Verse one\nVerse two"])
        try store.write([:])
        XCTAssertEqual(try store.read(), [:])
    }

    func testDamagedNotesAreKeptNotOverwritten() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("notes.json")
        try Data("{ not json".utf8).write(to: file)
        let store = SongNotes(file: file)
        XCTAssertThrowsError(try store.read())
        store.quarantine()
        XCTAssertEqual(try store.read(), [:])
        let kept = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("damaged") }
        XCTAssertEqual(kept.count, 1)
    }

    func testMarkdownHasInstructionsContextAndVerbatimWriting() {
        let entries = [
            SongExport.Entry(song: 0x412, title: "Harbor Lights", notes: "# Verse\r\nWe drift past the pier\n\nChorus: light, light",
                             bpm: 130.8, slots: [1, 3], copies: 3, firstSaved: date(0), lastSaved: date(2),
                             recordings: [.init(date: date(1), seconds: 192.4)]),
            SongExport.Entry(song: 7, title: "Sketch\nTwo")
        ]
        let text = SongExport.markdown(entries, exported: date(3), timeZone: utc)
        XCTAssertTrue(text.contains("Exported 2027-01-18 · 2 songs · 0 with decoded composition"), text)
        XCTAssertTrue(text.contains("## Instructions for the AI"))
        XCTAssertTrue(text.contains("## Harbor Lights"))
        XCTAssertTrue(text.contains("- Song ID: 0000412"))
        XCTAssertTrue(text.contains("- Tempo: 130.8 BPM (newest copy)"))
        XCTAssertTrue(text.contains("- LOOM slots: 1, 3"))
        XCTAssertTrue(text.contains("- Copies on the iPhone: 3 (2027-01-15 to 2027-01-17)"))
        XCTAssertTrue(text.contains("- Recordings (audio not included): 3:12 on 2027-01-16"))
        XCTAssertTrue(text.contains("```text\n# Verse\nWe drift past the pier\n\nChorus: light, light\n```"), text)
        XCTAssertTrue(text.contains("## Sketch Two\n"), "A title can't break the heading")
        XCTAssertTrue(text.contains("### Songwriter's notes\n\nNone."))
        XCTAssertTrue(text.hasSuffix("\n") && !text.hasSuffix("\n\n"))
    }

    func testFenceOutgrowsBackticksInTheWriting() {
        let text = SongExport.markdown([.init(song: 1, title: "A", notes: "say ```hi``` now")], exported: date(0), timeZone: utc)
        XCTAssertTrue(text.contains("````text\nsay ```hi``` now\n````\n"), text)
    }

    func testEntriesCombineCopiesRecordingsAndWritingBySong() throws {
        var bytes = [UInt8](repeating: 0, count: 393)
        bytes[0] = 1
        bytes[5...9] = [0x4c, 0x4f, 0x4d, 0x38, 40]
        bytes[25...26] = [0x1c, 0x05]
        let n = 393 - 76
        bytes[72...73] = [UInt8(n & 255), UInt8(n >> 8)]
        let older = try Sketch.captured(Data(bytes), as: .project).tagged(0x412)
        let sketches = [older, try Sketch.captured(Data(bytes), as: .project).tagged(0x412)]
        let take = SongRecording(id: URL(fileURLWithPath: "/tmp/a.wav"), song: 9, date: date(1), seconds: 60)
        let entries = SongExport.entries(sketches: sketches, recordings: [take], notes: [0x412: "words", 11: "orphan note"],
                                         title: { "Song \($0)" })
        XCTAssertEqual(entries.map(\.song).sorted(), [9, 11, 0x412])
        let main = try XCTUnwrap(entries.first { $0.song == 0x412 })
        XCTAssertEqual(main.copies, 2)
        XCTAssertEqual(main.bpm, 130.8)
        XCTAssertEqual(main.notes, "words")
        XCTAssertEqual(entries.first { $0.song == 9 }?.recordings, [.init(date: date(1), seconds: 60)])
        XCTAssertEqual(entries.first { $0.song == 11 }?.notes, "orphan note")
    }
}
