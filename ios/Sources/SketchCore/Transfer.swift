import Foundation

// Mirrors rp_num/rp_pack in samples.c and the messages in sketch.c.
struct Frame {
    enum Command: UInt8 { case offer = 72, get, data, done, cancel, pull, poll, hello, context = 82, openSlot }
    static let prefix: [UInt8] = [0xf0, 0x7d, 0x46, 0x4c]
    static let chunk = 196
    let command: Command
    let id: Int
    let body: [UInt8]

    init(_ command: Command, _ id: Int, _ body: [UInt8]) {
        self.command = command
        self.id = id
        self.body = body
    }

    init?(_ bytes: [UInt8]) {
        guard bytes.count >= 9, bytes.starts(with: Self.prefix), bytes.last == 0xf7,
              let cmd = Command(rawValue: bytes[4]) else { return nil }
        self.init(cmd, Self.number(bytes[5..<8]), Array(bytes.dropFirst(8).dropLast()))
    }

    var bytes: [UInt8] { Self.prefix + [command.rawValue] + Self.encode(id) + body + [0xf7] }

    static func encode(_ value: Int, width: Int = 3) -> [UInt8] {
        (0..<width).map { UInt8((value >> (7 * $0)) & 127) }
    }
    static func number(_ bytes: ArraySlice<UInt8>) -> Int {
        bytes.reversed().reduce(0) { ($0 << 7) | Int($1) }
    }
    static func pack(_ data: Data) -> [UInt8] {
        var result = [UInt8]()
        for start in stride(from: data.startIndex, to: data.endIndex, by: 7) {
            let group = data[start..<min(start + 7, data.endIndex)]
            result.append(group.reversed().reduce(UInt8(0)) { ($0 << 1) | ($1 >> 7) })
            result.append(contentsOf: group.map { $0 & 127 })
        }
        return result
    }
    static func unpack(_ bytes: ArraySlice<UInt8>, count: Int) throws -> Data {
        guard bytes.count == count + (count + 6) / 7 else { throw SketchError.invalid }
        var result = Data(), high: UInt8 = 0
        for (i, b) in bytes.enumerated() {
            if i % 8 == 0 { high = b } else {
                result.append(b | ((high & 1) << 7))
                high >>= 1
            }
        }
        guard high == 0 else { throw SketchError.invalid }
        return result
    }
}

// CoreMIDI may split a SysEx across packets or interleave realtime bytes.
struct Framer {
    private var partial = [UInt8]()
    mutating func accept(_ byte: UInt8) -> Frame? { packet(byte).flatMap(Frame.init) }
    mutating func packet(_ byte: UInt8) -> [UInt8]? {
        if byte >= 0xf8 { return nil }
        if byte == 0xf0 { partial = [byte] }
        else if byte == 0xf7 {
            defer { partial.removeAll(keepingCapacity: true) }
            if !partial.isEmpty { return partial + [byte] }
        } else if byte >= 0x80 || partial.count >= 235 {
            partial.removeAll(keepingCapacity: true)
        } else if !partial.isEmpty { partial.append(byte) }
        return nil
    }
}

/// A paired MIDI device is not a Sketchbook connection until it answers the
/// version probe on the same pair of endpoints.
public struct BluetoothProbe {
    private let id: Int
    private var framer = Framer()

    public init() { id = Int.random(in: 1..<0x100000) }

    public var request: [UInt8] { Frame(.hello, id, []).bytes }

    public mutating func accept(_ bytes: [UInt8]) -> Bool {
        var confirmed = false
        for byte in bytes {
            if let frame = framer.accept(byte), frame.command == .hello,
               frame.id == id, frame.body == [1] { confirmed = true }
        }
        return confirmed
    }
}

