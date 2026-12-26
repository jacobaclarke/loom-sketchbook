import Foundation

/// The recorder rolls continuously. The FM-1 sends a numbered edge at the
/// chosen phase of each lane cycle. Never join across a lost edge.
public struct ClipPasses: Sendable {
    public static let limit = 16
    public private(set) var starts: [Int] = []
    private var cycle: ClipCommand.Cycle?
    private var arm: ClipCommand?
    public init() {}

    /// Never silently convert a lost phase or a changed grid into a take at zero.
    public mutating func mark(_ edge: ClipCommand, capture: ClipCommand, frame: Int) -> Bool {
        guard edge.op == .mark, edge.matchesCapture(capture), capture.op.isArmed,
              !capture.alignedAuto || edge.takeID == capture.takeID else { return false }
        if starts.isEmpty {
            guard capture.alignedAuto == (edge.cycle != nil) else { return false }
        } else {
            // Only an explicitly latched arm may omit alignment. A lost first
            // MARK or a skipped number must still preserve the continuous CAF.
            guard let arm, arm.matchesCapture(capture), arm.op == capture.op,
                  arm.argument == capture.argument, arm.takeID == capture.takeID,
                  edge.cycle == (arm.latchedCycle ? nil : cycle) else { return false }
        }
        guard mark(number: edge.argument, frame: frame) else { return false }
        if starts.count == 1 {
            cycle = edge.cycle
            arm = capture
        }
        return true
    }

    public struct Chunk: Equatable, Sendable {
        public let source: Int? // nil writes silence
        public let count: Int
    }

    /// Render in playback order. A pass crossing the original start has its
    /// tail at the front. The unrecorded gap must stay silent, not time-stretch.
    public func chunks(for range: Range<Int>, rate: Int) throws -> [Chunk] {
        guard let cycle, let arm else { return [Chunk(source: range.lowerBound, count: range.count)] }
        let length = cycle.frame(cycle.length, rate: rate)
        let entry = cycle.frame(cycle.entry, rate: rate)
        let prefix = arm.paddingBeforeCycle(length: length, rate: rate)
        guard length > entry, length + prefix <= rate * 60 else { throw SketchError.invalid }
        let filled = min(length, range.count)
        let first = min(length - entry, filled)
        let wrapped = filled - first
        return [Chunk(source: nil, count: prefix),
                Chunk(source: range.lowerBound + first, count: wrapped),
                Chunk(source: nil, count: entry - wrapped),
                Chunk(source: range.lowerBound, count: first),
                Chunk(source: nil, count: length - entry - first)].filter { $0.count > 0 }
    }

    @discardableResult public mutating func mark(number: Int, frame: Int) -> Bool {
        guard number == starts.count + 1, number <= Self.limit, frame > (starts.last ?? -1) else { return false }
        starts.append(frame)
        return true
    }

    /// Discard mic warm-up before the first edge. Keep a usable final punch
    /// when you stop early, without preferring a short tail to a full pass.
    public func split(frames: Int, rate: Int) -> (ranges: [Range<Int>], preferred: Int)? {
        guard frames > 0, rate > 0 else { return nil }
        var ranges = [Range<Int>]()
        var preferred = 0
        for (i, start) in starts.enumerated() where start < frames {
            let stop = i + 1 < starts.count ? min(frames, starts[i + 1]) : frames
            if stop - start < rate / 40 { continue }
            if i + 1 < starts.count || ranges.isEmpty || stop - start >= ranges.last!.count * 9 / 10 {
                preferred = ranges.count
            }
            ranges.append(start..<stop)
        }
        return ranges.isEmpty ? nil : (ranges, preferred)
    }
}

public struct ClipGroup: Sendable {
    public let ids: [Int]
    public init?(_ ids: [Int]) {
        guard (1...ClipPasses.limit).contains(ids.count), Set(ids).count == ids.count,
              ids.allSatisfy({ (1..<(1 << 28)).contains($0) }) else { return nil }
        self.ids = ids
    }
    public func number(of id: Int) -> Int? { ids.firstIndex(of: id).map { $0 + 1 } }
    public func take(_ number: Int) -> Int? { (1...ids.count).contains(number) ? ids[number - 1] : nil }
}

