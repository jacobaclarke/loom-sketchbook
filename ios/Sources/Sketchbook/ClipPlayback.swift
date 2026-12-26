#if os(iOS)
import AVFAudio
import Foundation
import SketchCore

/// One per wired connection. CoreMIDI submits packets directly; only session
/// ownership, recording and display notifications go through the main actor.
/// The serial queue owns all mutable playback state and never waits on main.
final class ClipPlayback: @unchecked Sendable {
    enum Event {
        case activate, idle, failed
        case meters([UInt8])
        case playing(Int, Int?), timing(Int, Bool)
        case loaded(Int, ClipGroup?), missing(Int)
    }

    private let queue = DispatchQueue(label: "LOOM clip transport", qos: .userInteractive)
    private let decoder = DispatchQueue(label: "LOOM selected takes", qos: .userInitiated)
    private let cache = ClipPCM.PlaybackCache()
    private let store: ClipStore
    private var notify: (@MainActor (Event) -> Void)?
    private var framer = FM1Framer()
    private var closed = false
    private var active = false
    private var requesting = false
    private var correction = 0
    private var engine: ClipVoices?
    private var meterTimer: DispatchSourceTimer?
    private var tempo: Int?
    private var fx = ClipFX.playbackDefaults
    private var effects: [Int: ClipCommand] = [:]
    private var launches = ClipLaunchQueue()
    private var wakes: [Int: TimeInterval] = [:]

    private struct Slices {
        let command: ClipCommand
        let group: ClipGroup?
        var buffers: [Int: AVAudioPCMBuffer]
        var frames: Int { buffers.values.reduce(0) { $0 + Int($1.frameLength) } }
    }
    private var slices: [Int: Slices] = [:]
    private var decoding: [Int: ClipCommand] = [:]
    private var reads = ClipReadOrder()
    private var reading = false

    init(store: ClipStore) { self.store = store }

    func connect(_ notify: @escaping @MainActor (Event) -> Void) {
        queue.sync {
            self.notify = notify
            drain() // A burst can arrive between connecting CoreMIDI and binding the UI.
        }
    }

    private func emit(_ event: Event) {
        guard let notify else { return }
        DispatchQueue.main.async { notify(event) }
    }

    // Never activate an audio session just because a kit arrived. Build the
    // subscribed lanes and their inserts ahead of PLAY, not all eleven buses.
    private func graph() throws -> ClipVoices {
        if let engine { return engine }
        let engine = try ClipVoices(fx: fx, queue: queue, playing: { [weak self] lane, number in
            self?.emit(.playing(lane, number))
        }, idle: { [weak self] in self?.emit(.idle) })
        if let tempo { engine.setTempo(tempo) }
        self.engine = engine
        return engine
    }

