import CLoomDSP
import Foundation

/// Raw CLIPS SysEx, not the packed sketch-transfer protocol. Feed complete FM1Framer frames.
public struct ClipCommand: Sendable {
    public static let laneCount = 11

    public enum Op: UInt8, Sendable {
        case info = 1, record, finish, trigger, stop, previous, next, mix, cancel, prepare
        case armLoop, armPunch, mark, pick, effect, groups, switchTake, takeLock, takeStart
        case seek = 20, preview, pause, resume, laneStop, transport
        case tempo = 29, removeTake

        public var isArmed: Bool { self == .armLoop || self == .armPunch }
        public var isPositioned: Bool { self == .seek || self == .preview }
    }
    public enum Mode: UInt8, Sendable { case once, loop, reverse, verse }
    public enum Status: UInt8 { case ready, recording, missing, error }
    private static let prefix: [UInt8] = [0xf0, 0x7d, 0x4c, 0x43, 1]

    public let op: Op
    public let lane: Int
    public let tag: UInt8
    public let takeID: Int
    public let start, end: Int
    public fileprivate(set) var volume, pan: Float
    public let mode: Mode
    // Old peers send milliseconds; the partner format preserves sub-ms precision.
    private let age: Int
    private let ageTempo: Int?
    public var offsetMS: Int { ageTempo.map { Self.frames(age, tempo: $0, rate: 1000) } ?? age }

    private static func frames(_ halves: Int, tempo: Int, rate: Int) -> Int {
        (halves * rate * 75 + tempo / 2) / tempo
    }
    // Mark and pick use one-based take numbers. Effect zero releases the key.
    public let argument: Int
    public let removalCount: Int?
    public let beatSeconds: Double
    public let projectTempo: Int? // BPM × 10, present only on a tempo message
    public let followsTempo: Bool
    package fileprivate(set) var launchTime: TimeInterval? // live cue only, never serialized
    package let leadMS: Int // only negotiated, deterministic grid starts
    public let requestsLivePeaks: Bool

    /// A transient snapshot of the current recording, never a saved-take reply.
    /// Send the prefix again so a dropped update cannot leave holes in the display.
    public func livePeaks(_ meter: ClipMonitor.Meter) -> [UInt8]? {
        guard requestsLivePeaks else { return nil }
        let bins = 96
        let last = min(meter.peaks.count - 1, Int(meter.seconds * 4))
        var message = Self.prefix + [74, UInt8(lane), tag]
        message += [UInt8](repeating: 0, count: last * bins / meter.peaks.count + 1)
        for i in 0...last {
            let j = 8 + i * bins / meter.peaks.count
            message[j] = max(message[j], meter.peaks[i])
        }
        message.append(0xf7)
        return message
    }

    public func playbackRate(at tempo: Int?) -> Float {
        guard followsTempo, let grid, let tempo, (200...4000).contains(tempo) else { return 1 }
        return Float(tempo) / Float(grid.tempo)
    }

    /// A first Auto pass uses 0, ordinary Punch uses 127. Assigned Auto
    /// uses 126 for alignment on every edge, 125 to latch the first edge.
    var latchedCycle: Bool { op == .armPunch && argument == 125 }
    public var alignedAuto: Bool { latchedCycle || (op == .armPunch && argument == 126) }
    public var appendsTakes: Bool { op == .armLoop || (op == .armPunch && argument == 127) || alignedAuto }

    struct Cycle: Equatable, Sendable {
        let tempo, entry, length: Int // BPM × 10, then two positions in 32nd notes
        func frame(_ position: Int, rate: Int) -> Int { ClipCommand.frames(position, tempo: tempo, rate: rate) }
    }
    let cycle: Cycle?

    private struct Grid: Equatable, Sendable {
        static let tail = 2047
        let tempo, start, end: Int
    }
    private let grid: Grid?

    /// The one handshake: current firmware probes with 123, current Sketchbook answers 82.
    public var helloAcknowledgement: [UInt8]? {
        op == .groups && argument == 123 ? Self.prefix + [82, 0xf7] : nil
    }

    package static func mixerPeaks(_ peaks: [UInt8]) -> [UInt8] {
        Self.prefix + [81] + peaks + [0xf7]
    }

