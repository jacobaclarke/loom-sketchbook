import Foundation
import XCTest
@testable import SketchCore

final class MicSampleTests: XCTestCase {
    private func take(_ values: [Float], rate: Int = 44_100) throws -> MicSample {
        try values.withUnsafeBufferPointer { try MicSample(mono: $0, rate: rate) }
    }

    func testSampleEngineOnlyFollowsInstrumentEditingAndSteps() throws {
        func context(_ area: UInt8, _ engine: UInt8) throws -> FollowContext {
            try XCTUnwrap(FollowContext([area, engine == 127 ? 14 : 7, engine] + Array("Page".utf8) + [0]))
        }
        for area: UInt8 in 0...9 {
            for engine: UInt8 in [0, 6, 7, 8, 11, 14, 127] {
                let c = try context(area, engine)
                XCTAssertEqual(c.showsSampler, (area == 1 || area == 2) && engine == 6)
                XCTAssertEqual(c.suggestsSamples, area == 2 && [6, 7, 11].contains(engine))
            }
        }
        XCTAssertEqual(try context(1, 6).primaryKind, .sequence)
        XCTAssertEqual(try context(2, 6).primaryKind, .preset)
    }

    func testIMARecordMatchesSampleioIncludingSeekCheckpointsAndOddTail() throws {
        // Reference: tools/sampleio.py ima_encode over the same signed ramp.
        let input = (0..<259).map { Int16((($0 * 211 + 11) % 16000) - 8000) }
        let item = try MicSample.encode(input[...], name: "mic 142057")
        let data = item.project
        XCTAssertEqual(item.kind, .sample)
        XCTAssertEqual(item.name, "mic 142057")
        XCTAssertEqual([12, 16, 20, 24, 28, 32, 36].map { data.le($0) }, [52, 40, 259, 0, 0, 60, 22050])
        XCTAssertEqual([40, 44, 48].map { data.le($0) }, [0, 2231006, 3405741])
        XCTAssertEqual(data.dropFirst(52).map { String(format: "%02x", $0) }.joined(),
            "ffffffff09000000000010101011212132324333434333242433344333434333432433343344ffff8b0008800000000010000111111112323243333433343433253334334432433343243334ffff0e0880000800080000000010001110122121233334434232433324243334433343433343ffff0e08800008000800000000101000")
    }

    func testSavedPreviewMatchesSampleioAtStoredRateAcrossCheckpoints() throws {
        let input = (0..<259).map { Int16((($0 * 211 + 11) % 16000) - 8000) }
        let mic = try MicSample.encode(input[...], name: "Preview")
        var record = mic.project
        record[24] = 8; record[28] = 160; record[32] = 42
        record[35] = 2; record[12] += 4; record[16] += 4
        record.insert(contentsOf: [0, 0, 0, 128], at: SampleBank.entry)
        record[36] = 0x11; record[37] = 0x2b // 11025 Hz
        record[record.count - 1] |= 0xf0 // Not part of the odd final frame.
        let sample = try Sketch.captured(record, as: .sample)
        let wav = try sample.sampleAudition()
        XCTAssertEqual(wav.prefix(4), Data("RIFF".utf8))
        XCTAssertEqual(wav.le(24), 11025)
        XCTAssertEqual(wav.le(40), 259 * 2)
        XCTAssertEqual(wav.count, 44 + 259 * 2)
        for (frame, expected) in [(0, -11), (1, -41), (8, -6677), (127, 2782), (128, 3042),
                                  (129, 3215), (255, -2131), (256, -2011), (257, -1683), (258, -1584)] {
            XCTAssertEqual(Int(Int16(bitPattern: UInt16(wav.le(44 + frame * 2, 2)))), expected)
        }
        XCTAssertEqual(sample.project, record)
        XCTAssertEqual(try mic.sampleAudition().le(24), 22050)
        record[48] ^= 1 // Valid structure, but a checkpoint disagrees with the stream.
        XCTAssertThrowsError(try Sketch.captured(record, as: .sample).sampleAudition())
    }

