import CLoomDSP
import Foundation

/// Ephemeral snapshots only. Kits have no corresponding savable Sketch kind.
public enum PreviewSound {
    case preset(Sketch), kit(Data)
    static let kitLength = 16 + Int(LOOM_KIT_BYTES)
}

/// Offline LOOM voice preview. No MIDI, hardware, network or audio session required.
public enum PresetAudition {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Fast format and resource check. A particular note may still render silently.
    public static func unavailableReason(_ preset: Sketch) -> String? {
        reason(preset, note: 60, output: nil)
    }

    /// One second of mono 44,100 Hz PCM, including note-off and release.
    /// Synchronous and thread-safe; call off the main and realtime audio threads.
    public static func render(_ preset: Sketch, note: Int) throws -> [Float] {
        var samples = [Float](repeating: 0, count: Int(LOOM_AUDITION_FRAMES))
        try samples.withUnsafeMutableBufferPointer { output in
            if let message = reason(preset, note: note, output: output) {
                throw Failure(message: message)
            }
        }
        return samples
    }

    /// Render the saved melodic pattern with a snapshot of the selected track.
    public static func render(_ preset: Sketch, sequence: Sketch) throws -> [Float] {
        try render(.preset(preset), sequence: sequence)
    }

    public static func render(_ sound: PreviewSound, sequence: Sketch) throws -> [Float] {
        guard sequence.kind == .sequence, sequence.project.startIndex == 0,
              (try? sequence.validate()) != nil else { throw Failure(message: "Choose an intact sequence.") }
        let data: Data
        switch sound {
        case .kit(let kit) where sequence.isDrumSequence:
            guard kit.count == PreviewSound.kitLength, kit.starts(with: [21, 0, 0, 0]) else {
                throw Failure(message: "Expected a format 21 drum kit.")
            }
            data = kit
        case .preset(let preset) where !sequence.isDrumSequence:
            if let problem = unavailableReason(preset) { throw Failure(message: problem) }
            data = preset.project
        default: throw Failure(message: "Select a matching drum or melodic track.")
        }
        try Task.checkCancellation()
        var count = 0
        var samples = [Float](repeating: 0, count: Int(LOOM_SEQUENCE_MAX_FRAMES))
        let result = data.withUnsafeBytes { raw in
            sequence.project.withUnsafeBytes { record in
                loom_sequence(raw.bindMemory(to: UInt8.self).baseAddress?.advanced(by: 16), raw.count - 16,
                              record.bindMemory(to: UInt8.self).baseAddress, record.count,
                              &samples, Int(LOOM_SEQUENCE_MAX_FRAMES), &count)
            }
        }
        if sequence.isDrumSequence {
            if result == LOOM_SAMPLE { throw Failure(message: "This kit needs a sample outside the factory bank.") }
            if result == LOOM_INVALID { throw Failure(message: "Invalid drum kit. Read the kit again.") }
        }
        if result == LOOM_SILENT { throw Failure(message: "No audible notes in this pass.") }
        if let problem = message(result) { throw Failure(message: problem) }
        try Task.checkCancellation()
        samples.removeLast(samples.count - count)
        return samples
    }

    private static func reason(_ preset: Sketch, note: Int, output: UnsafeMutableBufferPointer<Float>?) -> String? {
        guard (0...127).contains(note) else { return "Choose a MIDI note from 0 to 127." }
        guard preset.kind == .preset else { return "Only LOOM presets can be previewed." }
        guard preset.project.startIndex == 0, preset.project.count == 97,
              (try? preset.validate()) != nil else { return "Expected an intact LOOM format 21 preset." }
        // Skip the 4-byte format and 12-byte name, not the outer engine byte.
        let result = preset.project.withUnsafeBytes { raw in
            let sound = raw.bindMemory(to: UInt8.self).baseAddress?.advanced(by: 16)
            return loom_audition(sound, raw.count - 16, Int32(note), output?.baseAddress, output?.count ?? 0)
        }
        return message(result)
    }

    private static func message(_ result: loom_result) -> String? {
        switch result {
        case LOOM_PATTERN: return "This sequence has invalid pattern data."
        case LOOM_OK: return nil
        case LOOM_ENGINE: return "This LOOM engine isn’t supported."
        case LOOM_MIDI: return "MIDI presets need an external instrument."
        case LOOM_KIT: return "A drum kit needs its separate kit data."
        case LOOM_MULTI: return "Multi needs the instrument on LOOM’s SD card."
        case LOOM_SAMPLE: return "This preset needs a sample outside the factory bank."
        case LOOM_TABLE: return "This preset needs a custom wavetable from LOOM."
        case LOOM_CUTS: return "This preset needs custom slice points from LOOM."
        case LOOM_SILENT: return "This sound is silent at its current settings."
        case LOOM_ABSENT: return "Acid and 909 sounds play on LOOM; Sketchbook can’t preview them."
        case LOOM_INVALID: return "This preset has invalid sound parameters."
        default: return "LOOM couldn’t render this sound safely."
        }
    }
}