    public init?(_ bytes: [UInt8]) {
        let positioned = bytes.count == 27 || bytes.count == 28
        let scheduled = bytes.count == 20 || bytes.count == 26
        guard (bytes.count == 18 || bytes.count == 24 || scheduled || positioned),
              bytes.starts(with: Self.prefix), bytes.last == 0xf7,
              bytes[5..<bytes.count - 1].allSatisfy({ $0 < 128 }), let op = Op(rawValue: bytes[5]),
              op.isPositioned == positioned, Int(bytes[6]) < Self.laneCount, bytes[16] < 16,
              let mode = Mode(rawValue: bytes[16] & 3) else { return nil }
        if scheduled {
            guard op == .trigger || op == .takeStart else { return nil }
            leadMS = Frame.number(bytes[(bytes.count - 3)..<(bytes.count - 1)])
            guard (1...600).contains(leadMS) else { return nil }
        } else { leadMS = 0 }
        requestsLivePeaks = bytes[16] & 8 != 0
        guard !requestsLivePeaks || op == .record || op.isArmed else { return nil }
        followsTempo = bytes[16] & 4 != 0
        if followsTempo {
            switch op {
            case .trigger, .switchTake, .takeStart, .takeLock, .seek: break
            default: return nil
            }
        }
        if op == .effect || op == .tempo {
            let tempo = Frame.number(bytes[12..<14])
            guard (200...4000).contains(tempo) else { return nil }
            beatSeconds = 600 / Double(tempo)
            projectTempo = op == .tempo ? tempo : nil
            if op == .tempo {
                guard bytes[6..<12].allSatisfy({ $0 == 0 }), bytes[14..<17].allSatisfy({ $0 == 0 }) else { return nil }
            }
        } else {
            guard bytes[12] < bytes[13] else { return nil }
            beatSeconds = 0.5
            projectTempo = nil
        }
        var cycle: Cycle?
        // A positioned frame always reserves six bytes for the grid. Only
        // the all-zero sentinel means to use the ordinary 7-bit trim.
        if bytes.count == 24 || bytes.count == 26 || (op.isPositioned && bytes[17..<23].contains(where: { $0 != 0 })) {
            let tempo = Frame.number(bytes[17..<19])
            let first = Frame.number(bytes[19..<21])
            let last = Frame.number(bytes[21..<23])
            guard (200...4000).contains(tempo), first < last else { return nil }
            if op == .mark {
                guard last * 75 <= 60 * tempo else { return nil }
                cycle = Cycle(tempo: tempo, entry: first, length: last)
                grid = nil
            } else {
                switch op {
                case .prepare, .trigger, .switchTake, .takeStart, .takeLock, .seek, .preview: break
                case .armPunch where bytes[14] == 126 || bytes[14] == 125: break
                default: return nil
                }
                guard last <= Grid.tail else { return nil }
                grid = Grid(tempo: tempo, start: first, end: last)
            }
        } else { grid = nil }
        guard !followsTempo || grid != nil else { return nil }
        if bytes.count == 28 {
            // Capture the tempo at the cue, not when a cold decode completes.
            let live = Frame.number(bytes[25..<27])
            let halves = Frame.number(bytes[23..<25])
            guard (200...4000).contains(live), halves < 256 * 32 else { return nil }
            age = halves
            ageTempo = grid?.tempo ?? live
        } else {
            age = positioned ? Frame.number(bytes[23..<26]) : 0
            ageTempo = nil
        }
        self.cycle = cycle
        argument = Int(bytes[14])
        removalCount = op == .removeTake ? Int(bytes[15]) : nil
        switch op {
        case .mark, .pick: guard (1...ClipPasses.limit).contains(argument) else { return nil }
        case .removeTake:
            guard let removalCount, (2...ClipPasses.limit).contains(removalCount),
                  (1...removalCount).contains(argument), Frame.number(bytes[8..<12]) != 0 else { return nil }
        case .effect: guard ClipThrow(rawValue: argument) != nil else { return nil }
        case .takeLock, .takeStart, .seek, .preview:
            let first = op.isPositioned ? 0 : 1
            guard (first...ClipPasses.limit).contains(Int(bytes[7])), Frame.number(bytes[8..<12]) != 0 else { return nil }
        default: break
        }
        self.op = op
        lane = Int(bytes[6])
        tag = bytes[7]
        takeID = Frame.number(bytes[8..<12])
        start = op == .effect || op == .tempo ? 0 : Int(bytes[12])
        end = op == .effect || op == .tempo ? 127 : Int(bytes[13])
        volume = Float(bytes[14]) / 127
        pan = (Float(bytes[15]) - 64) / (bytes[15] < 64 ? 64 : 63)
        self.mode = mode
    }

