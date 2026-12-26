import Foundation

public enum PresetPackError: LocalizedError {
    case tooLarge, invalidFrame, unsupportedVersion, noPresets

    public var errorDescription: String? {
        switch self {
        case .tooLarge: "Preset packs must be under 1 MB."
        case .invalidFrame: "This file has a damaged or unsupported LOOM preset message."
        case .unsupportedVersion: "Export this pack in LOOM preset format 21, then try again."
        case .noPresets: "No LOOM presets found. Convert third-party banks to LOOM SysEx first."
        }
    }
}

public enum PresetPack {
    public static let byteLimit = 1_048_576

    /// Read concatenated LOOM USER_PUT frames. Ignore valid kit frames in mixed packs.
    /// The slot byte is only an address from the export; it never selects a destination here.
    public static func decode(_ data: Data, source: String) throws -> [Sketch] {
        guard data.count < byteLimit else { throw PresetPackError.tooLarge }
        let bytes = Array(data)
        var cursor = 0, result: [Sketch] = []
        while cursor < bytes.count {
            guard bytes[cursor] == 0xF0, let end = bytes[(cursor + 1)...].firstIndex(of: 0xF7) else {
                throw PresetPackError.invalidFrame
            }
            let frame = bytes[(cursor + 1)..<end]
            cursor = end + 1
            guard frame.allSatisfy({ $0 < 128 }) else { throw PresetPackError.invalidFrame }
            guard frame.starts(with: [0x7D, 0x46, 0x4C, 0x1D]) else { continue }
            let start = frame.startIndex
            guard frame.count >= 7, bytes[start + 4] < 64 else { throw PresetPackError.invalidFrame }
            guard bytes[start + 5] == 21, bytes[start + 6] == 0 else { throw PresetPackError.unsupportedVersion }
            guard frame.count == 7 + 107 else { throw PresetPackError.invalidFrame }
            var payload = Data([21, 0, 0, 0])
            for group in stride(from: start + 7, to: end, by: 8) {
                let count = min(7, end - group - 1)
                let mask = bytes[group]
                guard mask >> count == 0 else { throw PresetPackError.invalidFrame }
                for i in 0..<count { payload.append(bytes[group + 1 + i] | ((mask >> i & 1) << 7)) }
            }
            do {
                var sketch = try Sketch.captured(payload, as: .preset)
                guard sketch.presetEngine != nil, payload[16] != 8, !sketch.name.isEmpty else {
                    throw PresetPackError.invalidFrame
                }
                sketch.presetImportSource = source
                result.append(sketch)
            } catch { throw PresetPackError.invalidFrame }
        }
        guard !result.isEmpty else { throw PresetPackError.noPresets }
        return result
    }

    public static func newPresets(_ imported: [Sketch], comparedTo existing: [Sketch]) -> [Sketch] {
        var seen = Set(existing.filter { $0.kind == .preset && $0.backup == nil }.map(\.project))
        return imported.filter { seen.insert($0.project).inserted }
    }
}

public struct CatalogPreset: Identifiable {
    public let sketch: Sketch
    public let collection: String
    public let role: String?
    public let note: String?
    public var id: String { collection + "/" + sketch.name }

    public func personalCopy() throws -> Sketch {
        var copy = try Sketch.captured(sketch.project, as: .preset)
        copy.name = sketch.name
        return copy
    }

    public func matches(_ query: String) -> Bool {
        let text = [sketch.name, collection, role, sketch.presetEngine, note].compactMap { $0 }.joined(separator: " ")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedStandardContains(String($0)) }
    }

    fileprivate struct Entry: Decodable {
        let payload: Data
        let name, collection: String
        let role, note: String?

        func preset() throws -> CatalogPreset {
            var sketch = try Sketch.captured(payload, as: .preset)
            sketch.name = name
            return CatalogPreset(sketch: sketch, collection: collection, role: role, note: note)
        }
    }

    public static let bundled: [Self] = [generatedPresetCatalog, generatedRayonPack].flatMap { table in
        let entries = (try? JSONDecoder().decode([Entry].self, from: Data(table.utf8))) ?? []
        return entries.compactMap { try? $0.preset() }
    }
}

