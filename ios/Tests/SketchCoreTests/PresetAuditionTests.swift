import Dispatch
import Foundation
import XCTest
import CLoomDSP
@testable import SketchCore

final class PresetAuditionTests: XCTestCase {
    private func sound(_ name: String = "Studio Tine") throws -> Sketch {
        try XCTUnwrap(CatalogPreset.bundled.first { $0.sketch.name == name }?.sketch)
    }

    private func changed(_ original: Sketch, _ changes: [Int: UInt8]) throws -> Sketch {
        var bytes = original.project
        for (offset, value) in changes { bytes[offset] = value }
        return try Sketch.captured(bytes, as: .preset)
    }

    // LFAV v1: four sixteenths, one sparse step. Keep the outer checksum
    // valid even for bad event data so these exercise the sequencer adapter.
    private func melody(step: UInt8 = 0, note: UInt8 = 60, scale: UInt8 = 1) throws -> Sketch {
        var bytes = Data([76, 70, 65, 86, 1, 1, 52, 0, 65] + Array(repeating: 0, count: 15))
        bytes.append(contentsOf: [4, scale, 0, 100, 100, 0, 0, 0, 1, 0, 0])
        bytes.append(contentsOf: [step, note, 0, 0, 0, 100, 0, 0, 0, 0, 0, 0, 0])
        var hash = UInt32(Sketch.favoriteHash(bytes)).littleEndian
        withUnsafeBytes(of: &hash) { bytes.append(contentsOf: $0) }
        return try Sketch.captured(bytes, as: .sequence)
    }

    func testMelodicLoopUsesPatternTimingAndRests() throws {
        let preset = try sound()
        let pcm = try PresetAudition.render(preset, sequence: melody(step: 2))
        XCTAssertEqual(pcm.count, 22_050, accuracy: 1)
        XCTAssertTrue(pcm.prefix(11_020).allSatisfy { $0 == 0 })
        XCTAssertTrue(pcm.dropFirst(11_025).contains { abs($0) > 0.01 })
        XCTAssertEqual(pcm.last, 0)
        let longer = try PresetAudition.render(preset, sequence: melody(scale: 2))
        XCTAssertEqual(longer.count, 44_100, accuracy: 1)
        XCTAssertThrowsError(try PresetAudition.render(preset, sequence: melody(note: 0)))
        XCTAssertThrowsError(try PresetAudition.render(preset, sequence: melody(note: 255)))
        XCTAssertThrowsError(try PresetAudition.render(preset, sequence: melody(scale: 79)))
    }

    func testEntireOfflineCatalogIsAudibleAndBounded() throws {
        let catalog = CatalogPreset.bundled
        XCTAssertFalse(catalog.isEmpty)
        var engines = Set<String>()
        for entry in catalog {
            if loom_has_gpl_engines() == 0, entry.sketch.presetEngine == "Acid" {
                XCTAssertNotNil(PresetAudition.unavailableReason(entry.sketch), entry.id)
                continue
            }
            XCTAssertNil(PresetAudition.unavailableReason(entry.sketch), entry.id)
            let pcm = try PresetAudition.render(entry.sketch, note: 60)
            XCTAssertEqual(pcm.count, 44_100, entry.id)
            XCTAssertEqual(pcm.first, 0, entry.id)
            XCTAssertEqual(pcm.last, 0, entry.id)
            XCTAssertTrue(pcm.allSatisfy { $0.isFinite && abs($0) <= 0.551 }, entry.id)
            XCTAssertTrue(pcm.contains { abs($0) > 0.001 }, entry.id)
            engines.insert(try XCTUnwrap(entry.sketch.presetEngine))
        }
        XCTAssertTrue(engines.isSuperset(of: ["Jacquard", "Rayon", "Sample", "Slice", "Tulle"]))
        XCTAssertEqual(engines.contains("Acid"), loom_has_gpl_engines() != 0)
    }

    func testPhraseTimingAndOctaveFollowThePlayingKeys() throws {
        let melody = PresetPhrase.melody, chords = PresetPhrase.chords
        XCTAssertEqual(melody.notes(at: 0, base: 60), [60])
        XCTAssertEqual(melody.notes(at: 3.0 / 16, base: 48), [55])
        XCTAssertEqual(chords.notes(at: 0, base: 60), [60, 64, 69])
        XCTAssertEqual(chords.notes(at: 0.25, base: 48), [48, 53, 57])
        XCTAssertEqual(chords.notes(at: 0.99, base: 60), [60, 64, 67])
        XCTAssertEqual(chords.notes(at: 1, base: 60), [])
        let tine = try sound()
        let line = try melody.render(tine, base: 60)
        let single = try PresetAudition.render(tine, note: 60)
        let gain = line.prefix(22050).max()! / single.prefix(22050).max()!
        XCTAssertGreaterThan(gain, 0)
        XCTAssertEqual(line[1000], single[1000] * gain, accuracy: 0.00001)
        XCTAssertNotEqual(line, try melody.render(tine, base: 48))
        XCTAssertNotEqual(line, try chords.render(tine, base: 60))
        XCTAssertNotEqual(line, try melody.render(sound("Steinway B"), base: 60))
        XCTAssertThrowsError(try chords.render(tine, base: Int.max))
        XCTAssertThrowsError(try melody.render(changed(tine, [16: 9, 17: 9]), base: 60))
    }