    /// A scene boundary uses STOP lane 1. A transport stop (including older
    /// firmware) uses lane 0 and always silences the entire kit.
    public func stops(_ voice: ClipCommand) -> Bool {
        if op == .laneStop { return lane == voice.lane }
        if op == .mark { return lane == voice.lane && argument == 1 }
        return op == .stop && (lane != 1 || voice.mode != .verse)
    }

    /// Gain, pan and request tags do not change the samples in a rendered slice.
    public func sharesSlice(with other: ClipCommand) -> Bool {
        takeID == other.takeID && sharesTrim(with: other)
    }

    /// A cold read prioritizes a specific group member within its PCM budget.
    /// New offsets may reuse that work, but a different member may not fit.
    package func sharesDecode(with other: ClipCommand) -> Bool {
        sharesSlice(with: other) && lockedTake == other.lockedTake
    }

    /// Prepared siblings can be reused when EDIT changes the default take.
    public func sharesTrim(with other: ClipCommand) -> Bool {
        start == other.start && end == other.end && mode == other.mode && grid == other.grid
    }

    /// Positioning uses the comp tag convention, with zero for the kit default.
    public var lockedTake: Int? {
        op == .takeLock || op == .takeStart || (op.isPositioned && tag != 0) ? Int(tag) : nil
    }

    public func playbackID(in group: ClipGroup?) -> Int? {
        guard let number = lockedTake else { return takeID }
        guard let group, group.number(of: takeID) != nil, let member = group.take(number) else {
            return op == .takeLock ? nil : takeID
        }
        return member
    }

    /// Use the same resident buffer identity for audio and its playing-take label.
    package func readyPlaybackID(in group: ClipGroup?, available: (Int) -> Bool) -> Int? {
        guard let preferred = playbackID(in: group) else { return nil }
        if available(preferred) { return preferred }
        return (op == .takeStart || op.isPositioned) && available(takeID) ? takeID : nil
    }

    /// Playback buffers are already trimmed and, for reverse, reversed. Only
    /// loops wrap; even a missing numbered take keeps its original time.
    public func playbackOffset(frames: Int, rate: Int = ListeningPCM.rate) -> Int? {
        guard frames > 0, rate > 0 else { return nil }
        let elapsed = ageTempo.map { Self.frames(age, tempo: $0, rate: rate) } ?? ((age * rate + 500) / 1000)
        if mode == .loop { return elapsed % frames }
        return elapsed < frames ? elapsed : nil
    }

    package func previewLength(from offset: Int, frames: Int, rate: Int = ListeningPCM.rate) -> Int {
        guard op == .preview, (0..<frames).contains(offset) else { return 0 }
        let limit = rate * 180 / 1000
        return mode == .loop ? limit : min(limit, frames - offset)
    }

    /// A lock is a splice, not an audition. Never wake a stopped/expired
    /// one-shot, replay a shorter partial from zero, or splice a different kit.
    public func spliceOffset(after previous: ClipCommand?, head: Int, previousFrames: Int, frames: Int) -> Int? {
        if op.isPositioned { return playbackOffset(frames: frames) }
        guard op == .takeLock else {
            return auditionOffset(head: head, previousFrames: previousFrames, looping: previous?.mode == .loop, frames: frames)
        }
        guard let previous, previous.op != .preview, previous.lane == lane, sharesSlice(with: previous),
              head >= 0, previousFrames > 0 else { return nil }
        let offset = previous.mode == .loop ? head % previousFrames : head
        return offset < min(previousFrames, frames) ? offset : nil
    }

    public func matchesCapture(_ request: ClipCommand) -> Bool {
        (request.op == .record || request.op.isArmed) && request.lane == lane && request.tag == tag
    }

    /// A live A/B follows the elapsed audio, not the time spent waiting for
    /// the preview. An idle lane (or a shorter partial) auditions from zero.
    public func auditionOffset(head: Int, previousFrames: Int, looping: Bool, frames: Int) -> Int {
        guard op == .switchTake, previousFrames > 0, head >= 0 else { return 0 }
        let elapsed = looping ? head % previousFrames : head
        return elapsed < previousFrames && elapsed < frames ? elapsed : 0
    }

    /// Grid trims count frames from the beginning. A legacy fractional START
    /// depends on the final file size, including the padding itself. Solve
    /// prefix = floor((prefix + length) * start / 127) for that file.
    func paddingBeforeCycle(length: Int, rate: Int) -> Int {
        if grid != nil { return trim(frames: rate * 60, rate: rate).lowerBound }
        return length * start / (127 - start)
    }

