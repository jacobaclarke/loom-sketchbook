import Foundation

public struct FollowProjectSlots: Hashable {
    public static let numbers = 1...3

    public enum Block: UInt8 {
        case playing = 1, unsaved, busy
    }

    public let active: Int?
    private let occupied: UInt8
    public let block: Block?
    public let supportsNewProject: Bool
    private let songs: [Int]
    public let protectsSamples: Bool
    public var supportsLibrary: Bool { !songs.isEmpty }
    public var loadedSong: Int? { song(at: 0) }
    private func song(at index: Int) -> Int? {
        guard songs.indices.contains(index), songs[index] != 0 else { return nil }
        return songs[index]
    }
    public func savedSong(in slot: Int) -> Int? { isSaved(slot) ? song(at: slot) : nil }
    public var emptySlots: [Int] { Self.numbers.filter { !isSaved($0) } }

    /// Song identity locates the project, not a particular revision of it.
    public func songLocation(_ id: Int) -> String? {
        let slots = Self.numbers.filter { savedSong(in: $0) == id }
        if slots.isEmpty { return loadedSong == id ? "Song open on LOOM" : nil }
        let label = slots.count == 1 ? "Project" : "Projects"
        return "Song on LOOM · \(label) \(slots.map(String.init).joined(separator: ", "))"
    }

    public func canInstall(in slot: Int) -> Bool {
        supportsLibrary && block == nil && Self.numbers.contains(slot) && !isSaved(slot)
    }
    public var canUnload: Bool {
        supportsLibrary && block == nil && !protectsSamples && active.map(isSaved) == true
    }
    public var canOpenNewProject: Bool { supportsNewProject && block == nil }

    init?(_ bytes: ArraySlice<UInt8>) {
        let fields = Array(bytes)
        guard fields.count == 3 || ([4, 21].contains(fields.count) && fields[3] == 1),
              fields[0] <= Self.numbers.upperBound, fields[1] < 8,
              fields[2] == 0 || Block(rawValue: fields[2]) != nil else { return nil }
        active = fields[0] == 0 ? nil : Int(fields[0])
        occupied = fields[1]
        block = Block(rawValue: fields[2])
        supportsNewProject = fields.count >= 4
        if fields.count == 21 {
            guard fields[20] <= 1 else { return nil }
            songs = [4, 8, 12, 16].map { Frame.number(fields[$0..<($0 + 4)]) }
            protectsSamples = fields[20] == 1
        } else { songs = []; protectsSamples = false }
    }

    public func isSaved(_ slot: Int) -> Bool {
        Self.numbers.contains(slot) && (occupied & (1 << (slot - 1))) != 0
    }

    public func canOpen(_ slot: Int) -> Bool { block == nil && slot != active && isSaved(slot) }
}

/// The current FM-1 page and, on compatible firmware, its saved slots.
public struct FollowContext: Hashable {
    public enum Area: UInt8 {
        case arrangement, sequence, edit, envelope, effects, lfo, players, global, modulation, setup
    }

    public let area: Area
    public let page: String
    private let trackIndex: UInt8
    public let engine: UInt8?
    public let projectGeneration: Int?
    public let projectSlots: FollowProjectSlots?

    public var supportsInstantPresets: Bool { projectGeneration != nil }
    var presetTarget: PresetTarget? { primaryKind == .preset ? trackTarget : nil }
    var trackTarget: PresetTarget? {
        guard let generation = projectGeneration, let engine else { return nil }
        return PresetTarget(generation: generation, track: trackIndex, engine: engine)
    }

    public var track: Int? { trackIndex < 8 ? Int(trackIndex) + 1 : nil }
    public var trackName: String? {
        switch area {
        case .arrangement, .global, .setup: nil
        case .modulation: "MOD"
        default:
            switch trackIndex {
            case 0..<8: "Track \(trackIndex + 1)"
            case 8: "Conductor"
            case 9: "Punch"
            case 10: "FX I"
            case 11: "FX II"
            case 12: "Weave"
            case 14: "Clips"
            default: "MOD"
            }
        }
    }
    public var engineName: String? {
        guard trackName != nil, let engine else { return nil }
        return SoundChange.engineName(engine)
    }

    #if targetEnvironment(simulator)
    public static let simulatorExample = Self([2, 1, 1] + Array("Engine".utf8) + [0, 1, 0, 0])!
    public static let simulatorSampler = Self([2, 1, 6] + Array("Engine".utf8) + [0, 1, 0, 0])!
    public static let simulatorClipTrim = Self([2, 14, 127] + Array("Clip trim".utf8) + [0, 1, 0, 0])!
    public static let simulatorSteps = Self([1, 1, 2] + Array("Steps".utf8) + [0, 1, 0, 0])!
    public static let simulatorProjects = Self([0, 0, 8] + Array("Projects".utf8) + [0, 1, 0, 0, 2, 3, 0, 1, 3, 8, 1, 0, 5, 7, 4, 2, 3, 8, 1, 0, 0, 0, 0, 0, 0])!
    #endif

    init?(_ body: [UInt8]) {
        guard (5...52).contains(body.count), let area = Area(rawValue: body[0]), body[1] <= 14,
              (body[1] < 8 ? body[2] < 127 : body[2] == 127),
              let end = body[3...].firstIndex(of: 0), (4...27).contains(end),
              body[3..<end].allSatisfy({ (32...126).contains($0) }) else { return nil }
        let tail = body.dropFirst(end + 1)
        guard tail.isEmpty || tail.count >= 3 else { return nil }
        projectGeneration = tail.isEmpty ? nil : Frame.number(tail.prefix(3))
        if tail.count > 3 {
            guard let slots = FollowProjectSlots(tail.dropFirst(3)) else { return nil }
            projectSlots = slots
        } else { projectSlots = nil }
        self.area = area
        trackIndex = body[1]
        engine = trackIndex < 8 ? body[2] : nil
        page = String(decoding: body[3..<end], as: UTF8.self)
    }

    public var primaryKind: Kind? {
        switch area {
        case .arrangement: .project
        case .sequence, .players: track != nil ? .sequence : nil
        case .edit, .envelope, .effects, .lfo: track != nil && engine != 8 ? .preset : nil
        case .global, .modulation, .setup: nil
        }
    }

    // LOOM reports AUX_CLIPS on its sequencer, trim and effects pages.
    public var showsClips: Bool { trackIndex == 14 && [.sequence, .edit, .effects].contains(area) }

    // Only Sample gets the mic. Slice and Tulle can use library samples,
    // but their editors shouldn't be replaced by a recorder.
    public var showsSampler: Bool { engine == 6 && (area == .edit || area == .sequence) }
    public var suggestsSamples: Bool { area == .edit && (engine == 6 || engine == 7 || engine == 11) }

    public func matchesBackup(_ item: Sketch) -> Bool {
        primaryKind == .preset && item.kind == .preset && item.backup?.track == track &&
            item.backup != nil && item.project.count > 16 && item.project[16] == engine
    }

    public func matches(_ item: Sketch) -> Bool {
        guard let primaryKind, item.kind == primaryKind, item.backup == nil else { return false }
        switch primaryKind {
        case .preset: return item.project.count > 16 && item.project[16] == engine
        case .sequence: return item.isDrumSequence == (engine == 8)
        case .project: return true
        case .sample: return false
        }
    }
}

public enum FollowStatus: Equatable {
    case connecting, unavailable, following(FollowContext)
}