/// A single foreground session, driven serially by the MIDI adapter or host simulator.
public final class Transfer {
    public enum Status {
        case idle, requesting, receiving, confirming, sending, saved(Sketch), previewSound(PreviewSound), selectSamples([Sketch]), loaded, openedSlot(Int), openedNewProject, unloadedSlot(Int), installedSlot(Int), namedProject, failed(SketchError)
    }
    // 4 is only a bank read now. Never fall back to legacy append (4) or volatile swap (6).
    private enum Wire { static let rolling: UInt8 = 5, sound: UInt8 = 7, trackSample: UInt8 = 10, kit: UInt8 = 11 }
    private enum ProjectMove {
        case open(Int), unload(Int), install(Sketch, Int), name(Int, String)

        var destination: Int {
            switch self {
            case .open(let slot): slot
            case .unload(let slot): 3 + slot
            case .install(_, let slot): 6 + slot
            case .name: 10
            }
        }
        func allowed(_ slots: FollowProjectSlots) -> Bool {
            switch self {
            case .open(let slot): slot == 0 ? slots.canOpenNewProject : slots.canOpen(slot)
            case .unload(let slot): slots.canUnload && slots.active == slot
            case .install(_, let slot): slots.canInstall(in: slot)
            case .name(let id, let name): slots.supportsLibrary && slots.block == nil && slots.loadedSong == nil &&
                (1...0x0fffffff).contains(id) && !name.isEmpty
            }
        }
        var wire: [UInt8] {
            let code = [UInt8(destination)]
            switch self {
            case .install(let take, _): return code + Frame.encode(take.project.count) + Frame.encode(Int(take.checksum), width: 5)
            case .name(let id, _): return code + Frame.encode(id, width: 4)
            default: return code
            }
        }
    }
    private struct Job {
        let id: Int, length: Int, crc: Int
        let kind: Kind
        var bytes: Data
        var session: Int? = nil
        var backup: SoundBackup? = nil
        var position = 0
        var openingSlot: ProjectMove? = nil
        var installing: Int? = nil
        var openingGeneration: Int? = nil
        // Only an original track-sample OFFER may negotiate a smaller copy.
        var sampleTarget: [UInt8]? = nil
    }
    private var job: Job?
    private var framer = Framer()
    private var listener = Int.random(in: 1..<0x100000)
    private var pollExpires: TimeInterval = 0
    private var soundPollExpires: TimeInterval = 0
    private var followID = Int.random(in: 1..<0x100000)
    private var followPending: Int?
    private var followLastSend: TimeInterval?
    private var followFreshSince: TimeInterval?
    private var followResponseDeadline: TimeInterval?
    private var followVersion: UInt8 = 0
    public private(set) var followStatus: FollowStatus = .connecting
    /// Counts accepted readouts, including ones identical to the last.
    public private(set) var followReadouts = 0
    private struct Audition {
        let target: PresetTarget
        let after: Sketch
        let step: SoundStep?
        var before: Sketch?
    }
    private var audition: Audition?
    private enum PreviewRead { case preset, kit }
    private var readingPreview: PreviewRead?
    /// A sequence recall first reads the target track, for its hit and trick pool.
    private var pendingSequence: Sketch?
    private var trails: [PresetTarget: PresetTrail] = [:]
    private var trailGeneration: Int?
    public private(set) var soundHistoryRevision = 0
    private var rolling: (session: Int, id: UUID)?
    private var delivered = [Int: Data]() // retry after a lost DONE, per track
    private var backup: ConnectionBackup?
    public private(set) var backupProgress: BackupProgress?
    private var checking: Bool { backup != nil && backupProgress != .waiting }
    public var automatic: Bool { checking || (job?.session != nil && job?.openingSlot == nil) }
    private let persist: (Sketch) throws -> Void
    private let send: ([UInt8]) throws -> Void
    public private(set) var status: Status = .idle
    public var busy: Bool { checking || job != nil }