    public func trim(frames: Int, rate: Int = ListeningPCM.rate) -> Range<Int> {
        guard frames > 0 else { return 0..<0 }
        if let grid {
            // BPM × 10: one sixteenth lasts 150 / tempo seconds.
            func frame(_ step: Int) -> Int { (step * rate * 150 + grid.tempo / 2) / grid.tempo }
            let first = min(frames - 1, frame(grid.start))
            let last = grid.end == Grid.tail ? frames : min(frames, frame(grid.end))
            return first..<max(first + 1, last)
        }
        let first = frames * start / 127
        return first..<max(first + 1, frames * end / 127)
    }

    public func reply(_ status: Status, id: Int = 0, preview: ClipPreview? = nil, group: ClipGroup? = nil) -> [UInt8]? {
        switch op {
        case .trigger, .stop, .mix, .cancel, .prepare, .mark, .effect, .groups, .switchTake, .takeLock, .takeStart,
             .seek, .preview, .pause, .resume, .laneStop, .transport, .tempo: return nil
        case .info, .record, .finish, .previous, .next, .pick, .armLoop, .armPunch, .removeTake: break
        }
        var bytes = Self.prefix + [65, UInt8(lane), tag, status.rawValue]
        bytes += Frame.encode(id, width: 4)
        bytes += Frame.encode(preview?.centiseconds ?? 0, width: 2)
        bytes += preview?.peaks ?? Array(repeating: 0, count: ClipPreview.columns)
        if status == .ready, let group, let n = group.number(of: id) {
            bytes += [UInt8(n), UInt8(group.ids.count)]
        }
        bytes.append(0xf7)
        return bytes
    }
}

/// One atomic mixer snapshot, separate from take/transport commands. It can
/// arrive before any audio graph exists and must not change a pending launch.
public struct ClipFX: Equatable, Sendable {
    // Legacy snapshots always carry C1–C4. ACK 78 widens all banks at once.
    static let rackFrameSize = 25 + 4 * 4 * 5  // space frame + slots × lanes × control bytes
    static let slotFrameSize = rackFrameSize + 4 * 4 * 4  // four extra SEL controls per slot
    static let noiseFrameSize = slotFrameSize + 4
    static let fullFrameSize = 9 + ClipCommand.laneCount * (4 + 4 * 5 + 4 * 4 + 1)
    static let busFrameSize = fullFrameSize + 41
    static let defaultNoise: UInt8 = 35
    public enum Space: UInt8, Sendable { case room, hall, plate }
    public struct Insert: Equatable, Sendable {
        public let id, first, second, third, mix: UInt8
        let changes: [UInt8]
        public let tempo: Int  // tenths of a BPM
    }
    public struct Lane: Equatable, Sendable {
        // Preserve empty slots: the same effect may appear more than once.
        public let slots: [Insert?]
        public let denoise: UInt8
        public var insert: Insert? { slots[0] }

        package func applyInserts(to state: OpaquePointer) {
            var records = [UInt8](repeating: 0, count: 20)
            var changes = [UInt8](repeating: 0, count: 16)
            var tempo = 1200
            for (index, slot) in slots.enumerated() {
                guard let slot else { continue }
                let p = index * 5
                records[p] = slot.id
                records[p + 1] = slot.first
                records[p + 2] = slot.second
                records[p + 3] = slot.third
                records[p + 4] = slot.mix
                changes.replaceSubrange(index * 4 ..< index * 4 + 4, with: slot.changes)
                tempo = slot.tempo
            }
            loom_rack_extended(state, records, changes, Int32(tempo))
        }

        public var hasTail: Bool {
            reverb > 0 || delay > 0 || slots.contains { fx in
                guard let fx, fx.mix > 0 else { return false }
                return (16...18).contains(fx.id) || (32...34).contains(fx.id) || (39...43).contains(fx.id)
            }
        }
        public let reverb: Float
        public let space: Space
        public let delay: Float
        public let seconds: Double
    }
    public let lanes: [Lane]
    package let bus: Lane? // two inserts after summing clips, never a playable lane

    // No rack snapshot yet (including older firmware). The separate
    // calibration graph passes nil instead, keeping the click dry.
    package static let playbackDefaults = ClipFX()
    private init() {
        bus = nil
        lanes = Array(repeating: Lane(slots: [nil, nil, nil, nil], denoise: Self.defaultNoise,
                                      reverb: 0, space: .room, delay: 0, seconds: 0.25), count: ClipCommand.laneCount)
    }

