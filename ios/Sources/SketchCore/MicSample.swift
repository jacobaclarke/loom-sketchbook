import Foundation

/// A short mono take, distinct from a CLIPS recording. Keep the full take
/// until Save so moving a trim point never re-encodes compressed audio.
public struct MicSample: Sendable {
    public static let rate = 22_050
    public static let seconds = 8
    public let frames: [Int16]
    public let preview: ClipPreview

    /// 2:1 decimation from the CLIPS mic format. A windowed half-band filter
    /// removes the upper octave before decimating. No automatic gain changes.
    private static let taps: [Float] = stride(from: 1, through: 15, by: 2).map { k in
        let angle = Double(k) * .pi
        return Float(sin(angle / 2) * (0.54 + 0.46 * cos(angle / 16)) / angle)
    }

    public init(mono: UnsafeBufferPointer<Float>, rate: Int) throws {
        guard rate == 2 * Self.rate, (1...rate * Self.seconds).contains(mono.count),
              mono.allSatisfy(\.isFinite) else { throw SketchError.invalid }
        preview = ClipPreview(samples: mono, sampleRate: rate)
        frames = Self.decimate(mono)
    }

    private static func decimate(_ mono: UnsafeBufferPointer<Float>) -> [Int16] {
        var pcm = [Int16]()
        pcm.reserveCapacity((mono.count + 1) / 2)
        for i in stride(from: 0, to: mono.count, by: 2) {
            var x = mono[i] * 0.5
            for (j, weight) in Self.taps.enumerated() {
                let d = 2 * j + 1
                if i >= d { x += weight * mono[i - d] }
                if i + d < mono.count { x += weight * mono[i + d] }
            }
            pcm.append(Int16(max(-32768, min(32767, (x * 32768).rounded()))))
        }
        return pcm
    }

    private func selection(_ trim: Range<Int>) throws -> ArraySlice<Int16> {
        guard !trim.isEmpty, trim.lowerBound >= 0, trim.upperBound <= frames.count else { throw SketchError.invalid }
        return frames[trim]
    }

    public func sketch(name: String, trim: Range<Int>) throws -> Sketch {
        try Self.encode(selection(trim), name: name)
    }

    /// A bounded in-memory PCM preview. Don't rely on a UI timer to stop a short hit.
    public func audition(trim: Range<Int>) throws -> Data {
        ListeningPCM.wav(try selection(trim), rate: Self.rate)
    }

    /// Relative LSMP v3 record, like SampleBank.samples. One checkpoint
    /// precedes each block of 128 frames, even for a partial final block.
    static func encode(_ samples: ArraySlice<Int16>, name: String) throws -> Sketch {
        guard (1...rate * seconds).contains(samples.count) else { throw SketchError.invalid }
        let label = name.utf8.filter { (32...126).contains($0) }.prefix(11)
        guard !label.isEmpty else { throw SketchError.invalid }
        var header = Data(repeating: 0, count: SampleBank.entry)
        header.replaceSubrange(0..<label.count, with: label)
        header[32] = 60 // C4, one-shot, no slices or loop
        return try Sketch.captured(record(samples, header: header, rate: rate), as: .sample)
    }

    /// Only for a refused track transfer. Never rewrite the library entry,
    /// guess loop/slice points or repeatedly halve an already compact take.
    static func compact(_ source: Data, fitting available: Int) throws -> Data? {
        try SampleBank.validate(source)
        let frames = source.le(20), count = (frames + 1) / 2
        guard source.count > available, frames <= rate * seconds, source.le(36) == rate,
              source.le(24) == 0, source.le(28) == 0, source[34] == 0, source[35] == 0,
              audioOffset(count) + (count + 1) / 2 <= available else { return nil }

        let samples = try decode(source)
        let mono = samples.map { Float($0) / 32768 }
        // Same anti-aliasing and marker-safe encoder as a fresh mic take.
        let pcm = mono.withUnsafeBufferPointer(decimate)
        return record(pcm[...], header: source.prefix(SampleBank.entry), rate: rate / 2)
    }

    /// Call after validating the relative LSMP record. Its checkpoints must
    /// agree with the continuous stream, including those after a slice table.
    static func decode(_ source: Data) throws -> [Int16] {
        let frames = source.le(20), audio = source.le(12), checkpoints = source.le(16)
        var state = IMA(), pcm = [Int16]()
        pcm.reserveCapacity(frames)
        for i in 0..<frames {
            if i % 128 == 0, source.le(checkpoints + i / 128 * 4) != state.checkpoint {
                throw SketchError.invalid
            }
            let code = Int(source[audio + i / 2]) >> (4 * (i & 1)) & 15
            state.advance(code)
            pcm.append(Int16(state.pred))
        }
        return pcm
    }

    private static func audioOffset(_ n: Int) -> Int { SampleBank.entry + 4 * ((n + 127) / 128) }

    private static func record(_ samples: ArraySlice<Int16>, header: Data, rate: Int) -> Data {
        let n = samples.count, audio = audioOffset(n)
        var record = header
        record.count = audio + (n + 1) / 2
        func put(_ offset: Int, _ value: Int) {
            for k in 0..<4 { record[offset + k] = UInt8(truncatingIfNeeded: value >> (8 * k)) }
        }
        put(12, audio); put(16, SampleBank.entry); put(20, n); put(36, rate)
        var state = IMA()
        for (i, sample) in samples.enumerated() {
            if i % 128 == 0 { put(SampleBank.entry + i / 128 * 4, state.checkpoint) }
            let step = steps[state.index], error = Int(sample) - state.pred
            var code = error < 0 ? 8 : 0, left = abs(error)
            for shift in 0...2 where left >= step >> shift {
                code |= 4 >> shift
                left -= step >> shift
            }
            let offset = audio + i / 2
            // sk_sample_page forbids a loader mark ("AT") at sector byte
            // 0xf06, including the 8-byte prefix. Adjust one magnitude bit
            // before updating the predictor so all later seeks still agree.
            if i % 2 == 1, (offset + 8) % 4096 == 0xf07, record[offset - 1] == 0x41,
               record[offset] == 4, code == 5 { code = 4 }
            record[offset] |= UInt8(code << (4 * (i & 1)))
            state.advance(code)
        }
        return record
    }

    private struct IMA {
        var pred = 0, index = 0
        var checkpoint: Int { (pred & 0xffff) | (index << 16) }

        mutating func advance(_ code: Int) {
            let step = steps[index]
            var delta = step >> 3
            for shift in 0...2 where code & (4 >> shift) != 0 { delta += step >> shift }
            pred = max(-32768, min(32767, pred + (code & 8 != 0 ? -delta : delta)))
            index = max(0, min(88, index + changes[code & 7]))
        }
    }

    // Standard IMA tables, matching tools/sampleio.py and dsp/sample.c.
    private static let changes = [-1, -1, -1, -1, 2, 4, 6, 8]
    private static let steps = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
        50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143, 157, 173, 190, 209, 230,
        253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963,
        1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024,
        3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493,
        10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623,
        27086, 29794, 32767
    ]
}
