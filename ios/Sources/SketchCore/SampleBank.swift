import Foundation

extension Data {
    // Call only after bounding the whole record (including any variable offsets).
    func le(_ at: Int, _ width: Int = 4) -> Int {
        self[at..<(at + width)].reversed().reduce(0) { ($0 << 8) | Int($1) }
    }
    func label(_ at: Int, _ width: Int) -> String {
        String(decoding: self[at..<(at + width)].prefix { (32..<127).contains($0) }, as: UTF8.self)
    }
}

/// A bank can contain multiple copies of the same record. Compare complete
/// normalized records, not just names, audio duration, or a short checksum.
public struct SampleImport {
    public struct Entry: Identifiable {
        public let sample: Sketch
        public let saved: Sketch?
        public var id: UUID { sample.id }
    }
    public let entries: [Entry]

    public init(bank: [Sketch], library: [Sketch]) {
        var existing = [Data: Sketch](), seen = Set<Data>()
        for item in library where item.kind == .sample && existing[item.project] == nil {
            existing[item.project] = item
        }
        entries = bank.compactMap { item in
            guard item.kind == .sample, seen.insert(item.project).inserted else { return nil }
            return Entry(sample: item, saved: existing[item.project])
        }
    }
}

/// tools/sampleio.py LSMP v3. Keep the compressed audio, loops, root, slice
/// points and checkpoints intact when transferring samples.
enum SampleBank {
    static let capacity = 200 * 1024
    static let header = 2048, entry = 40

    static func samples(_ bank: Data, userOnly: Bool = false) throws -> [Sketch] {
        guard Kind.sample.accepts(bank.count), bank.starts(with: [76,83,77,80,3,0]),
              (1...46).contains(bank[6]), [capacity, capacity + 16384].contains(bank.le(16)),
              bank.le(8) == bank.count - header,
              Int(Project.checksum(bank.dropFirst(header))) == bank.le(12) else { throw SketchError.invalid }
        var items: [Sketch] = []
        for i in 0..<Int(bank[6]) {
            let start = 64 + i * entry
            var record = bank.subdata(in: start..<(start + entry))
            if record[33] & 2 != 0 { continue } // Wavetable, not a sample.
            if userOnly && record[33] & 1 != 0 { continue }
            let ck = record.le(16), adp = record.le(12), frames = record.le(20)
            let cuts = (Int(record[35]) * 2 + 3) & ~3
            let ckEnd = ck + ((frames + 127) / 128) * 4, end = adp + (frames + 1) / 2
            guard ck >= header + cuts, ck % 4 == 0, ckEnd <= bank.count,
                  adp >= header, end <= bank.count else { throw SketchError.invalid }
            record[33] = 0 // A factory sound returns as a new user sample.
            for (offset, value) in [(16, entry + cuts), (12, entry + cuts + ckEnd - ck)] {
                for k in 0..<4 { record[offset + k] = UInt8(truncatingIfNeeded: value >> (8 * k)) }
            }
            record.append(bank[(ck - cuts)..<ckEnd])
            record.append(bank[adp..<end])
            items.append(try Sketch.captured(record, as: .sample))
        }
        guard userOnly || !items.isEmpty else { throw SketchError.target }
        return items
    }

    static func validate(_ data: Data) throws {
        guard data.count > entry else { throw SketchError.invalid }
        let n = data.le(20), cuts = Int(data[35]), ck = entry + ((2 * cuts + 3) & ~3)
        let adp = ck + ((n + 127) / 128) * 4
        guard n > 0, data.le(16) == ck, data.le(12) == adp, adp + (n + 1) / 2 == data.count,
              data.le(24) <= data.le(28), data.le(28) <= n, data[32] < 128, data[33] == 0,
              data[34] <= 16, cuts != 1, cuts <= 32, (4000...48000).contains(data.le(36, 2)) else {
            throw SketchError.invalid
        }
    }
}

extension Sketch {
    /// Listen to the stored waveform once, at its recorded rate. Root key,
    /// loop points, and slice markers are for the instrument, not this preview.
    public func sampleAudition() throws -> Data {
        guard kind == .sample, project.count <= SampleBank.capacity else { throw SketchError.invalid }
        try SampleBank.validate(project)
        let pcm = try MicSample.decode(project)
        return ListeningPCM.wav(pcm[...], rate: project.le(36, 2))
    }
}