    public init?(_ bytes: [UInt8]) {
        let shared = bytes.count == Self.busFrameSize
        let full = shared || bytes.count == Self.fullFrameSize
        let noise = full || bytes.count == Self.noiseFrameSize
        let extended = bytes.count == Self.slotFrameSize || noise
        guard bytes.count == 25 || bytes.count == 45 || bytes.count == Self.rackFrameSize || extended,
              bytes.starts(with: [0xf0, 0x7d, 0x4c, 0x43, 1, 26]),
              bytes.last == 0xf7, bytes[6..<(bytes.count - 1)].allSatisfy({ $0 < 128 }) else { return nil }
        let tempo = Frame.number(bytes[6..<8])
        guard (200...4000).contains(tempo) else { return nil }
        let beats = [0.5, 0.75, 1.0]
        let laneCount = shared ? ClipCommand.laneCount + 1 : full ? ClipCommand.laneCount : 4
        let slotCount = bytes.count == 25 ? 0 : bytes.count == 45 ? 1 : 4
        let inserts = 8 + laneCount * 4
        let extras = inserts + slotCount * laneCount * 5
        let denoise = extras + slotCount * laneCount * 4
        var values = Self.playbackDefaults.lanes
        if shared { values.append(values[0]) }
        for lane in 0..<laneCount {
            let i = 8 + lane * 4
            let division = Int(bytes[i + 3])
            guard bytes[i] <= 100, let space = Space(rawValue: bytes[i + 1]),
                  bytes[i + 2] <= 100, beats.indices.contains(division) else { return nil }
            // Both insert banks are slot-major, then lane.
            var slots = [Insert?](repeating: nil, count: 4)
            for slot in 0..<slotCount {
                let record = slot * laneCount + lane
                let p = inserts + 5 * record, id = bytes[p]
                let x = extras + 4 * record
                let changes: [UInt8] = extended ? Array(bytes[x..<x + 4]) : [0, 0, 0, 0]
                guard id <= 15 || id == 17 || id == 19 || (extended && id <= 45) ||
                        (bytes.count == Self.rackFrameSize && (20...45).contains(id)),
                      id != 18 || (changes[0] ^ 12) < 13, // lush S is the native default
                      id != 11 || (changes[1] <= 2 && changes[2] <= 4),
                      id != 14 || bytes[p + 1] <= 2, id != 19 || bytes[p + 1] < 24 else { return nil }
                if id != 0 {
                    slots[slot] = Insert(id: id, first: bytes[p + 1], second: bytes[p + 2], third: bytes[p + 3],
                                    mix: bytes[p + 4], changes: changes, tempo: tempo)
                }
            }
            // AVAudioUnitDelay accepts up to two seconds.
            let amount = noise ? bytes[denoise + lane] : Self.defaultNoise
            guard amount <= 100 else { return nil }
            values[lane] = Lane(slots: slots, denoise: amount, reverb: Float(bytes[i]), space: space,
                                delay: Float(bytes[i + 2]), seconds: min(2, 600 * beats[division] / Double(tempo)))
        }
        bus = shared ? values.removeLast() : nil
        lanes = values
    }
}