    public func backUpConnection(in library: Library, current: @escaping () -> [Sketch]) {
        guard !busy else { return }
        stopPolling()
        backup = ConnectionBackup(library: library, current: current, persist: persist)
        // The system archive and SMP_READ are USB-only. On a confirmed
        // wireless link, ask for just the working project using Sketchbook.
        if bluetooth { readWorkingProject(); return }
        backupProgress = .savedSlots
        status = .idle
        deadline = now + 5
        do { try send(ArchiveStream.request) }
        catch { abort(.interrupted, notify: false) }
    }

    public func retryWorkingProject() {
        guard !busy, backupProgress == .waiting else { return }
        readWorkingProject()
    }

    private func readWorkingProject() {
        stopPolling()
        backup?.state = .working
        backupProgress = .working
        request(.project)
    }

    /// Consume terminal events once. A later poll or disconnect should not
    /// present an old sample picker or announce an earlier save again.
    public func consumeStatus() -> Status {
        defer { if !busy { status = .idle } }
        return status
    }
    public var progress: Double {
        guard let job, job.length > 0 else { return 0 }
        return Double(job.position) / Double(job.length)
    }
    public private(set) var deadline: TimeInterval?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    public init(persist: @escaping (Sketch) throws -> Void, send: @escaping ([UInt8]) throws -> Void) {
        self.persist = persist
        self.send = send
    }

    private func finish(_ result: Status) {
        audition = nil
        readingPreview = nil
        pendingSequence = nil
        job = nil
        deadline = nil
        status = result
    }

    private func abort(_ error: SketchError, notify: Bool = true) {
        if let job, notify {
            let reason: UInt8 = error == .storage ? 5 : (error == .incompatible ? 6 : 3)
            try? send(Frame(.cancel, job.id, [reason]).bytes)
        }
        if checking {
            if case .samples = backupProgress, error != .storage, error != .interrupted {
                backup?.skipSamples()
                readWorkingProject()
                return
            }
            if error == .busy, backupProgress == .working {
                backup?.state = .waiting
                backupProgress = .waiting
            } else {
                backupProgress = .failed(error)
                backup = nil
            }
            finish(.idle)
        } else { finish(.failed(error)) }
    }

    /// Set on a fresh binding; USB retains its original 196-byte chunk size.
    public var bluetooth = false

    public func disconnect() {
        if checking { finish(.idle) }
        backup = nil
        backupProgress = nil
        framer = Framer()
        listener = Int.random(in: 1..<0x100000)
        rolling = nil
        delivered.removeAll()
        stopPolling()
        stopFollowing()
        followVersion = 0
        trails.removeAll()
        trailGeneration = nil
        soundHistoryRevision += 1
        guard let job else { return }
        abort(mayHaveApplied(job) ? .unknownResult : .interrupted, notify: false)
    }

    public func checkTimeout(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let deadline, time >= deadline else { return }
        framer = Framer()
        guard let job else { abort(.waiting); return }
        let uncertain = mayHaveApplied(job)
        // If the final acknowledgement was lost, keep the actual pre-send sound
        // available so the user can recover it after checking the instrument.
        if uncertain { recordAudition() }
        abort(uncertain ? .unknownResult : .waiting, notify: job.openingSlot == nil)
    }

    private func mayHaveApplied(_ job: Job) -> Bool {
        if job.openingSlot != nil { return true }
        if case .sending = status { return job.length > 0 && job.position == job.length }
        return false
    }

    /// An idle poll is intentionally unanswered. Never block manual transfers
    /// waiting for playback, a change, or older firmware to reply.
    public func poll() {
        guard !busy else { return }
        pollExpires = now + 3
        do { try send(Frame(.poll, listener, []).bytes) }
        catch { pollExpires = 0; finish(.failed(.interrupted)) }
    }

    public func pollSounds() {
        guard !busy else { return }
        soundPollExpires = now + 3
        do { try send(Frame(.poll, listener, [Wire.sound]).bytes) }
        catch { soundPollExpires = 0; finish(.failed(.interrupted)) }
    }