    func testFactoryBankSamplesCanPlayAtTheirOwnRates() throws {
        guard let path = ProcessInfo.processInfo.environment["LOOM_FACTORY_BANK"] else {
            throw XCTSkip("Set LOOM_FACTORY_BANK to the standard factory bank")
        }
        let bank = try Data(contentsOf: URL(fileURLWithPath: path))
        let samples = try SampleBank.samples(bank)
        XCTAssertFalse(samples.isEmpty)
        for sample in samples {
            let wav = try sample.sampleAudition()
            XCTAssertEqual(wav.le(24), sample.project.le(36, 2))
            XCTAssertEqual(wav.count, 44 + 2 * sample.project.le(20))
        }
    }

    func testCompactTakeMatchesFilteredSampleioAndPreservesMetadata() throws {
        let ramp = (0..<259).map { Int16((($0 * 211 + 11) % 16000) - 8000) }
        var source = try MicSample.encode(ramp[...], name: "mic 142057").project
        source[32] = 42
        let original = source
        let room = 40 + 8 + 65 // 130 frames, two seek points
        XCTAssertNil(try MicSample.compact(source, fitting: room - 1))
        XCTAssertNil(try MicSample.compact(source, fitting: source.count))
        let compact = try XCTUnwrap(MicSample.compact(source, fitting: room))
        XCTAssertEqual(source, original)
        let result = try Sketch.captured(compact, as: .sample)
        XCTAssertEqual(result.name, "mic 142057")
        XCTAssertEqual(result.sampleDuration, 130.0 / 11025)
        XCTAssertEqual([12, 16, 20, 24, 28, 32, 36, 40, 44].map { compact.le($0) },
                       [48, 40, 130, 0, 0, 42, 11025, 0, 4257775])
        // sampleio.ima_decode → windowed half-band FIR → sampleio.ima_encode.
        XCTAssertEqual(compact.dropFirst(48).map { String(format: "%02x", $0) }.joined(),
            "f7ffffef000110101111212232333443333433f8ff9f00800000010000111011121232422243f9ff0d08000000001000011111112222334333f9ff8f8000000000")
        source[source.count - 1] |= 0xf0 // Odd final frame: ignore the padding nibble.
        XCTAssertEqual(try MicSample.compact(source, fitting: room), compact)
        XCTAssertNil(try MicSample.compact(compact, fitting: 100))
    }

    func testCompactRefusesLoopsCutsUnsupportedRateAndBrokenCheckpoints() throws {
        let source = try MicSample.encode([Int16](repeating: -1200, count: 512)[...], name: "hit").project
        for offset in [28, 34, 36, 38] {
            var unsupported = source
            unsupported[offset] += 1
            XCTAssertNil(try MicSample.compact(unsupported, fitting: 200))
        }
        var sliced = source
        sliced[35] = 2; sliced[12] += 4; sliced[16] += 4
        sliced.insert(contentsOf: [0, 0, 0, 128], at: SampleBank.entry)
        XCTAssertNil(try MicSample.compact(sliced, fitting: 200))
        for offset in [12, 16, 40, 46] {
            var damaged = source
            damaged[offset] ^= 1
            XCTAssertThrowsError(try MicSample.compact(damaged, fitting: 200))
        }
    }

    func testTrimDoesNotAlterSourceAndLowerOctavesSurviveDecimation() throws {
        let x = (0..<44101).map { Float(sin(2 * Double.pi * 440 * Double($0) / 44100)) * 0.6 }
        let draft = try take(x)
        XCTAssertEqual(draft.frames.count, 22051)
        XCTAssertEqual(draft.preview.centiseconds, 100)
        XCTAssertGreaterThan(draft.frames.max()!, 19_000)
        let before = try draft.sketch(name: "mic", trim: 0..<22050)
        let cut = try draft.sketch(name: "mic", trim: 333..<774)
        XCTAssertEqual(cut.sampleDuration, 0.02, accuracy: 0.00001)
        let preview = try draft.audition(trim: 333..<774)
        XCTAssertEqual(preview.le(24), 22_050)
        XCTAssertEqual(preview.le(40), 882)
        XCTAssertEqual(preview.dropFirst(44), draft.frames[333..<774].withUnsafeBytes { Data($0) })
        XCTAssertThrowsError(try draft.audition(trim: 0..<0))
        XCTAssertEqual(cut.project, try MicSample.encode(draft.frames[333..<774], name: "mic").project)
        XCTAssertEqual(before.project, try draft.sketch(name: "mic", trim: 0..<22050).project)
        let ultrasonic = try take((0..<800).map { $0 % 2 == 0 ? 1 : -1 })
        XCTAssertLessThan(ultrasonic.frames[10..<380].map { abs(Int($0)) }.max()!, 100)
    }