    func testPhrasesAreAudibleAndLoopCleanly() throws {
        for preset in try [sound(), sound("Steinway B"), sound("Tulle")] {
            for phrase in PresetPhrase.allCases {
                for base in [48, 60] {
                    let pcm = try phrase.render(preset, base: base)
                    XCTAssertEqual(pcm.count, 4 * ListeningPCM.rate)
                    XCTAssertEqual(pcm.first, 0)
                    XCTAssertEqual(pcm.last, 0)
                    XCTAssertTrue(pcm.allSatisfy { $0.isFinite && abs($0) <= 0.551 })
                    for start in stride(from: 0, to: pcm.count, by: ListeningPCM.rate) {
                        XCTAssertTrue(pcm[start..<(start + ListeningPCM.rate)].contains { abs($0) > 0.001 })
                    }
                }
            }
        }
    }

    func testNoteAndRealPatchFieldsAffectAudioButNameDoesNot() throws {
        let tine = try sound()
        let original = try PresetAudition.render(tine, note: 60)
        let octave = try PresetAudition.render(tine, note: 72)
        let renamed = try changed(tine, [4: 65])
        XCTAssertTrue(original == (try PresetAudition.render(renamed, note: 60)))
        XCTAssertTrue(original != octave)
        // TP_RDEPTH lives past the contiguous parameter block, in PS_X.
        let deeper = try changed(tine, [65: 110])
        XCTAssertTrue(original != (try PresetAudition.render(deeper, note: 60)))
        XCTAssertTrue(original[25_000...].contains { abs($0) > 0.0001 }, "release after note-off")
        let piano = try sound("Steinway B")
        let otherSample = try changed(piano, [18: 5])
        XCTAssertTrue(try PresetAudition.render(piano, note: 60) != PresetAudition.render(otherSample, note: 60))
    }

    func testNoSubstituteSoundsOrSilentBuffers() throws {
        let preset = try sound()
        for (edits, reason): ([Int: UInt8], String) in [
            ([16: 8, 17: 8], "kit"), ([16: 9, 17: 9], "MIDI"), ([16: 14, 17: 14], "SD card"),
            ([16: 2, 17: 2, 18: 9], "wavetable"), ([16: 6, 17: 6, 18: 18], "sample"),
            ([16: 11, 17: 11, 18: 30], "sample"), ([16: 7, 17: 7, 18: 12, 19: 4], "slice"),
            ([25: 0], "silent")
        ] {
            let bad = try changed(preset, edits)
            XCTAssertTrue(try XCTUnwrap(PresetAudition.unavailableReason(bad)).contains(reason))
            XCTAssertThrowsError(try PresetAudition.render(bad, note: 60))
        }
        // An active LFO can modulate volume, so the renderer must check the
        // actual PCM too. Here the LFO moves the filter, not the zero volume.
        let silent = try changed(preset, [25: 0, 41: 1, 44: 2])
        XCTAssertThrowsError(try PresetAudition.render(silent, note: 60)) { error in
            XCTAssertTrue(error.localizedDescription.contains("silent"))
        }
    }

    func testRejectsInvalidPayloadsAndNotes() throws {
        let preset = try sound()
        for note in [Int.min, -1, 128, Int.max] {
            XCTAssertThrowsError(try PresetAudition.render(preset, note: note))
        }
        var project = preset
        project.type = .project
        var wrongFormat = preset.project
        wrongFormat[0] = 20
        var invalid = [project, try changed(preset, [16: 255]), try changed(preset, [17: 3]),
                       try changed(preset, [47: 255]), try changed(preset, [83: 255])]
        for data in [Data(), preset.project.dropLast(), wrongFormat, preset.project] {
            invalid.append(Sketch(id: UUID(), captured: Date(), tempo: 0, name: "", favorite: false,
                                  project: data, checksum: Project.checksum(data) ^ (data == preset.project ? 1 : 0),
                                  type: .preset))
        }
        for item in invalid {
            XCTAssertNotNil(PresetAudition.unavailableReason(item))
            XCTAssertThrowsError(try PresetAudition.render(item, note: 60))
        }
    }

    func testConcurrentCallsDoNotShareVoiceOrEffectTails() throws {
        let presets = try [sound("Steinway B"), sound("Tulle"), sound("Lace Piano"), sound()]
        let expected = try presets.enumerated().map { try PresetAudition.render($1, note: 57 + $0) }
        DispatchQueue.concurrentPerform(iterations: 24) { i in
            let k = i % presets.count
            XCTAssertNil(PresetAudition.unavailableReason(presets[k]))
            let pcm = try? PresetAudition.render(presets[k], note: 57 + k)
            XCTAssertTrue(pcm == expected[k], presets[k].name)
        }
    }
}