    public func stopPolling() { pollExpires = 0; soundPollExpires = 0 }

    public func pollFollow(canSend: Bool = true, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard canSend, !busy else {
            // Keep the visible page while another operation owns MIDI. Give the
            // next query a full response window without making old targets fresh.
            followPending = nil
            followLastSend = nil
            followResponseDeadline = nil
            return
        }
        if let deadline = followResponseDeadline, time >= deadline {
            followStatus = .unavailable
        }
        let interval = followStatus == .unavailable ? 2.0 : followPending == nil ? 0.5 : 1.0
        guard followLastSend.map({ time - $0 >= interval }) ?? true else { return }
        if followResponseDeadline == nil { followResponseDeadline = time + 2 }
        followLastSend = time
        followID = followID % 0xFFFFF + 1
        followPending = followID
        // Each generation ignores unknown queries. Probe newest first and
        // stop sending fallback queries once their replacement is confirmed.
        do {
            for version in (followVersion...4).reversed() {
                try send(Frame(.context, followID, version == 0 ? [] : [version]).bytes)
            }
        } catch { followPending = nil }
    }

    public func stopFollowing() {
        followPending = nil
        followLastSend = nil
        followFreshSince = nil
        followResponseDeadline = nil
        followStatus = .connecting
    }

    private func receiveFollow(_ frame: Frame) -> Bool {
        guard frame.id == followPending, let sent = followLastSend, now - sent < 2,
              let context = FollowContext(frame.body) else { return false }
        followPending = nil
        followReadouts += 1
        let receivedAt = now
        followFreshSince = receivedAt
        followResponseDeadline = receivedAt + 2
        if let slots = context.projectSlots { followVersion = slots.supportsLibrary ? 4 : slots.supportsNewProject ? 3 : 2 }
        else if context.supportsInstantPresets { followVersion = 1 }
        if let generation = context.projectGeneration, trailGeneration != generation {
            trails.removeAll()
            trailGeneration = generation
            soundHistoryRevision += 1
        }
        let previous = followStatus
        followStatus = .following(context)
        return previous != followStatus
    }

    public func openSlot(_ slot: Int, in context: FollowContext) {
        guard FollowProjectSlots.numbers.contains(slot) else { return }
        switchProject(.open(slot), in: context)
    }

    public func openNewProject(in context: FollowContext) { switchProject(.open(0), in: context) }

    public func unloadSlot(_ slot: Int, in context: FollowContext) {
        switchProject(.unload(slot), in: context)
    }

    public func identifyProject(_ song: Int, name: String, in context: FollowContext) {
        switchProject(.name(song, name), in: context)
    }

    public func installProject(_ sketch: Sketch, in slot: Int, context: FollowContext) {
        guard !busy else { return }
        do {
            try sketch.validate()
            guard let song = sketch.songID else { throw SketchError.invalid }
            switchProject(.install(try sketch.tagged(song), slot), in: context)
        } catch { finish(.failed(.invalid)) }
    }

    private func switchProject(_ move: ProjectMove, in context: FollowContext) {
        guard !busy else { return }
        guard case .following(let live) = followStatus, live.projectGeneration == context.projectGeneration,
              let slots = live.projectSlots, slots == context.projectSlots, move.allowed(slots),
              let generation = context.projectGeneration, let fresh = followFreshSince, now - fresh < 2 else {
            finish(.failed(.target)); return
        }
        stopPolling()
        followFreshSince = nil
        followPending = nil
        let id = Int.random(in: 1..<0x100000)
        job = Job(id: id, length: 0, crc: 0, kind: .project, bytes: Data(),
                  openingSlot: move, openingGeneration: generation)
        deadline = now + 5
        status = .requesting
        do { try send(Frame(.openSlot, id, Frame.encode(generation) + move.wire).bytes) }
        catch { abort(.interrupted, notify: false) }
    }

