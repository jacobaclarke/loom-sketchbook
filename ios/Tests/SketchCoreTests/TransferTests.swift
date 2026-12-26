import Foundation
import XCTest
@testable import SketchCore

final class TransferTests: XCTestCase {
    private var output = [Frame]()
    private var saved = [Sketch]()
    private var failWrite = false
    private let id = 0x100042
    private lazy var link = Transfer(persist: { [unowned self] sketch in
        if failWrite { throw SketchError.storage }
        saved.append(sketch)
    }, send: { [unowned self] bytes in
        let frame = try XCTUnwrap(Frame(bytes))
        if frame.command == .done { XCTAssertFalse(saved.isEmpty) }
        output.append(frame)
    })

    /// Envelope only: the host test below uses real LOOM pattern and track data.
    private func payload(size: Int = 393) -> Data {
        var bytes = [UInt8](repeating: 0, count: size)
        bytes[0] = 1
        bytes[5...9] = [0x4c, 0x4f, 0x4d, 0x38, 40]
        bytes[25...26] = [0x1c, 0x05] // 130.8 BPM
        let n = size - 76
        bytes[72...73] = [UInt8(n & 255), UInt8(n >> 8)]
        for i in 76..<size { bytes[i] = UInt8(truncatingIfNeeded: i) }
        return Data(bytes)
    }

    private func offer(_ bytes: Data, crc: UInt32? = nil) {
        let value = Int(crc ?? Project.checksum(bytes))
        let sizes = Frame.encode(bytes.count) + Frame.encode(value, width: 5)
        link.receive(Frame(.offer, id, [1] + sizes).bytes)
    }

    private func feed(_ bytes: Data) {
        for pos in stride(from: 0, to: bytes.count, by: Frame.chunk) {
            XCTAssertEqual(output.last?.body, Frame.encode(pos))
            let data = bytes[pos..<min(pos + Frame.chunk, bytes.count)]
            let frame = Frame(.data, id, Frame.encode(pos) + Frame.pack(data))
            for byte in frame.bytes { link.receive([byte, 0xf8]) }
        }
    }

    private func failure(_ expected: SketchError) {
        guard case let .failed(actual) = link.status else { return XCTFail("Expected failure") }
        XCTAssertEqual(actual, expected)
        XCTAssertFalse(link.busy)
        XCTAssertNil(link.deadline)
    }

    func testReleaseDuringPreviewIgnoresLateOfferAndKeepsNextCapture() throws {
        link.requestPreviewSound()
        let pull = try XCTUnwrap(output.last)
        XCTAssertEqual(pull.command, .pull)
        XCTAssertEqual(pull.body, [Kind.preset.rawValue])
        link.cancelPreviewSound()
        XCTAssertEqual(output.last?.command, .cancel)
        XCTAssertFalse(link.busy)
        XCTAssertNil(link.deadline)
        let offer = Frame(.offer, pull.id, [Kind.preset.rawValue] + Frame.encode(97) + Frame.encode(0, width: 5))
        link.receive(offer.bytes)
        guard case .idle = link.status else { return XCTFail("Late offer revived canceled preview") }
        XCTAssertTrue(saved.isEmpty)
        link.capture(.preset)
        link.cancelPreviewSound()
        XCTAssertTrue(link.busy)
        XCTAssertEqual(output.last?.command, .pull)
    }