extension ClipStore {
    // An immutable, tiny sibling index per member. The project still needs
    // only the winning take ID. Missing metadata never hides an audio file.
    private func indexURL(_ id: Int) -> URL { directory.appendingPathComponent("\(id).takes") }

    private var familiesURL: URL { directory.appendingPathComponent("extended-takes.json") }

    private func extendedFamilies() throws -> [[Int]] {
        do { return try JSONDecoder().decode([[Int]].self, from: Data(contentsOf: familiesURL)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    public func group(for id: Int) -> ClipGroup? {
        if let ids = (try? extendedFamilies())?.first(where: { $0.contains(id) }), let group = ClipGroup(ids) {
            return group
        }
        return originalGroup(for: id)
    }

    private func originalGroup(for id: Int) -> ClipGroup? {
        guard id > 0, let data = try? Data(contentsOf: indexURL(id)),
              let ids = try? JSONDecoder().decode([Int].self, from: data),
              let group = ClipGroup(ids), group.number(of: id) != nil else { return nil }
        return group
    }

    /// The recording queue serializes writes. One atomic index update exposes
    /// the new set to every old ID at once, without rewriting legacy indexes.
    public func appendTakes(_ files: [URL], to id: Int) throws -> ClipGroup {
        guard file(id) != nil, !files.isEmpty else { throw SketchError.invalid }
        var families = try extendedFamilies()
        let existing = families.firstIndex(where: { $0.contains(id) })
        let prior = existing.map { families[$0] } ?? originalGroup(for: id)?.ids ?? [id]
        guard ClipGroup(prior) != nil, files.count <= ClipPasses.limit - prior.count else { throw SketchError.invalid }
        var added = [Int]()
        do {
            for url in files { added.append(try save(url)) }
            guard let group = ClipGroup(prior + added) else { throw SketchError.invalid }
            if let existing { families[existing] = group.ids } else { families.append(group.ids) }
            try JSONEncoder().encode(families).write(to: familiesURL, options: .atomic)
            return group
        } catch {
            for url in added.compactMap(file) { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    /// Give the edited assignment its own family. Older projects, other clip
    /// slots and Undo can still resolve every original ID and take number.
    public func forkRemoving(_ number: Int, from id: Int, expectedCount: Int) throws -> ClipGroup {
        guard let group = group(for: id), group.ids.count == expectedCount,
              expectedCount > 1, group.take(number) == id else { throw SketchError.invalid }
        let fm = FileManager.default
        // Stage next to the clip library so publication can move files in-place.
        let staging = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let copies = try group.ids.filter { $0 != id }.map { member in
            guard let original = file(member) else { throw SketchError.invalid }
            let copy = staging.appendingPathComponent(original.lastPathComponent)
            try fm.copyItem(at: original, to: copy)
            return copy
        }
        return try saveGroup(copies)
    }

    /// Caller retains the continuous recording until every slice and index
    /// is on disk. Never erase a previous group if storage runs out.
    public func saveGroup(_ files: [URL]) throws -> ClipGroup {
        guard (1...ClipPasses.limit).contains(files.count) else { throw SketchError.invalid }
        var ids = [Int]()
        var indexes = [URL]()
        do {
            for file in files { ids.append(try save(file)) }
            guard let group = ClipGroup(ids) else { throw SketchError.invalid }
            let index = try JSONEncoder().encode(ids)
            for id in ids {
                let url = indexURL(id)
                try index.write(to: url, options: .withoutOverwriting)
                indexes.append(url)
            }
            return group
        } catch {
            for url in indexes + ids.compactMap(file) { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }
}

public enum ClipThrow: Int, Sendable {
    case off, mute, stutter, echo, pan, chop

    /// Keep the dry source running: releasing a key returns in time, even
    /// when the user has changed the lane's level or pan during the throw.
    public func mix(level: Float, pan: Float, elapsed: Double, beat: Double = 0.5) -> (level: Float, pan: Float) {
        switch self {
        case .mute, .stutter: return (0, pan)
        case .pan: return (level, Float(sin(elapsed * .pi / beat)))
        case .chop: return ((Int(elapsed * 8 / beat) & 1) == 0 ? level : 0, pan)
        case .echo, .off: return (level, pan)
        }
    }
}