    public func capture(_ kind: Kind) {
        guard !busy else { return }
        request(kind)
    }

    /// Read the working sound only. Kits are never library presets or a write target.
    public func requestPreviewSound(in context: FollowContext? = nil, kit: Bool = false) {
        guard !busy else { return }
        if let context {
            guard context.primaryKind == .sequence, (context.engine == 8) == kit,
                  case .following(let live) = followStatus, live == context,
                  let fresh = followFreshSince, now - fresh < 2 else {
                finish(.failed(.target)); return
            }
        }
        stopPolling()
        readingPreview = kit ? .kit : .preset
        request(.preset, target: context?.trackTarget)
    }

    public func cancelPreviewSound() {
        guard readingPreview != nil, let job else { return }
        try? send(Frame(.cancel, job.id, [2]).bytes)
        finish(.idle)
    }

    private func request(_ kind: Kind, target: PresetTarget? = nil) {
        let id = Int.random(in: 1..<0x100000)
        job = Job(id: id, length: 0, crc: 0, kind: kind, bytes: Data())
        deadline = now + 5
        status = .requesting
        let wire = readingPreview == .kit ? Wire.kit : kind.rawValue
        do { try send(Frame(.pull, id, [wire] + (target?.wire ?? [])).bytes) }
        catch { abort(.interrupted, notify: false) }
    }

    public func recall(_ sketch: Sketch) {
        guard !busy else { return }
        if sketch.kind == .sequence {
            do { try sketch.validate() } catch { abort(.invalid, notify: false); return }
            stopPolling()
            request(.sequence)
            pendingSequence = sketch
            return
        }
        offer(sketch, bytes: sketch.project)
    }

    private func offer(_ sketch: Sketch, bytes: Data) {
        do {
            try sketch.validate()
            // Firmware-initiated IDs occupy the other half of the 21-bit range.
            let id = Int.random(in: 1..<0x100000)
            let length = bytes.count, crc = Int(Project.checksum(bytes))
            let sample = sketch.kind == .sample
            var target: [UInt8] = []
            if sample, case .following(let context) = followStatus {
                guard let fresh = followFreshSince, now - fresh < 2, let track = context.trackTarget else {
                    throw SketchError.target
                }
                target = track.wire
            }
            job = Job(id: id, length: length, crc: crc, kind: sketch.kind, bytes: bytes,
                      sampleTarget: sample ? target : nil)
            deadline = now + (sample ? 5 : 22)
            status = sample ? .sending : .confirming
            // A legacy kind 8 would ask to save the whole project on old firmware.
            let type = sample ? Wire.trackSample : sketch.kind.rawValue
            let offer = [type] + Frame.encode(length) + Frame.encode(crc, width: 5)
            try send(Frame(.offer, id, offer + target).bytes)
        } catch { abort(error as? SketchError ?? .interrupted, notify: false) }
    }

    /// Extended FULL: room (excluding the flash prefix), refused length and
    /// CRC, then the generation/track/engine to pin even a non-Follow retry.
    private func retrySample(_ current: Job, target: [UInt8], refusal: [UInt8]) {
        let room = Frame.number(refusal[1..<4]), destination = Array(refusal.suffix(5))
        guard room < current.length, Frame.number(refusal[4..<7]) == current.length,
              Frame.number(refusal[7..<12]) == current.crc, destination[3] < 8, destination[4] < 127 else {
            finish(.failed(.invalid)); return
        }
        guard target.isEmpty || target == destination else { finish(.failed(.target)); return }
        do {
            guard let bytes = try MicSample.compact(current.bytes, fitting: room) else {
                finish(.failed(.full)); return
            }
            let crc = Int(Project.checksum(bytes))
            var id = Int.random(in: 1..<0x100000)
            if id == current.id { id = id % 0xFFFFF + 1 }
            job = Job(id: id, length: bytes.count, crc: crc, kind: .sample, bytes: bytes)
            deadline = now + 5
            let offer = [Wire.trackSample] + Frame.encode(bytes.count) + Frame.encode(crc, width: 5)
            try send(Frame(.offer, id, offer + destination).bytes)
        } catch { abort(error as? SketchError ?? .interrupted, notify: false) }
    }