    func testKitSnapshotIsPullOnlyAndCannotReplaceAPresetOrResumeAfterRelease() throws {
        func offer(_ id: Int, kind: UInt8 = 11, length: Int = 347) -> [UInt8] {
            Frame(.offer, id, [kind] + Frame.encode(length) + Frame.encode(0, width: 5)).bytes
        }
        link.capture(.preset)
        link.receive(offer(try XCTUnwrap(output.last).id))
        failure(.invalid)
        link.requestPreviewSound(kit: true)
        link.receive(offer(try XCTUnwrap(output.last).id, kind: 2, length: 97))
        failure(.invalid)
        link.requestPreviewSound(kit: true)
        link.receive(offer(try XCTUnwrap(output.last).id, length: 348))
        failure(.invalid)
        link.requestPreviewSound(kit: true)
        let pull = try XCTUnwrap(output.last)
        XCTAssertEqual(pull.body, [11])
        link.receive(offer(pull.id))
        XCTAssertEqual(output.last?.command, .get)
        link.cancelPreviewSound()
        link.receive(offer(pull.id))
        guard case .idle = link.status else { return XCTFail("Canceled kit transfer restarted") }
        XCTAssertTrue(saved.isEmpty)
    }

    func testSampleFullIsTerminalForLegacyLateAndRepeatedReplies() throws {
        let take = try MicSample.encode([Int16](repeating: 2400, count: 1024)[...], name: "Hit")
        let target = Frame.encode(87) + [UInt8(7), 6]
        func refuse(_ offer: Frame, room: Int) -> Frame {
            let meta = Array(offer.body[1..<9])
            return Frame(.cancel, offer.id, [8] + Frame.encode(room) + meta + target)
        }
        for reason: [UInt8] in [[8], [8, 1, 2], [1]] {
            link.recall(take)
            let original = try XCTUnwrap(output.popLast())
            XCTAssertEqual(original.body.count, 9)
            link.receive(Frame(.cancel, original.id, reason).bytes)
            failure(reason.first == 8 ? .full : .busy)
            XCTAssertTrue(output.isEmpty)
        }
        link.recall(take)
        let started = try XCTUnwrap(output.popLast())
        link.receive(Frame(.get, started.id, Frame.encode(0)).bytes)
        XCTAssertEqual(output.popLast()?.command, .data)
        link.receive(refuse(started, room: 320).bytes)
        failure(.full)
        XCTAssertTrue(output.isEmpty)

        link.recall(take)
        let original = try XCTUnwrap(output.popLast())
        let refused = refuse(original, room: 320)
        link.receive(refused.bytes)
        let retry = try XCTUnwrap(output.popLast())
        XCTAssertNotEqual(retry.id, original.id)
        let bytes = try XCTUnwrap(MicSample.compact(take.project, fitting: 320))
        let sizes = Frame.encode(bytes.count) + Frame.encode(Int(Project.checksum(bytes)), width: 5)
        XCTAssertEqual(retry.body, [10] + sizes + target)
        link.receive(refused.bytes) // duplicate for retired ID
        XCTAssertTrue(link.busy)
        link.receive(refuse(retry, room: 200).bytes)
        failure(.full)
        XCTAssertTrue(output.isEmpty)
        XCTAssertTrue(saved.isEmpty)
        link.recall(take) // user retry starts with the unmodified original
        XCTAssertEqual(output.last?.body, original.body)
    }

    func testCompactRetryCannotSubstituteTheLiveFollowDestination() throws {
        link.pollFollow()
        let request = try XCTUnwrap(output.first)
        output.removeAll()
        let target = Frame.encode(999) + [UInt8(2), 6]
        link.receive(Frame(.context, request.id, [2, 2, 6, 65, 0] + Array(target.prefix(3))).bytes)
        let take = try MicSample.encode([Int16](repeating: 800, count: 1024)[...], name: "Hit")
        for index in [0, 3, 4] {
            link.recall(take)
            let original = try XCTUnwrap(output.popLast())
            XCTAssertEqual(Array(original.body.suffix(5)), target)
            var changed = target
            changed[index] ^= 1
            let meta = Array(original.body[1..<9])
            let reply: [UInt8] = [8] + Frame.encode(320) + meta + changed
            link.receive(Frame(.cancel, original.id, reply).bytes)
            failure(.target)
            XCTAssertTrue(output.isEmpty)
        }
    }

