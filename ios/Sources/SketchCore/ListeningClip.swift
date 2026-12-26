import Foundation

/// Bounded PCM for local listening. This never writes a recording, a kit or a preset.
public enum ListeningPCM {
    public static let rate = 44_100

    static func quantize(_ pcm: UnsafeBufferPointer<Float>) throws -> [Int16] {
        guard !pcm.isEmpty, pcm.count <= rate * 60 else { throw SketchError.invalid }
        return try pcm.map { value in
            guard value.isFinite else { throw SketchError.invalid }
            return Int16(max(-32768, min(32767, (value * 32768).rounded())))
        }
    }

    public static func note(_ pcm: [Float]) throws -> Data {
        let samples = try pcm.withUnsafeBufferPointer { try quantize($0) }
        return wav(samples[...], rate: rate)
    }

    static func wav(_ pcm: ArraySlice<Int16>, rate: Int) -> Data {
        var wav = wavHeader(bytes: pcm.count * 2, rate: rate, channels: 1)
        pcm.withUnsafeBytes { wav.append(contentsOf: $0) } // little-endian on iPhone
        return wav
    }

    static func wavHeader(bytes size: Int, rate: Int, channels: Int) -> Data {
        var wav = Data("RIFF".utf8)
        func word(_ n: Int) {
            withUnsafeBytes(of: UInt32(n).littleEndian) { wav.append(contentsOf: $0) }
        }
        word(36 + size)
        wav.append(contentsOf: "WAVEfmt ".utf8)
        word(16); word(channels << 16 | 1) // PCM
        word(rate); word(rate * channels * 2); word(16 << 16 | channels * 2)
        wav.append(contentsOf: "data".utf8)
        word(size)
        return wav
    }
}

/// Decode once. Each trim move copies just the selected PCM, not the source file.
public struct ListeningClip: Sendable {
    private let samples: [Int16]
    public let preview: ClipPreview
    public private(set) var trim: Range<Int>
    public let reversed: Bool
    public var frames: Int { samples.count }
    public var selection: Range<Double> {
        Double(trim.lowerBound) / Double(frames)..<Double(trim.upperBound) / Double(frames)
    }

    public init(mono: UnsafeBufferPointer<Float>, sound: ClipCommand? = nil) throws {
        var pcm = try ListeningPCM.quantize(mono)
        preview = ClipPreview(samples: mono, sampleRate: ListeningPCM.rate)
        reversed = sound?.mode == .reverse
        if reversed { pcm.reverse() }
        samples = pcm
        trim = sound?.trim(frames: mono.count) ?? 0..<mono.count
    }

    public mutating func move(start: Bool, to frame: Int) {
        if start { trim = min(trim.upperBound - 1, max(0, frame))..<trim.upperBound }
        else { trim = trim.lowerBound..<max(trim.lowerBound + 1, min(frames, frame)) }
    }

    /// C4 is the source take. A higher key shortens the take as on a sampler.
    public func audio(note: Int) throws -> Data {
        guard (48...72).contains(note) else { throw SketchError.invalid }
        let rate = Double(ListeningPCM.rate) * pow(2, Double(note - 60) / 12)
        let range = reversed ? (frames - trim.upperBound)..<(frames - trim.lowerBound) : trim
        return ListeningPCM.wav(samples[range], rate: Int(rate.rounded()))
    }
}
