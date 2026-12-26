import Foundation
import CLoomDSP
import CZlib

public enum SketchError: Error, LocalizedError {
    case invalid, incompatible, busy, storage, interrupted, declined, waiting, unknownResult, target, full

    public var errorDescription: String? {
        switch self {
        case .target: return "Check the selected track, sequence type or sample bank on LOOM."
        case .full: return "No room on LOOM. Check free patterns or sample space."
        case .invalid: return "Incomplete or damaged sketch. Try again."
        case .incompatible: return "This sketch needs matching LOOM firmware."
        case .busy: return "Stop LOOM, close its menus and try again."
        case .storage: return "Couldn’t save the sketch. Check available storage."
        case .interrupted: return "Transfer interrupted. Check USB and retry."
        case .declined: return "LOOM declined the sketch."
        case .waiting: return "No reply. Check the cable and Sketchbook firmware."
        case .unknownResult: return "Confirmation lost. Check LOOM before sending again."
        }
    }
}

// Standard FM-1 layout from project.c. Keep both LZ streams opaque on the phone.
struct Project {
    static let patternLimit = 6 * (3840 - 4) - 12
    static let header = 67
    static let lengths = (4 + header + 4 + 2)...(4 + patternLimit + 3840)

    static func checksum(_ bytes: Data) -> UInt32 {
        bytes.withUnsafeBytes { UInt32(crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count))) }
    }

    static func tempo(_ data: Data) throws -> Int {
        guard lengths.contains(data.count) else { throw SketchError.invalid }
        let bytes = [UInt8](data)
        func value(_ i: Int, width: Int = 4) -> Int {
            bytes[i..<(i + width)].reversed().reduce(0) { ($0 << 8) | Int($1) }
        }
        let size = value(0), start = size + 4, remaining = bytes.count - start
        guard (1...patternLimit).contains(size), (header + 5...3840).contains(remaining),
              value(start) == 0x384D4F4C else { throw SketchError.invalid }
        guard value(start + 4) == 40 else { throw SketchError.incompatible }
        let bpm = value(start + 20, width: 2)
        guard (400...3000).contains(bpm), value(start + header) == remaining - header - 4 else {
            throw SketchError.invalid
        }
        return bpm
    }

    /// The project's sounds, scenes, song and every pattern's notes as Markdown,
    /// decoded from the LZ streams with the firmware's own pattern model.
    static func describe(_ data: Data) throws -> String {
        guard lengths.contains(data.count) else { throw SketchError.invalid }
        let capacity = 1 << 20
        var out = [CChar](repeating: 0, count: capacity)
        var written = 0
        let status = data.withUnsafeBytes { raw in
            out.withUnsafeMutableBufferPointer { buffer in
                loom_project_describe(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, buffer.baseAddress, capacity, &written)
            }
        }
        guard status == LOOM_OK else { throw status == LOOM_FULL ? SketchError.full : SketchError.invalid }
        return String(decoding: out.prefix(written).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

public enum Kind: UInt8, Codable, CaseIterable {
    case project = 1, preset, sequence, sample

    func accepts(_ length: Int) -> Bool {
        switch self {
        case .project: Project.lengths.contains(length)
        case .preset: length == 97
        case .sequence: (39...Project.lengths.upperBound).contains(length)
        case .sample: (2048...SampleBank.capacity).contains(length) // Incoming LSMP bank
        }
    }
}

/// LOOM's session counter restarts at boot. The phone assigns a fresh UUID
/// per open project/connection, shared with its rolling project if played.
public struct SoundBackup: Codable, Equatable {
    public let session: UUID
    public let slot: Int?
    public let track: Int
}

public struct Sketch: Codable, Identifiable, Equatable {
    public let id: UUID
    public let captured: Date
    public let tempo: Int // tenths of a BPM
    public var name: String
    public var favorite: Bool
    private(set) var project: Data
    private(set) var checksum: UInt32

    /// A song survives slot moves and separate captures. A legacy phone take
    /// gets a stable proposed ID from its document UUID until first transfer.
    public var embeddedSongID: Int? {
        guard kind == .project, project.count >= 16, project.le(0) <= project.count - 16 else { return nil }
        let word = project.le(12 + project.le(0))
        return word > 0xf0000000 ? word & 0x0fffffff : nil
    }

    public var songID: Int? {
        guard kind == .project else { return nil }
        if let embeddedSongID { return embeddedSongID }
        return max(1, Int(Project.checksum(Data(id.uuidString.utf8))) & 0x0fffffff)
    }

    public var songCode: String? { songID.map { String(format: "%07X", $0) } }

    func tagged(_ song: Int) throws -> Sketch {
        try validate()
        guard kind == .project, (1...0x0fffffff).contains(song) else { throw SketchError.invalid }
        let offset = 12 + project.le(0)
        var result = self
        var word = UInt32(song | 0xf0000000).littleEndian
        withUnsafeBytes(of: &word) { result.project.replaceSubrange(offset..<(offset + 4), with: $0) }
        result.checksum = Project.checksum(result.project)
        return result
    }

    // Optional for existing 0.1 documents. Keep the original payload key on disk.
    var type: Kind? = nil
    var automatic: Bool? = nil
    public internal(set) var presetImportSource: String? = nil
    public var presetEngine: String? {
        guard kind == .preset, project.count == 97 else { return nil }
        let engine = Int(project[16])
        return SoundChange.engines.indices.contains(engine) ? SoundChange.engines[engine].name : nil
    }
    public var presetAssetNote: String? {
        switch presetEngine {
        case "Sample", "Slice", "Tulle", "Multi": "Requires matching samples on LOOM"
        case "Jacquard": "Uses LOOM’s wavetable bank"
        default: nil
        }
    }
    public internal(set) var sourceSlot: Int? = nil
    public private(set) var backup: SoundBackup? = nil
    // A fixed take is an independent project. Keep its source receipt in the
    // same document so it can still find session sounds after a relaunch.
    private struct TakeSource: Codable, Equatable {
        let session: UUID, captured: Date
    }
    private var keptFrom: TakeSource? = nil
    public var projectSession: UUID? { autosaved ? id : keptFrom?.session }
    /// Byte-identical captures (the app cannot read `project` directly).
    public func sameProject(as other: Sketch) -> Bool { checksum == other.checksum && project == other.project }
    public func keeps(_ source: Sketch) -> Bool {
        source.autosaved && keptFrom?.session == source.id && keptFrom?.captured == source.captured
    }
    public var kind: Kind { type ?? .project }
    public var autosaved: Bool { automatic == true }
    public var isDrumSequence: Bool { kind == .sequence && project[5] == 2 }
    public var sampleDuration: Double {
        guard kind == .sample else { return 0 }
        return Double(project.le(20)) / Double(project.le(36, 2))
    }

    static func captured(_ payload: Data, as kind: Kind, rollingID: UUID? = nil,
                         backup: SoundBackup? = nil) throws -> Sketch {
        let item = Sketch(id: rollingID ?? UUID(), captured: Date(),
                          tempo: kind == .project ? try Project.tempo(payload) : 0,
                          name: "", favorite: false, project: payload, checksum: Project.checksum(payload),
                          type: kind, automatic: rollingID != nil, backup: backup)
        try item.validate()
        var named = item
        switch kind {
        case .project: break
        case .sample: named.name = payload.label(0, 12)
        case .preset: named.name = payload.label(4, 12)
        case .sequence: named.name = payload.label(8, 16)
        }
        return named
    }

    public var detail: String {
        switch kind {
        case .project:
            let bpm = (Double(tempo) / 10).formatted(.number.precision(.fractionLength(0...1)))
            if let keptFrom {
                let time = keptFrom.captured.formatted(date: .abbreviated, time: .standard)
                return "Kept take · \(bpm) BPM · Source \(time)"
            }
            if let sourceSlot { return "From LOOM slot \(sourceSlot) · \(bpm) BPM" }
            return (autosaved ? "Autosave" : "Project") + " · " + bpm + " BPM"
        case .preset: return [presetEngine ?? "Preset", presetImportSource, presetAssetNote].compactMap { $0 }.joined(separator: " · ")
        case .sequence: return isDrumSequence ? "Drum sequence" : "Melodic sequence"
        case .sample: return "Sample · " + sampleDuration.formatted(.number.precision(.fractionLength(2))) + " s"
        }
    }

    public func matches(_ query: String) -> Bool {
        let terms = query.split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return true }
        let date = captured.formatted(date: .abbreviated, time: .standard)
        let text = "\(name) \(date) \(detail)" + (kind == .project ? " Project " + (songCode ?? "") : "")
        return terms.allSatisfy { text.localizedStandardContains(String($0)) }
    }

    /// Copy the displayed receipt, not a newer save that may arrive during naming.
    public func keepTake() throws -> Sketch {
        guard kind == .project, autosaved else { throw SketchError.invalid }
        var take = try Sketch.captured(project, as: .project)
        take.name = name
        take.keptFrom = TakeSource(session: id, captured: captured)
        return take
    }

    /// Keep a named preset without changing the historical version.
    public func copyPreset() throws -> Sketch {
        guard backup != nil else { throw SketchError.invalid }
        return try Sketch.captured(project, as: .preset)
    }

    /// An automatic replacement keeps any name and star assigned on this phone.
    public func retainingEdits(from previous: Sketch) -> Sketch {
        guard previous.id == id && previous.autosaved && autosaved else { return self }
        var result = self
        result.name = previous.name
        result.favorite = previous.favorite
        return result
    }

    static func favoriteHash(_ bytes: Data) -> Int {
        Int(bytes.reduce(UInt32(2166136261)) { ($0 ^ UInt32($1)) &* 16777619 })
    }

    // LOOM bumps its "last saved/loaded" counter even without musical edits.
    // Match by content, never by display name or a short checksum alone.
    var backupKey: Data {
        guard kind == .project else { return project }
        var data = project
        let count = 4 + data.le(0) + 36 // settings_t.rsv[4..7]
        data.resetBytes(in: count..<(count + 4))
        return data
    }

    func validate() throws {
        if let sourceSlot {
            guard kind == .project, !autosaved, (1...3).contains(sourceSlot) else { throw SketchError.invalid }
        }
        guard project.count <= SampleBank.capacity, Project.checksum(project) == checksum,
              kind == .project || (!autosaved && tempo == 0) else { throw SketchError.invalid }
        if let keptFrom {
            guard kind == .project, !autosaved, id != keptFrom.session else { throw SketchError.invalid }
        }
        if let backup {
            guard kind == .preset, (1...8).contains(backup.track),
                  backup.slot.map({ (1...3).contains($0) }) ?? true else { throw SketchError.invalid }
        }
        switch kind {
        case .project:
            guard try Project.tempo(project) == tempo else { throw SketchError.invalid }
        case .preset:
            guard kind.accepts(project.count), project.le(0) == 21, project[4] != 0 else { throw SketchError.invalid }
        case .sequence:
            guard kind.accepts(project.count), project.starts(with: [76,70,65,86,1]),
                  [1,2].contains(project[5]), project.le(6, 2) == project.count, project[8] != 0 else {
                throw SketchError.invalid
            }
            guard Self.favoriteHash(project.dropLast(4)) == project.le(project.count - 4) else { throw SketchError.invalid }
        case .sample: try SampleBank.validate(project)
        }
    }
}

/// Newest-first, as returned by Library. Group a saved slot across visits;
/// an unslotted session can acquire a slot when LOOM first saves the project.
public struct BackupGroup: Identifiable {
    public enum ID: Hashable { case project(Int), session(UUID) }
    public struct Sound: Identifiable {
        public struct ID: Hashable {
            public let track: Int, name: String
            let engine: UInt8
        }
        public let id: ID
        public fileprivate(set) var versions: [Sketch]
    }
    public let id: ID
    public fileprivate(set) var sounds: [Sound]

    public static func history(_ versions: [Sketch], session: UUID? = nil) -> [BackupGroup] {
        var slots = [UUID: Int]()
        // The first saved slot owns earlier, unslotted edits. A later SAVE TO
        // must not move that history to a different project.
        for item in versions {
            if let b = item.backup, let slot = b.slot { slots[b.session] = slot }
        }
        var groups = [BackupGroup](), indices = [ID: Int]()
        for item in versions {
            guard let b = item.backup, session == nil || session == b.session else { continue }
            let group = (b.slot ?? slots[b.session]).map(ID.project) ?? .session(b.session)
            let key = Sound.ID(track: b.track, name: item.name, engine: item.project[16])
            let i = indices[group] ?? groups.count
            if i == groups.count {
                indices[group] = i
                groups.append(BackupGroup(id: group, sounds: []))
            }
            if let j = groups[i].sounds.firstIndex(where: { $0.id == key }) {
                groups[i].sounds[j].versions.append(item)
            } else {
                groups[i].sounds.append(Sound(id: key, versions: [item]))
            }
        }
        return groups
    }
}

// One atomic document per take. No separate index to reconcile after a crash.
public struct Library {
    let folder: URL
    public init(folder: URL) { self.folder = folder }

    public var archiveURL: URL { folder.appendingPathComponent("LOOM-8.lm8b") }

    func writeArchive(_ data: Data) throws {
        if (try? Data(contentsOf: archiveURL)) == data { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: archiveURL, options: .atomic)
    }

    private func file(_ id: UUID) -> URL {
        folder.appendingPathComponent(id.uuidString).appendingPathExtension("loom")
    }

    public func read() throws -> (sketches: [Sketch], unreadable: Int) {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var takes = [Sketch](), unreadable = 0
        for url in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            where url.pathExtension == "loom" {
            do {
                let sketch = try PropertyListDecoder().decode(Sketch.self, from: Data(contentsOf: url))
                try sketch.validate()
                guard file(sketch.id).lastPathComponent == url.lastPathComponent else { throw SketchError.invalid }
                takes.append(sketch)
            } catch { unreadable += 1 }
        }
        return (takes.sorted { $0.captured > $1.captured }, unreadable)
    }

    public func save(_ sketch: Sketch) throws {
        try sketch.validate()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(sketch).write(to: file(sketch.id), options: .atomic)
    }

    /// A slot can be released only after reopening the actual phone file.
    public func saveVerified(_ sketch: Sketch) throws {
        try save(sketch)
        let stored = try PropertyListDecoder().decode(Sketch.self, from: Data(contentsOf: file(sketch.id)))
        try stored.validate()
        guard stored == sketch else { throw SketchError.storage }
    }

    public func delete(_ sketch: Sketch) throws {
        try FileManager.default.removeItem(at: file(sketch.id))
    }
}