    func testWirelessConnectionPullsOnlyTheWorkingProjectAndSkipsRepeat() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = Library(folder: folder)
        link.bluetooth = true
        let project = payload()
        for attempt in 1...2 {
            output.removeAll()
            link.backUpConnection(in: library, current: { [unowned self] in saved })
            let request = try XCTUnwrap(output.last)
            XCTAssertEqual(output.count, 1)
            XCTAssertEqual(request.command, .pull)
            XCTAssertEqual(request.body, [Kind.project.rawValue])
            let crc = Int(Project.checksum(project))
            let meta = [Kind.project.rawValue] + Frame.encode(project.count) + Frame.encode(crc, width: 5)
            link.receive(Frame(.offer, request.id, meta).bytes)
            for pos in stride(from: 0, to: project.count, by: 56) {
                XCTAssertEqual(output.last?.command, .get)
                XCTAssertEqual(output.last?.body, Frame.encode(pos))
                let bytes = Frame.pack(project[pos..<min(pos + 56, project.count)])
                link.receive(Frame(.data, request.id, Frame.encode(pos) + bytes).bytes)
            }
            XCTAssertEqual(output.last?.command, .done)
            XCTAssertEqual(link.backupProgress, .complete(added: attempt == 1 ? 1 : 0, unsupported: 0))
            XCTAssertEqual(saved.map(\.project), [project])
            XCTAssertFalse(FileManager.default.fileExists(atPath: library.archiveURL.path))
            link.disconnect()
        }
    }

    func testPackAndPartialGroups() throws {
        XCTAssertEqual(Frame.pack(Data([0x80, 1, 0xff])), [5, 0, 1, 127])
        for length in 1...Frame.chunk {
            let data = Data((0..<length).map { UInt8(truncatingIfNeeded: 99 * $0) })
            let bytes = Frame.pack(data)
            XCTAssertTrue(bytes.allSatisfy { $0 < 128 })
            XCTAssertEqual(try Frame.unpack(bytes[...], count: length), data)
        }
        XCTAssertThrowsError(try Frame.unpack([2, 1], count: 1))
    }

    func testFragmentedCaptureAndRecall() throws {
        let data = payload()
        offer(data); feed(data)
        let sketch = try XCTUnwrap(saved.first)
        XCTAssertEqual(sketch.project, data)
        XCTAssertEqual(sketch.tempo, 1308)
        XCTAssertEqual(output.last?.command, .done)
        link.recall(sketch)
        let start = try XCTUnwrap(output.last)
        XCTAssertEqual(start.command, .offer)
        XCTAssertLessThan(start.id, 0x100000)
        for offset in [0, 196, 392] {
            link.receive(Frame(.get, start.id, Frame.encode(offset)).bytes)
            XCTAssertEqual(output.last?.command, .data)
        }
        XCTAssertTrue(link.busy)
        link.receive(Frame(.done, start.id, Array(start.body.suffix(5))).bytes)
        guard case .loaded = link.status else { return XCTFail() }
        XCTAssertFalse(link.busy)
    }

    func testBadChecksumAndStorageNeverAcknowledge() {
        let bytes = payload()
        offer(bytes, crc: 0); feed(bytes); failure(.invalid)
        failWrite = true
        offer(bytes); feed(bytes); failure(.storage)
        XCTAssertFalse(output.contains { $0.command == .done })
        XCTAssertEqual(output.last?.body, [5])
        XCTAssertTrue(saved.isEmpty)
    }

    func testFormatAndLength() {
        var bytes = payload()
        bytes[9] = 39
        offer(bytes); feed(bytes); failure(.incompatible)
        bytes[9] = 40
        bytes[72] ^= 1
        offer(bytes); feed(bytes); failure(.invalid)
        offer(Data(repeating: 0, count: Project.lengths.upperBound + 1)); failure(.invalid)
        XCTAssertTrue(saved.isEmpty)
    }

    func testSoundOffersRequireSubscriptionAndValidMetadata() throws {
        var payload = Data(repeating: 0, count: 97)
        payload[0] = 21; payload[4] = 65
        let prefix: [UInt8] = [7] + Frame.encode(payload.count) + Frame.encode(Int(Project.checksum(payload)), width: 5)
        let header = prefix + Frame.encode(3)
        let offer = Frame(.offer, id, header + [8, 0])
        link.poll() // Project-only subscriber.
        link.receive(offer.bytes)
        XCTAssertEqual(output.last?.command, .cancel)
        XCTAssertFalse(link.busy)
        for suffix: [UInt8] in [[], [8], [0, 0], [9, 0], [1, 4], [2, 1, 0]] {
            link.pollSounds()
            link.receive(Frame(.offer, id, header + suffix).bytes)
            failure(suffix.count == 2 ? .invalid : .incompatible)
            XCTAssertEqual(output.last?.command, .cancel)
        }
        failWrite = true
        link.pollSounds(); link.receive(offer.bytes); feed(payload); failure(.storage)
        XCTAssertTrue(saved.isEmpty)
        failWrite = false
        link.pollSounds(); link.receive(offer.bytes); feed(payload)
        let b = try XCTUnwrap(saved.first?.backup)
        XCTAssertNil(b.slot)
        XCTAssertEqual(b.track, 8)
        XCTAssertEqual(output.last?.command, .done)
        link.disconnect()
        link.pollSounds(); link.receive(offer.bytes); feed(payload)
        XCTAssertEqual(saved.count, 2)
        XCTAssertNotEqual(saved.last?.backup?.session, b.session)
    }

    func testFirstSavedSlotOwnsUnassignedHistory() throws {
        var payload = Data(repeating: 0, count: 97)
        payload[0] = 21; payload[4] = 65
        let session = UUID()
        func sound(_ slot: Int?) throws -> Sketch {
            try Sketch.captured(payload, as: .preset, backup: SoundBackup(session: session, slot: slot, track: 2))
        }
        let first = try sound(nil), second = try sound(1), third = try sound(2)
        let history = BackupGroup.history([third, second, first])
        XCTAssertEqual(history.map(\.id), [.project(2), .project(1)])
        XCTAssertEqual(history.last?.sounds.first?.versions, [second, first])
    }

    func testWrongSessionOffsetAndInterruption() {
        let data = payload()
        offer(data)
        link.receive(Frame(.cancel, id + 1, [2]).bytes)
        XCTAssertTrue(link.busy)
        link.receive(Frame(.data, id, Frame.encode(196)).bytes); failure(.invalid)
        offer(data); link.checkTimeout(at: .infinity); failure(.waiting)
        offer(data); link.disconnect(); failure(.interrupted)
        offer(data); feed(data)
        XCTAssertEqual(saved.count, 1)
    }

    func testNoFalseRecallSuccess() throws {
        let data = payload(size: 100)
        offer(data); feed(data)
        let sketch = try XCTUnwrap(saved.first)
        link.recall(sketch)
        link.receive(Frame(.cancel, try XCTUnwrap(output.last?.id), [2]).bytes); failure(.declined)
        link.recall(sketch)
        link.receive(Frame(.get, try XCTUnwrap(output.last?.id), [0, 0, 0]).bytes)
        link.disconnect(); failure(.unknownResult)
    }

    func testRollingUpdatesKeepLabelsAndManualCopiesStayIndependent() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = Library(folder: folder)
        var first = try Sketch.captured(payload(), as: .project, rollingID: UUID())
        first.name = "Bridge"
        first.favorite = true
        try library.save(first)
        let manual = try Sketch.captured(payload(), as: .project)
        try library.save(manual)
        let changed = try Sketch.captured(payload(size: 101), as: .project, rollingID: first.id)
        try library.save(changed.retainingEdits(from: first))
        let items = try library.read().sketches
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.first?.project, changed.project)
        XCTAssertEqual(items.first?.name, "Bridge")
        XCTAssertEqual(items.first?.favorite, true)
        XCTAssertEqual(items.last, manual)
    }

    func testKeepTakeFreezesDisplayedAutosaveAcrossAnotherWriteAndReload() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = Library(folder: folder)
        var first = try Sketch.captured(payload(), as: .project, rollingID: UUID())
        first.name = "Bridge"; first.favorite = true
        try library.save(first)
        let later = try Sketch.captured(payload(size: 384), as: .project, rollingID: first.id).retainingEdits(from: first)
        try library.save(later)
        let fixed = try first.keepTake()
        XCTAssertFalse(fixed.autosaved)
        XCTAssertFalse(fixed.favorite)
        XCTAssertNotEqual(fixed.id, first.id)
        XCTAssertEqual(fixed.name, first.name)
        XCTAssertTrue(fixed.matches("bridge " + fixed.captured.formatted(date: .abbreviated, time: .omitted)))
        XCTAssertTrue(first.matches("project  bpm BRIDGE"))
        XCTAssertFalse(fixed.matches("autosave"))
        XCTAssertTrue(fixed.matches("project kept"))
        XCTAssertTrue(fixed.keeps(first))
        XCTAssertFalse(fixed.keeps(later))
        var slot1 = try Sketch.captured(payload(), as: .project)
        slot1.sourceSlot = 1
        var secondSlot1 = try Sketch.captured(payload(size: 101), as: .project)
        secondSlot1.sourceSlot = 1
        let groups = ProjectGroup.organize([fixed, slot1, later, secondSlot1])
        XCTAssertEqual(groups.map(\.id), [.session(first.id), .slot(1)])
        XCTAssertEqual(groups.map(\.projects), [[fixed, later], [slot1, secondSlot1]])
        XCTAssertNil(try Sketch.captured(payload(), as: .project).projectSession)
        XCTAssertEqual(fixed.project, first.project)
        XCTAssertNotEqual(fixed.project, later.project)
        XCTAssertThrowsError(try fixed.keepTake())
        try library.save(fixed)
        try library.delete(later)
        let items = try library.read().sketches
        XCTAssertEqual(items, [fixed])
        XCTAssertTrue(try XCTUnwrap(items.first).keeps(first))
        XCTAssertEqual(items.first?.projectSession, first.id)
    }

    func testHistorySeparatesVisitsAndSearchesByTrackEngineAndProject() throws {
        let session = UUID()
        func version(_ session: UUID, _ value: UInt8, engine: UInt8 = 0) throws -> Sketch {
            var data = Data(repeating: value, count: 97)
            data[0...3] = Data([21, 0, 0, 0])
            data[4...15] = Data(repeating: 65, count: 12)
            data[16] = engine; data[17] = engine
            return try Sketch.captured(data, as: .preset, backup: SoundBackup(session: session, slot: 2, track: 3))
        }
        let newer = try version(session, 1), earlier = try version(session, 0)
        let visits = [try version(session, 2, engine: 1), newer, earlier, try version(UUID(), 7)]
        let group = try XCTUnwrap(BackupGroup.history(visits).first)
        XCTAssertEqual(group.matching("Project 2").count, 2)
        XCTAssertTrue(group.matching("Track 2").isEmpty)
        XCTAssertTrue(group.matching("Project 3").isEmpty)
        XCTAssertEqual(group.matching("track 3 knit project 2").count, 1)
        XCTAssertTrue(group.matching("Rayon track 4").isEmpty)
        let knit = try XCTUnwrap(group.matching("  knit TRACK 3 ").first)
        XCTAssertEqual(knit.versions.count, 3)
        let changes = try XCTUnwrap(knit.changes(at: 0))
        XCTAssertEqual(changes.count, 79)
        XCTAssertEqual(changes.first?.parameter, "Wave")
        XCTAssertEqual(changes.last?.parameter, "Mod 2 loop")
        XCTAssertNil(knit.changes(at: 1), "Don't compare across sessions")
        let selected = BackupGroup.history(visits, session: session)
        XCTAssertEqual(selected.first?.sounds.last?.versions, [newer, earlier])
        XCTAssertTrue(BackupGroup.history(visits, session: UUID()).isEmpty)
    }

    func testHistoryLabelsSharedOffsetsByEngine() throws {
        let backup = SoundBackup(session: UUID(), slot: nil, track: 1)
        func labels(_ engine: UInt8) throws -> [String] {
            var bytes = Data(repeating: 0, count: 97)
            bytes[0] = 21; bytes[4] = 65; bytes[16] = engine; bytes[17] = engine
            let original = try Sketch.captured(bytes, as: .preset, backup: backup)
            for control in [9, 34, 42] { bytes[17 + control] = 1 }
            let edited = try Sketch.captured(bytes, as: .preset, backup: backup)
            let sound = try XCTUnwrap(BackupGroup.history([edited, original]).first?.sounds.first)
            return try XCTUnwrap(sound.changes(at: 0)).map(\.parameter)
        }
        XCTAssertEqual(try labels(0), ["Amp attack", "Interval", "Sync"])
        XCTAssertEqual(try labels(9), ["Knob 1 CC number", "Knob 5", "Sync"])
        XCTAssertEqual(try labels(11), ["Amp attack", "Grain size", "Grain shape"])
        XCTAssertEqual(try labels(13), ["Amp attack", "Waves", "Morph"])
    }

    func testBankDistinguishesSameNameDifferentMetadata() throws {
        var bytes = Data(repeating: 0, count: 45)
        bytes[0] = 65; bytes[12] = 44; bytes[16] = 40; bytes[20] = 1
        bytes[36] = 128; bytes[37] = 62 // 16 kHz
        let a = try Sketch.captured(bytes, as: .sample)
        bytes[32] = 64 // different root note, same audio and name
        let b = try Sketch.captured(bytes, as: .sample)
        let entries = SampleImport(bank: [a, a, b], library: [a]).entries
        XCTAssertEqual(entries.map(\.sample), [a, b])
        XCTAssertEqual(entries.first?.saved, a)
        XCTAssertNil(entries.last?.saved)
    }

    func testSinglePacketShortcutDeliversReceiptAndIgnoresClock() throws {
        XCTAssertFalse(link.receive([0xf8, 0x90, 64, 90]))
        let data = payload(size: 110)
        let size = Frame.encode(data.count) + Frame.encode(Int(Project.checksum(data)), width: 5)
        let start = Frame(.offer, id, [1] + size).bytes
        let end = Frame(.data, id, Frame.encode(0) + Frame.pack(data)).bytes
        XCTAssertTrue(link.receive(start + end))
        guard case let .saved(item) = link.consumeStatus() else { return XCTFail("Missing shortcut receipt") }
        guard case .idle = link.consumeStatus() else { return XCTFail("Replayed receipt") }
        XCTAssertEqual(item.project, data)
        XCTAssertFalse(link.busy)
    }

    func testDiskRoundTripRenameFavoriteDeleteAndDamageIsolation() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = Library(folder: folder)
        let data = payload()
        offer(data); feed(data)
        offer(data); feed(data)
        var first = saved[0]
        try library.save(first); try library.save(saved[1])
        first.name = "Practice / 3"
        first.favorite = true
        try library.save(first)
        try Data([0, 1, 2]).write(to: folder.appendingPathComponent("bad.loom"))
        let read = try Library(folder: folder).read()
        XCTAssertEqual(read.sketches, [saved[1], first])
        XCTAssertEqual(read.unreadable, 1)
        try library.delete(first)
        XCTAssertEqual(try library.read().sketches, [saved[1]])
    }
}