/// Read-only compatibility for sound packs downloaded by earlier versions.
public struct LegacySoundCatalog {
    public static let byteLimit = 512 * 1024
    private static let supportedEngines: Set<String> = ["Rayon", "Knit", "Bellows", "Cane", "Voile", "Acid", "Lace", "Tartan"]
    public let presets: [CatalogPreset]

    public enum Failure: Error { case size, unsupportedSchema, invalid }

    public static func catalog(at url: URL) -> [CatalogPreset] {
        let bundled = CatalogPreset.bundled
        guard let file = try? FileHandle(forReadingFrom: url) else { return bundled }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: byteLimit + 1),
              let cached = try? Self(data: data) else { return bundled }
        return bundled + cached.additions(to: bundled)
    }

    public init(data: Data) throws {
        struct Header: Decodable { let schema: Int }
        struct Snapshot: Decodable { let revision: Int; let presets: [CatalogPreset.Entry] }
        guard data.count <= Self.byteLimit else { throw Failure.size }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data) else { throw Failure.invalid }
        guard [1, 2].contains(header.schema) else { throw Failure.unsupportedSchema }
        guard let snapshot = try? decoder.decode(Snapshot.self, from: data), snapshot.revision > 0,
              (1...1024).contains(snapshot.presets.count) else { throw Failure.invalid }
        func label(_ text: String, max: Int) -> Bool {
            !text.isEmpty && text.utf8.count <= max && !text.utf8.contains { $0 < 32 || $0 == 127 } &&
                text == text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var ids = Set<String>(), payloads = Set<Data>()
        presets = try snapshot.presets.map { entry in
            guard label(entry.name, max: 64), label(entry.collection, max: 64), !entry.name.contains("/"),
                  !entry.collection.contains("/"), entry.collection != "Factory",
                  entry.role.map({ label($0, max: 40) }) ?? true,
                  entry.note.map({ label($0, max: 180) }) ?? true,
                  let preset = try? entry.preset(), let engine = preset.sketch.presetEngine,
                  // Format 21 stores E1 after the outer and inner engine bytes.
                  // User tables are slot-relative and aren't safe catalog dependencies.
                  Self.supportedEngines.contains(engine) ||
                    (header.schema == 2 && engine == "Jacquard" && entry.payload[17] == 2 && entry.payload[18] < 9),
                  entry.payload[4..<16].prefix(while: { $0 != 0 }).allSatisfy({ (32...126).contains($0) }),
                  ids.insert(preset.id).inserted, payloads.insert(entry.payload).inserted else { throw Failure.invalid }
            return preset
        }
    }

    /// Cached packs supplement, not overwrite, the bundle.
    public func additions(to bundled: [CatalogPreset]) -> [CatalogPreset] {
        let ids = Set(bundled.map(\.id)), payloads = Set(bundled.map(\.sketch.project))
        return presets.filter { !ids.contains($0.id) && !payloads.contains($0.sketch.project) }
    }

}

public struct ProjectGroup: Identifiable {
    public enum ID: Hashable { case song(Int), slot(Int), session(UUID), individual(UUID) }
    public let id: ID
    public private(set) var projects: [Sketch]

    public static func organize(_ sketches: [Sketch]) -> [Self] {
        var groups: [Self] = [], index: [ID: Int] = [:]
        for project in sketches where project.kind == .project {
            let id = project.embeddedSongID.map(ID.song) ?? project.sourceSlot.map(ID.slot)
                ?? project.projectSession.map(ID.session) ?? .individual(project.id)
            if let i = index[id] { groups[i].projects.append(project) }
            else {
                index[id] = groups.count
                groups.append(Self(id: id, projects: [project]))
            }
        }
        return groups
    }
}