    public func recentSound(_ step: SoundStep, in context: FollowContext) -> String? {
        guard let target = context.presetTarget else { return nil }
        return trails[target]?.sound(step)?.name
    }

    public func auditionPreset(_ preset: Sketch, in context: FollowContext) {
        startAudition(preset, in: context, step: nil)
    }

    public func stepSound(_ step: SoundStep, in context: FollowContext) {
        guard let target = context.presetTarget, let preset = trails[target]?.sound(step) else { return }
        startAudition(preset, in: context, step: step)
    }

    private func startAudition(_ preset: Sketch, in context: FollowContext, step: SoundStep?) {
        guard !busy else { return }
        guard let target = context.presetTarget else { finish(.failed(.incompatible)); return }
        guard case .following(let live) = followStatus, live.presetTarget == target,
              let fresh = followFreshSince, now - fresh < 2, preset.kind == .preset else {
            finish(.failed(.target)); return
        }
        do {
            try preset.validate()
            guard preset.project[16] == target.engine else { throw SketchError.target }
            stopPolling()
            audition = Audition(target: target, after: preset, step: step)
            let id = Int.random(in: 1..<0x100000)
            job = Job(id: id, length: 0, crc: 0, kind: .preset, bytes: Data())
            deadline = now + 5
            status = .requesting
            try send(Frame(.pull, id, [Kind.preset.rawValue] + target.wire).bytes)
        } catch { abort(error as? SketchError ?? .interrupted, notify: false) }
    }

    private func recordAudition() {
        guard let audition, let before = audition.before else { return }
        trails[audition.target, default: PresetTrail()].applied(before: before, after: audition.after, step: audition.step)
        soundHistoryRevision += 1
    }

    private func sendAudition(after snapshot: Sketch, ending read: Job) throws {
        guard var audition, snapshot.project[16] == audition.target.engine else { throw SketchError.target }
        audition.before = snapshot
        self.audition = audition
        // Release the snapshot read before offering the checked replacement.
        try send(Frame(.done, read.id, Frame.encode(read.crc, width: 5)).bytes)
        var id = Int.random(in: 1..<0x100000)
        if id == read.id { id = id % 0xFFFFF + 1 }
        let after = audition.after, length = after.project.count, crc = Int(after.checksum)
        job = Job(id: id, length: length, crc: crc, kind: .preset, bytes: after.project)
        deadline = now + 5
        status = .sending
        let beforeCRC = Int(Project.checksum(Data(snapshot.project.dropFirst(4))))
        let offer: [UInt8] = [9] + Frame.encode(length) + Frame.encode(crc, width: 5)
        try send(Frame(.offer, id, offer + audition.target.wire + Frame.encode(beforeCRC, width: 5)).bytes)
    }

    /// Ignore clock, note and partial packets in the UI. A complete exchange
    /// (including an unsolicited HOME + SAVE) can arrive in one callback.
    @discardableResult public func receive(_ bytes: [UInt8]) -> Bool {
        var receivedFrame = false
        for byte in bytes {
            guard let packet = framer.packet(byte) else { continue }
            do {
                if let frame = Frame(packet) {
                    if frame.command == .context {
                        if receiveFollow(frame) { receivedFrame = true }
                    } else {
                        receivedFrame = true
                        try process(frame)
                    }
                } else if checking, job == nil, let backup, backup.expects(packet) {
                    receivedFrame = true
                    let next = try backup.accept(packet)
                    backupProgress = backup.state
                    deadline = now + 5
                    if backup.state == .working { readWorkingProject() }
                    else if let next { try send(next) }
                }
            } catch { abort(error as? SketchError ?? .interrupted) }
        }
        return receivedFrame
    }