    // One timer per playing graph, never a MIDI send on the render thread.
    private func startMeters() {
        guard meterTimer == nil, fx.bus != nil, engine?.hasHits == true else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(40))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.fx.bus != nil, let engine = self.engine, engine.hasHits else {
                self.meterTimer?.cancel()
                self.meterTimer = nil
                return
            }
            if let frame = engine.meterFrame() { self.emit(.meters(frame)) }
        }
        meterTimer = timer
        timer.resume()
    }

    func receive(_ bytes: [UInt8], received: TimeInterval) {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            for frame in self.framer.receive(bytes) {
                if let command = ClipCommand(frame) {
                    // Only the recorder can validate MARK's capture tag and pass.
                    if command.op != .mark { self.handle(command, received: received) }
                } else if let next = ClipFX(frame) {
                    self.fx = next
                    self.engine?.setFX(next)
                    self.startMeters()
                }
            }
        }
    }

    private func handle(_ command: ClipCommand, received: TimeInterval) {
        let lane = command.lane
        switch command.op {
        case .tempo:
            if let bpm = command.projectTempo { tempo = bpm; engine?.setTempo(bpm) }
        case .effect:
            effects[lane] = command.argument == 0 ? nil : command
            engine?.effect(command)
        case .mix:
            launches.receive(command)
            engine?.mix(command)
        case .pause:
            launches.receive(command, received: received)
            wakes.removeAll()
            engine?.pausePlayback()
        case .resume, .stop, .laneStop, .mark:
            let wasPaused = launches.paused
            launches.receive(command, received: received)
            if command.op != .resume {
                wakes = wakes.filter { launches.first($0.key) != nil }
                engine?.stopAtBoundary(command)
            }
            if wasPaused && !launches.paused {
                if active {
                    guard USBClips.hasUSBOutput else { emit(.failed); return }
                    do { try engine?.resumePlayback(correction: correction) }
                    catch { emit(.failed); return }
                }
                drain()
            }
        case .prepare, .trigger, .takeStart, .takeLock, .seek, .switchTake, .preview:
            if command.op == .takeLock && (!active || launches.first(lane) != nil) { return }
            launches.receive(command, received: received)
            if command.op.isPositioned && launches.paused { engine?.stopLane(lane) }
            guard command.takeID != 0 else {
                slices[lane] = nil
                decoding[lane] = nil
                reads.invalidate(lane)
                wakes[lane] = nil
                return
            }
            load(launches.first(lane) ?? command)
            if command.op == .prepare {
                // Give other lanes' selected reads a chance to enter the queue.
                queue.async { [weak self] in
                    guard let self, !self.closed else { return }
                    try? self.graph().prepare(lane)
                }
            }
        default: break
        }
    }

    private func load(_ command: ClipCommand) {
        let lane = command.lane
        if let ready = slices[lane], ready.command.sharesTrim(with: command),
           ready.buffers[command.playbackID(in: ready.group) ?? command.takeID] != nil {
            if decoding.removeValue(forKey: lane) != nil { reads.invalidate(lane) }
            if !ready.command.sharesSlice(with: command) {
                slices[lane] = Slices(command: command, group: ready.group, buffers: ready.buffers)
            }
            pump(lane)
            return
        }
        guard decoding[lane]?.sharesDecode(with: command) != true else { return }
        decoding[lane] = command
        reads.select(command, budget: ClipPCM.rate * ClipPCM.seconds)
        readNext()
    }

    private func readNext() {
        guard !closed, !reading else { return }
        let snapshot = slices
        guard let read = reads.next(used: { snapshot[$0]?.frames ?? 0 }) else { return }
        reading = true
        let command = read.command
        decoder.async(qos: read.alternate == nil ? .userInitiated : .utility) { [weak self, store, cache] in
            let group = read.alternate == nil ? store.group(for: command.takeID) : nil
            var id = read.alternate ?? command.playbackID(in: group) ?? command.takeID
            func decode(_ id: Int) -> AVAudioPCMBuffer? {
                guard let url = store.file(id) else { return nil }
                return try? cache.slice(url, trim: command, remaining: read.remaining)
            }
            var pcm = decode(id)
            if read.alternate == nil, pcm == nil, id != command.takeID {
                id = command.takeID
                pcm = decode(id)
            }
            self?.queue.async { [weak self, id, pcm] in
                self?.decoded(read, group: group, id: id, pcm: pcm)
            }
        }
    }

    private func decoded(_ read: ClipReadOrder.Read, group: ClipGroup?, id: Int, pcm: AVAudioPCMBuffer?) {
        reading = false
        defer { readNext() }
        guard !closed, reads.current(read) else { return }
        let command = read.command, lane = command.lane
        if read.alternate != nil {
            if let pcm { slices[lane]?.buffers[id] = pcm }
            return
        }
        decoding[lane] = nil
        guard let pcm else {
            launches.cancel(lane)
            emit(.missing(command.takeID))
            return
        }
        slices[lane] = Slices(command: command, group: group, buffers: [id: pcm])
        reads.preload(group, after: read, selected: id, frames: Int(pcm.frameLength))
        emit(.loaded(command.takeID, group))
        pump(lane)
    }

    private func drain() {
        for command in launches.pending.values where decoding[command.lane] == nil { load(command) }
    }

    // Only one replacement may occupy an AVAudioPlayerNode at once. The
    // rest of the half-second window lives here, with absolute MIDI times.
    // A wakeup just arms the next buffer; it never times the audible edge.
    private func pump(_ lane: Int) {
        guard let ready = slices[lane], decoding[lane] == nil else { return }
        while let cue = launches.first(lane), !launches.paused || cue.op == .preview {
            guard cue.sharesSlice(with: ready.command) else { return }
            guard active, let engine else {
                if !requesting, notify != nil { requesting = true; emit(.activate) }
                return
            }
            if cue.leadMS > 0, let at = engine.armedUntil(lane) {
                let wake = at + 0.003, delay = wake - ClipVoices.hostNow
                if delay > 0 {
                    if wakes[lane] != wake {
                        wakes[lane] = wake
                        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                            guard let self, self.wakes[lane] == wake else { return }
                            self.wakes[lane] = nil
                            self.pump(lane)
                        }
                    }
                    return
                }
            }
            wakes[lane] = nil
            if !cue.sharesDecode(with: ready.command),
               let preferred = cue.playbackID(in: ready.group), ready.buffers[preferred] == nil {
                load(cue)
                return
            }
            guard let hit = launches.take(for: cue),
                  let id = hit.readyPlaybackID(in: ready.group, available: { ready.buffers[$0] != nil }),
                  let buffer = ready.buffers[id] else { continue }
            do {
                if try engine.trigger(hit, buffer: buffer, takeNumber: ready.group?.number(of: id) ?? 1,
                                      correction: correction, reportLimit: { emit(.timing(lane, $0)) },
                                      canPlay: { USBClips.hasUSBOutput }) {
                    startMeters()
                    if let effect = effects[lane] { engine.effect(effect) }
                } else if !engine.hasHits { emit(.idle) }
            } catch { emit(.failed); return }
        }
    }

    // Session operations are rare synchronous barriers from main. Never
    // hold the scheduler while waiting for permissions, disk I/O or UI.
    func consumeActivation() -> Bool {
        queue.sync {
            // STOP can overtake a UI callback. Don't leave the next PLAY
            // waiting for a request that has already been delivered.
            guard requesting else { return false }
            requesting = false
            return !closed && !active && !launches.pending.isEmpty
        }
    }
    var busy: Bool { queue.sync { launches.paused || !launches.pending.isEmpty } }
    var hasHits: Bool { queue.sync { engine?.hasHits == true } }
    var hasVocalMonitor: Bool { queue.sync { engine?.hasVocalMonitor == true } }
    var micFlowing: Bool { queue.sync { engine?.micFlowing == true } }

    func enable(correction: Int) throws {
        try queue.sync {
            _ = try graph()
            self.correction = correction
            active = true
            requesting = false
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.drain()
            if !self.engineHasWork { self.emit(.idle) }
        }
    }

    func calibrate(_ frames: Int) { queue.async { self.correction = frames } }
    func pause() { queue.sync { engine?.pause() } }
    func resume() throws { try queue.sync { try engine?.resume() } }
    func position(_ lane: Int, showing sound: ClipCommand) -> Double? {
        queue.sync { engine?.position(lane, showing: sound) }
    }
    func recordSong(_ mix: SongMix) throws { try queue.sync { try graph().recordSong(mix) } }
    func removeSongTaps() { queue.sync { engine?.removeSongTaps() } }
    func muteMic() { queue.sync { engine?.muteMic() } }
    func removeMic() { queue.sync { engine?.removeMic() } }
    func monitorMic(level: Float, peak: @escaping @MainActor (Float) -> Void) throws {
        try queue.sync {
            try graph().monitorMic(level: level, canMonitor: {
                Self.validMic && USBClips.hasUSBOutput
            }, peak: { value in DispatchQueue.main.async { peak(value) } })
        }
    }
    private static var validMic: Bool {
        let inputs = AVAudioSession.sharedInstance().currentRoute.inputs
        return inputs.count == 1 && inputs[0].portType == .builtInMic
    }
    func mark(_ command: ClipCommand) { queue.async { self.handle(command, received: ClipVoices.hostNow) } }

    func appended(_ group: ClipGroup) {
        queue.async {
            // The family index is atomic. Invalidate even a read started just
            // before publication; stale work may not reinstall the old family.
            var commands = self.slices.mapValues(\.command)
            commands.merge(self.decoding) { _, next in next }
            for (lane, command) in commands where group.number(of: command.takeID) != nil {
                self.reads.invalidate(lane)
                self.slices[lane] = nil
                self.decoding[lane] = nil
                self.load(self.launches.first(lane) ?? command)
            }
        }
    }

    private var engineHasWork: Bool { engine?.hasHits == true || !launches.pending.isEmpty }

    @discardableResult func stop(ifIdle: Bool = false, disconnect: Bool = false) -> Bool {
        queue.sync {
            if ifIdle && engineHasWork { return false }
            active = false
            requesting = false
            wakes.removeAll()
            if !ifIdle {
                launches = ClipLaunchQueue()
                effects.removeAll()
            }
            meterTimer?.cancel()
            meterTimer = nil
            engine?.stop()
            if !ifIdle { engine = nil }
            if disconnect { closed = true; notify = nil }
            return true
        }
    }
}
#endif
