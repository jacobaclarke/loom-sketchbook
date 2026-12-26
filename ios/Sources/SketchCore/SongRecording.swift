import Foundation

/// One file per performance. No slot, autosave revision or display name in the key.
public struct SongRecording: Identifiable, Equatable, Sendable {
    public let id: URL
    public let song: Int
    public let date: Date
    public let seconds: Double
}

public struct SongRecordings: Sendable {
    private let directory: URL
    public init(directory: URL) { self.directory = directory }

    public func start(song: Int, rate: Int) throws -> SongMix {
        guard (1...0x0fffffff).contains(song), (8000...192000).contains(rate) else { throw SketchError.invalid }
        let folder = directory.appendingPathComponent(String(song), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try SongMix(folder: folder, rate: rate)
    }

    public func read() throws -> [SongRecording] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return [] }
        var items = [SongRecording]()
        for folder in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            guard let song = Int(folder.lastPathComponent), (1...0x0fffffff).contains(song) else { continue }
            let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .creationDateKey])
            for file in files where file.pathExtension == "wav" {
                let info = try file.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
                guard let bytes = info.fileSize, bytes > 44, let date = info.creationDate,
                      let rate = Int(file.deletingPathExtension().lastPathComponent.split(separator: "-").last ?? ""),
                      (8000...192000).contains(rate) else { continue }
                items.append(SongRecording(id: file, song: song, date: date, seconds: Double(bytes - 44) / (4 * Double(rate))))
            }
        }
        return items.sorted { $0.date > $1.date }
    }
}

/// The FM-1 sends the master *before* adding USB playback. Sum that pair and
/// the phone's post-FX CLIPS bus once, without routing input back to output.
/// Both taps share one hardware clock. Align their first timestamps, then count
/// frames (callback sizes and delivery order need not agree). Two seconds of
/// skew is a failed tap, not a reason to grow the buffer for the whole song.
public final class SongMix: @unchecked Sendable {
    public enum Source: Int, Sendable { case master, clips }
    public struct Meter: Sendable {
        public let seconds: Double
        public let peak: Float
        public let failed: Bool
    }
    public let rate: Int
    private let lock = NSLock()
    private let url: URL
    private var file: FileHandle?
    private var origin: Double?
    private var heads: [Int?] = [nil, nil]
    private var ring: [Float]
    private var written = 0
    private var peak: Float = 0
    private var failed = false

    fileprivate init(folder: URL, rate: Int) throws {
        self.rate = rate
        ring = Array(repeating: 0, count: rate * 4)
        url = folder.appendingPathComponent("LOOM-\(UUID().uuidString)-\(rate).partial")
        try ListeningPCM.wavHeader(bytes: 0, rate: rate, channels: 2).write(to: url, options: .withoutOverwriting)
        file = try FileHandle(forWritingTo: url)
        try file?.seek(toOffset: 44)
    }

    public func meter() -> Meter {
        lock.lock(); defer { peak = 0; lock.unlock() }
        return Meter(seconds: Double(written) / Double(rate), peak: peak, failed: failed)
    }

    public func fail() { lock.lock(); failed = true; lock.unlock() }

    public func append(_ source: Source, at time: Double, left: UnsafeBufferPointer<Float>, right: UnsafeBufferPointer<Float>) {
        lock.lock(); defer { lock.unlock() }
        guard file != nil, !failed else { return }
        if origin == nil { origin = time }
        let delta = time - (origin ?? time)
        guard left.count == right.count, !left.isEmpty, time.isFinite,
              heads[source.rawValue] != nil || abs(delta) < 2 else { failed = true; return }
        let start = heads[source.rawValue] ?? Int((delta * Double(rate)).rounded())
        let end = start + left.count
        guard end - written <= ring.count / 2 else { failed = true; return }
        for i in left.indices where start + i >= written {
            let p = (start + i) * 2 % ring.count
            ring[p] += left[i]
            ring[p + 1] += right[i]
        }
        heads[source.rawValue] = end
        if let a = heads[0], let b = heads[1] {
            do { try flush(to: min(a, b)) } catch { failed = true }
        }
    }

    private func flush(to end: Int) throws {
        guard end > written, let file else { return }
        guard end <= (Int(UInt32.max) - 36) / 4 else { throw SketchError.invalid }
        var pcm = [Int16]()
        pcm.reserveCapacity((end - written) * 2)
        for i in (written * 2)..<(end * 2) {
            let p = i % ring.count, value = ring[p]
            ring[p] = 0
            guard value.isFinite else { throw SketchError.invalid }
            peak = max(peak, abs(value))
            pcm.append(Int16(max(-32768, min(32767, (value * 32768).rounded()))).littleEndian)
        }
        try pcm.withUnsafeBytes { try file.write(contentsOf: $0) }
        written = end
    }

    /// Keep complete frames on interruption. Only finalized WAVs enter the library.
    public func finish() throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let file else { return false }
        self.file = nil
        defer { try? file.close() }
        guard written > 0 else { try FileManager.default.removeItem(at: url); return false }
        try file.truncate(atOffset: UInt64(44 + written * 4))
        try file.seek(toOffset: 0)
        try file.write(contentsOf: ListeningPCM.wavHeader(bytes: written * 4, rate: rate, channels: 2))
        try file.close()
        try FileManager.default.moveItem(at: url, to: url.deletingPathExtension().appendingPathExtension("wav"))
        return true
    }
}