    private func sessionID(_ session: Int) -> UUID {
        if let rolling, rolling.session == session { return rolling.id }
        delivered.removeAll()
        let id = UUID()
        rolling = (session, id)
        return id
    }

    private func process(_ frame: Frame) throws {
        let id = frame.id, body = frame.body
        if frame.command == .offer {
            let requested = job?.id == id && job?.length == 0
            // A finger can lift while the selected sound's offer is in flight.
            // Low IDs only answer our requests; never accept a late one as a save.
            if !requested && id < 0x100000 {
                try? send(Frame(.cancel, id, [2]).bytes)
                return
            }
            let switching = requested && job?.openingSlot != nil
            guard !busy || requested else { try? send(Frame(.cancel, id, [1]).bytes); return }
            let kit = body.first == Wire.kit
            let sound = body.first == Wire.sound
            let auto = sound || body.first == Wire.rolling
            guard body.count == (sound ? 14 : auto ? 12 : 9),
                  let kind = Kind(rawValue: sound || kit ? 2 : auto ? 1 : body[0]) else {
                try send(Frame(.cancel, id, [6]).bytes)
                abort(.incompatible, notify: false)
                return
            }
            if auto && !switching && now > (sound ? soundPollExpires : pollExpires) {
                try? send(Frame(.cancel, id, [2]).bytes)
                return
            }
            let length = Frame.number(body[1..<4])
            let session = auto ? Frame.number(body[9..<12]) : nil
            let expected = switching ? (body.first == Wire.rolling && session == job?.openingGeneration) :
                (!auto && kit == (readingPreview == .kit) && kind == job?.kind)
            guard requested ? expected : (id >= 0x100000 && (kind == .project || sound)),
                  (kit ? length == PreviewSound.kitLength : kind.accepts(length)), body[8] <= 15 else {
                try send(Frame(.cancel, id, [3]).bytes)
                abort(.invalid, notify: false)
                return
            }
            stopPolling()
            let openingSlot = switching ? job?.openingSlot : nil
            var backup: SoundBackup?
            if sound, let session {
                guard (1...8).contains(body[12]), body[13] <= 3 else {
                    try send(Frame(.cancel, id, [3]).bytes)
                    finish(.failed(.invalid)); return
                }
                backup = SoundBackup(session: sessionID(session), slot: body[13] == 0 ? nil : Int(body[13]),
                                     track: Int(body[12]))
            }
            job = Job(id: id, length: length, crc: Frame.number(body[4..<9]), kind: kind,
                      bytes: Data(), session: session, backup: backup, openingSlot: openingSlot)
            status = .receiving
            deadline = now + 5
            try send(Frame(.get, id, Frame.encode(0)).bytes)
            return
        }
        guard var current = job, id == current.id else { return }
        if frame.command == .cancel {
            if body.first == 8, body.count == 17, current.position == 0, let target = current.sampleTarget {
                retrySample(current, target: target, refusal: body)
                return
            }
            let reasons: [UInt8: SketchError] = [1: .busy, 2: .declined, 3: .invalid, 4: .waiting, 5: .storage, 6: .incompatible, 7: .target, 8: .full]
            abort(reasons[body.first ?? 0] ?? .interrupted, notify: false)
            return
        }
        if let move = current.openingSlot, current.position == current.length, case .sending = status,
           frame.command == .done, body == [UInt8(move.destination)] {
            switch move {
            case .open(let slot): finish(slot == 0 ? .openedNewProject : .openedSlot(slot))
            case .unload(let slot): finish(.unloadedSlot(slot))
            case .name: finish(.namedProject)
            case .install(let take, let slot):
                // The same transaction now runs in reverse, after SEL on LOOM.
                job = Job(id: id, length: take.project.count, crc: Int(take.checksum), kind: .project,
                          bytes: take.project, installing: slot)
                status = .confirming
                deadline = now + 22
            }
            return
        }
        let pos = current.position, count = min(bluetooth ? 56 : Frame.chunk, current.length - pos)
        deadline = now + 5
        if current.openingSlot == nil, frame.command == .done, case .sending = status, count == 0,
           body == Frame.encode(current.crc, width: 5) {
            recordAudition()
            finish(current.installing.map(Status.installedSlot) ?? .loaded)
            return
        }
        guard count > 0, body.count >= 3, Frame.number(body.prefix(3)) == pos else { throw SketchError.invalid }
        current.position += count
        switch (status, frame.command) {
        case (.receiving, .data):
            let piece = try Frame.unpack(body.dropFirst(3), count: count)
            job = nil // Avoid copying the entire sample bank on each append.
            current.bytes.append(piece)
            job = current
            if current.position < current.length {
                try send(Frame(.get, id, Frame.encode(current.position)).bytes)
            } else {
                let crc = Project.checksum(current.bytes)
                guard Int(crc) == current.crc else { throw SketchError.invalid }
                if readingPreview == .kit {
                    guard current.bytes.starts(with: [21, 0, 0, 0]) else { throw SketchError.incompatible }
                    finish(.previewSound(.kit(current.bytes)))
                } else if current.kind == .sample {
                    // A bank read is a browse operation. The user chooses what to store.
                    finish(.selectSamples(try SampleBank.samples(current.bytes)))
                } else if let pending = pendingSequence {
                    try? send(Frame(.done, id, Frame.encode(current.crc, width: 5)).bytes)
                    pendingSequence = nil
                    job = nil
                    do {
                        offer(pending, bytes: SequenceImage.isImage(current.bytes)
                              ? try SequenceImage.image(for: pending.project, against: current.bytes) : pending.project)
                    } catch { finish(.failed(error as? SketchError ?? .invalid)) }
                    return
                } else {
                    if current.kind == .sequence, SequenceImage.isImage(current.bytes) {
                        current.bytes = try SequenceImage.record(from: current.bytes)
                    }
                    let rollingID = current.kind == .project ? current.session.map(sessionID) : nil
                    let sketch = try Sketch.captured(current.bytes, as: current.kind,
                                                     rollingID: rollingID, backup: current.backup)
                    if let move = current.openingSlot {
                        // Releasing a slot must never rely on a replaceable rolling file.
                        var receipt = sketch
                        switch move {
                        case .open: break
                        case .install, .unload: receipt = try sketch.keepTake()
                        case .name(let song, let name):
                            receipt = try sketch.keepTake().tagged(song)
                            receipt.name = name
                        }
                        do { try persist(receipt) } catch { throw SketchError.storage }
                        status = .sending
                        try send(Frame(.done, id, Frame.encode(current.crc, width: 5)).bytes)
                        return
                    } else if readingPreview == .preset {
                        finish(.previewSound(.preset(sketch)))
                    } else if audition != nil {
                        try sendAudition(after: sketch, ending: current)
                        return
                    } else if checking, let backup {
                        try backup.storeWorking(sketch)
                        backupProgress = backup.state
                        self.backup = nil
                        finish(.idle)
                    } else if let b = current.backup, delivered[b.track] == current.bytes {
                        finish(.idle)
                    } else {
                        do { try persist(sketch) } catch { throw SketchError.storage }
                        if let b = current.backup { delivered[b.track] = current.bytes }
                        finish(.saved(sketch))
                    }
                }
                try? send(Frame(.done, id, Frame.encode(current.crc, width: 5)).bytes)
            }
        case (.confirming, .get), (.sending, .get):
            guard body.count == 3 else { throw SketchError.invalid }
            let packed = Frame.pack(current.bytes[pos..<current.position])
            job = current
            status = .sending
            try send(Frame(.data, id, body + packed).bytes)
        default: throw SketchError.invalid
        }
    }
}