    @MainActor func testPartialRecordingSupportsRetryAndNondestructiveRecuts() async throws {
        let source = try take((0..<8192).map { Float(sin(Double($0) / 23)) })
        let session = LiveSampler()
        session.arm()
        XCTAssertTrue(session.capturing)
        session.reset() // Cancel while asking for permission.
        session.started()
        XCTAssertEqual(session.phase, .idle)
        session.arm()
        session.started()
        XCTAssertNotNil(session.meter)
        await session.finish(interrupted: true) { source }.value
        XCTAssertNotNil(session.message)
        XCTAssertEqual(session.phase, .review)
        XCTAssertEqual(session.trim, source.frames.indices)
        XCTAssertNil(session.meter)
        session.trim = 100..<2100
        let error = try XCTUnwrap(session.save { _ in throw SketchError.storage })
        await error.value
        XCTAssertEqual(session.phase, .review)
        XCTAssertNil(session.savedID)
        XCTAssertEqual(session.trim, 100..<2100)
        var items = [Sketch]()
        let save = try XCTUnwrap(session.save { items.append($0) })
        XCTAssertNil(session.save { _ in XCTFail("Duplicate save") })
        await save.value
        XCTAssertEqual(session.phase, .idle)
        XCTAssertEqual(session.savedID, items.first?.id)
        session.trimAgain()
        XCTAssertEqual(session.phase, .review)
        XCTAssertEqual(session.draft?.frames, source.frames)
        session.trim = 2500..<3700 // Outside the first cut, including after a failed copy.
        let second = try XCTUnwrap(session.save { items.append($0) })
        await second.value
        XCTAssertEqual(items.map { $0.project.le(20) }, [2000, 1200])
        XCTAssertNotEqual(items.first?.id, items.last?.id)
        session.arm()
        XCTAssertNil(session.draft)
        await session.finish(interrupted: true) { throw SketchError.invalid }.value
        XCTAssertEqual(session.phase, .idle)
        XCTAssertNil(session.savedID)
        XCTAssertNotNil(session.message)
    }

    func testReservedSectorMarkerIsAvoidedBeforeUpdatingTheIMAPredictor() throws {
        var samples = [Int16](repeating: 0, count: 8192)
        let audio = 40 + 4 * 64, frame = (0xf06 - 8 - audio) * 2
        // Starting from silence, codes 1,4,4,5 would form the reserved pair 41 54.
        samples[frame..<(frame + 4)] = [1, 8, 17, 31]
        let protected = try MicSample.encode(samples[...], name: "test")
        XCTAssertEqual(Array(protected.project[0xefe..<0xf00]), [0x41, 0x44])
        samples[frame + 3] = 30 // Code 4 directly, so the resulting checkpoints should match.
        XCTAssertEqual(try MicSample.encode(samples[...], name: "test").project, protected.project)
    }

    func testLimitsAndInvalidBuffers() throws {
        XCTAssertThrowsError(try take([]))
        XCTAssertThrowsError(try take([.nan]))
        XCTAssertThrowsError(try take([1], rate: 48000))
        let n = MicSample.seconds * 44_100
        XCTAssertThrowsError(try take(Array(repeating: 0, count: n + 1)))
        let draft = try take(Array(repeating: 0, count: n))
        XCTAssertThrowsError(try draft.sketch(name: "mic", trim: 2..<2))
        XCTAssertThrowsError(try draft.sketch(name: "mic", trim: -1..<1))
        XCTAssertThrowsError(try draft.sketch(name: "mic", trim: 0..<(draft.frames.count + 1)))
        let full = try draft.sketch(name: "mic", trim: draft.frames.indices)
        XCTAssertEqual(full.sampleDuration, Double(MicSample.seconds))
        XCTAssertLessThan(full.project.count + 8, 96 * 1024)
    }
}
