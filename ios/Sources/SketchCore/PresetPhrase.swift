import Foundation

/// Two bars at 120 BPM. The player and the key lights share the same eighth-note grid.
public enum PresetPhrase: CaseIterable, Sendable {
    case melody, chords

    private static let stepFrames = ListeningPCM.rate / 4
    private static let steps = 16
    private typealias Hit = (step: Int, offsets: [Int])

    private var hits: [Hit] {
        switch self {
        case .melody:
            return [(0, [0]), (2, [4]), (3, [7]), (5, [9]), (6, [7]),
                    (8, [4]), (10, [2]), (11, [4]), (12, [0])]
        case .chords:
            // Am – F – G – C, voiced within the displayed octave.
            return [(0, [0, 4, 9]), (4, [0, 5, 9]), (8, [2, 7, 11]), (12, [0, 4, 7])]
        }
    }

    public func notes(at progress: Double, base: Int) -> [Int] {
        guard (0..<1).contains(progress) else { return [] }
        let step = Int(progress * Double(Self.steps))
        guard let hit = hits.last(where: { $0.step <= step }) else { return [] }
        return hit.offsets.map { base + $0 }
    }

    /// Render each distinct pitch once. Overlap the DSP's own release tails in
    /// one buffer so repeats stay in time even when the UI thread is busy.
    public func render(_ preset: Sketch, base: Int) throws -> [Float] {
        guard base == 48 || base == 60 else { throw SketchError.invalid }
        var mix = [Float](repeating: 0, count: Self.steps * Self.stepFrames)
        var voices = [Int: [Float]]()
        for hit in hits {
            let start = hit.step * Self.stepFrames
            let accent: Float = hit.step.isMultiple(of: 4) ? 1 : 0.8
            for offset in hit.offsets {
                try Task.checkCancellation()
                if voices[offset] == nil {
                    voices[offset] = try PresetAudition.render(preset, note: base + offset)
                }
                guard let voice = voices[offset], start + voice.count <= mix.count else { throw SketchError.invalid }
                for i in voice.indices { mix[start + i] += voice[i] * accent }
            }
        }
        // Match the single-note renderer's headroom without clipping chords.
        let peak = mix.reduce(Float.zero) { max($0, abs($1)) }
        let rms = (mix.reduce(Float.zero) { $0 + $1 * $1 } / Float(mix.count)).squareRoot()
        guard peak > 0, rms > 0 else { throw SketchError.invalid }
        let gain = min(1, 0.55 / peak, 0.12 / rms)
        return mix.map { $0 * gain }
    }
}