/// A disk read may finish on either side of PAUSE, MIX, STOP or a newer hit.
/// Keep launch state separate from the PCM cache: a warm slice is not a cue.
package struct ClipLaunchQueue {
    private var pausedAt: TimeInterval?
    package private(set) var paused = false
    // 500 ms at 300 BPM is 20 thirty-seconds. Leave room for USB bursts
    // but bound even a malformed stream. Never evict the imminent attack.
    private var lanes: [Int: [ClipCommand]] = [:]
    package var pending: [Int: ClipCommand] { lanes.compactMapValues(\.first) }
    package func first(_ lane: Int) -> ClipCommand? { lanes[lane]?.first }

    package init() {}

    package mutating func receive(_ command: ClipCommand, received: TimeInterval? = nil) {
        let lane = command.lane
        switch command.op {
        case .pause:
            if !paused { pausedAt = received }
            paused = true
        case .resume:
            // Translate every waiting deadline, including cold reads. Already
            // armed audio freezes on the player timeline, not in this queue.
            if paused {
                for i in lanes.keys {
                    lanes[i] = lanes[i]?.map { cue in
                        var moved = cue
                        if cue.leadMS > 0, let start = cue.launchTime,
                           let pausedAt, let received, received >= pausedAt {
                            moved.launchTime = start + received - pausedAt
                        } else { moved.launchTime = nil }
                        return moved
                    }
                }
            }
            pausedAt = nil
            paused = false
        case .stop, .laneStop, .mark:
            if command.op == .stop { paused = false; pausedAt = nil }
            lanes = lanes.filter { !command.stops($0.value[0]) }
        case .mix:
            lanes[lane] = lanes[lane]?.map { cue in
                var mixed = cue
                mixed.volume = command.volume
                mixed.pan = command.pan
                return mixed
            }
        case .prepare:
            if first(lane)?.sharesSlice(with: command) != true { cancel(lane) }
        case .trigger, .switchTake, .takeStart, .takeLock, .seek, .preview:
            guard command.takeID != 0 else { cancel(lane); return }
            var hit = command
            hit.launchTime = received
            if hit.leadMS > 0, let prior = lanes[lane]?.last, prior.sharesSlice(with: hit),
               prior.leadMS > 0, let time = prior.launchTime, let received {
                // Firmware sends in order and cancels before retiming. A stale
                // or duplicate timestamp in a USB burst isn't a cancellation.
                guard time + Double(prior.leadMS) / 1000 < received + Double(hit.leadMS) / 1000,
                      (lanes[lane]?.count ?? 0) < 32 else { return }
                lanes[lane]?.append(hit)
            } else {
                // Immediate controls, changed kits and repositioning supersede
                // a forecast. Never queue a series of stale scrub previews.
                lanes[lane] = [hit]
            }
        default: break
        }
    }

    package mutating func cancel(_ lane: Int) { lanes[lane] = nil }

    package mutating func take(for slice: ClipCommand) -> ClipCommand? {
        let lane = slice.lane
        guard let hit = first(lane), hit.sharesSlice(with: slice), !paused || hit.op == .preview else { return nil }
        lanes[lane]?.removeFirst()
        if lanes[lane]?.isEmpty == true { cancel(lane) }
        return hit
    }
}

public struct ClipPreview: Sendable {
    static let columns = 96
    public let centiseconds: Int
    public let peaks: [UInt8]

    /// The display is normalized to the loudest sample, never the audio itself.
    public init(samples: UnsafeBufferPointer<Float>, sampleRate: Int) {
        centiseconds = min(6000, (samples.count * 100 + sampleRate / 2) / sampleRate)
        var maxima = [Float](repeating: 0, count: Self.columns)
        for column in maxima.indices {
            let start = samples.count * column / Self.columns
            let end = samples.count * (column + 1) / Self.columns
            var peak: Float = 0
            for sample in samples[start..<end] where sample.isFinite { peak = max(peak, abs(sample)) }
            maxima[column] = peak
        }
        let loudest = maxima.max() ?? 0
        peaks = maxima.map { loudest == 0 ? 0 : UInt8(($0 / loudest * 127).rounded()) }
    }
}

/// One immutable CAF per ID. Only the final move publishes a recording to the browser.
public struct ClipStore: Sendable {
    let directory: URL
    public init(directory: URL) { self.directory = directory }

    private func url(_ id: Int) -> URL { directory.appendingPathComponent("\(id).caf") }

    public func file(_ id: Int) -> URL? {
        guard id > 0, FileManager.default.fileExists(atPath: url(id).path) else { return nil }
        return url(id)
    }

    public func save(_ temporary: URL) throws -> Int {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var id: Int
        repeat { id = Int.random(in: 1..<(1 << 28)) } while file(id) != nil
        try fm.moveItem(at: temporary, to: url(id)) // moveItem also refuses to replace an existing file.
        return id
    }

    public func recordings() throws -> [(date: Date, id: Int)] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return [] }
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        var takes: [(date: Date, id: Int)] = []
        for file in files where file.pathExtension == "caf" {
            guard let number = Int(file.deletingPathExtension().lastPathComponent), (1..<(1 << 28)).contains(number),
                  let date = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { continue }
            takes.append((date, number))
        }
        takes.sort { ($0.date, $0.id) < ($1.date, $1.id) }
        return takes
    }

    public func step(from id: Int, previous: Bool) throws -> Int? {
        let takes = try recordings()
        guard let index = takes.firstIndex(where: { $0.id == id }) else {
            return previous ? takes.last?.id : takes.first?.id
        }
        return takes[(index + (previous ? takes.count - 1 : 1)) % takes.count].id
    }
}
