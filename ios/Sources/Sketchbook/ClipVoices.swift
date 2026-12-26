#if os(iOS)
import AVFAudio
import AudioToolbox
import CLoomDSP
import SketchCore

/// Capture stays mono. CLIPS pairs dry and cleaned PCM at the original rate.
enum ClipPCM {
    static let rate = ListeningPCM.rate
    static let seconds = 60
    static let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
    // The CAF on disk is 16-bit PCM. Only the in-memory mix uses Float32.
    static var recordingSettings: [String: Any] {
        [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
         AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16]
    }

    static func read(_ url: URL) throws -> AVAudioPCMBuffer {
        let file = try AVAudioFile(forReading: url)
        guard file.processingFormat.sampleRate == format.sampleRate, file.processingFormat.channelCount == 1,
              file.length > 0 else { throw SketchError.invalid }
        let count = min(Int(file.length), rate * seconds)
        let length = AVAudioFrameCount(count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: length) else {
            throw SketchError.invalid
        }
        try file.read(into: buffer, frameCount: length)
        guard buffer.frameLength == length else { throw SketchError.invalid }
        return buffer
    }

    // The two planes are versions of one mono source, not a stereo recording.
    static let pair = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2)!

    /// Confined to the decode queue. CAFs are immutable; changing the trim
    /// or reversing a take must not require learning a different noise floor.
    // NSCache is thread-safe; cached PCM is read-only after publication.
    final class PlaybackCache: @unchecked Sendable {
        private let takes = NSCache<NSURL, AVAudioPCMBuffer>()
        init() { takes.totalCostLimit = rate * seconds * 2 * MemoryLayout<Float>.stride }

        func slice(_ url: URL, trim: ClipCommand, remaining: Int) throws -> AVAudioPCMBuffer? {
            let source: AVAudioPCMBuffer
            if let cached = takes.object(forKey: url as NSURL) {
                source = cached
            } else {
                let mono = try ClipPCM.read(url)
                guard trim.trim(frames: Int(mono.frameLength)).count <= remaining else { return nil }
                guard let audio = AVAudioPCMBuffer(pcmFormat: pair, frameCapacity: mono.frameLength),
                      let data = audio.floatChannelData else { throw SketchError.invalid }
                audio.frameLength = mono.frameLength
                data[0].update(from: mono.floatChannelData![0], count: Int(mono.frameLength))
                loom_take_clean(data[0], data[1], mono.frameLength)
                takes.setObject(audio, forKey: url as NSURL, cost: Int(audio.frameLength)*2*MemoryLayout<Float>.stride)
                source = audio
            }
            let range = trim.trim(frames: Int(source.frameLength))
            guard !range.isEmpty, range.count <= remaining else { return nil }
            if range.count == Int(source.frameLength), trim.mode != .reverse { return source }
            // Copy just the trim so a tiny slice cannot pin an entire long CAF.
            guard let part = AVAudioPCMBuffer(pcmFormat: pair, frameCapacity: AVAudioFrameCount(range.count)) else {
                throw SketchError.invalid
            }
            part.frameLength = part.frameCapacity
            for c in 0..<2 {
                let dest = part.floatChannelData![c]
                dest.update(from: source.floatChannelData![c] + range.lowerBound, count: range.count)
                if trim.mode == .reverse {
                    var samples = UnsafeMutableBufferPointer(start: dest, count: range.count)
                    samples.reverse()
                }
            }
            return part
        }
    }

    /// Keep the original closed CAF until the full set is durable. Write
    /// bounded chunks; a 60-second session never needs 16 full-size buffers.
    static func split(_ url: URL, passes: ClipPasses, store: ClipStore, appendingTo id: Int?, capacity: Int) throws -> Int {
        let source = try AVAudioFile(forReading: url)
        guard source.processingFormat.sampleRate == Double(rate), source.processingFormat.channelCount == 1,
              let plan = passes.split(frames: Int(source.length), rate: rate),
              let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 8192) else {
            throw SketchError.invalid
        }
        var parts: [URL] = []
        defer { for file in parts { try? FileManager.default.removeItem(at: file) } }
        for range in plan.ranges.prefix(capacity) {
            let part = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".caf")
            parts.append(part)
            let out = try AVAudioFile(forWriting: part, settings: source.fileFormat.settings)
            for chunk in try passes.chunks(for: range, rate: rate) {
                if let start = chunk.source { source.framePosition = AVAudioFramePosition(start) }
                var remaining = chunk.count
                while remaining > 0 {
                    let count = min(buffer.frameCapacity, AVAudioFrameCount(remaining))
                    if chunk.source == nil {
                        buffer.frameLength = count
                        buffer.floatChannelData![0].update(repeating: 0, count: Int(count))
                    } else {
                        try source.read(into: buffer, frameCount: count)
                        guard buffer.frameLength > 0 else { throw SketchError.invalid }
                    }
                    try out.write(from: buffer)
                    remaining -= Int(buffer.frameLength)
                }
            }
            out.close()
        }
        if let id {
            _ = try store.appendTakes(parts, to: id)
            return id // Keep the selected take and its trim on the instrument.
        }
        let group = try store.saveGroup(parts)
        return group.ids[min(plan.preferred, group.ids.count - 1)]
    }

    static func preview(_ url: URL) throws -> ClipPreview {
        let buffer = try read(url)
        return withExtendedLifetime(buffer) {
            ClipPreview(samples: UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)),
                        sampleRate: rate)
        }
    }
}

/// A stable, writable stereo point before the delay and reverb, including
/// stutters and stretched audio. No graph changes while turning PRESETS.
private final class LaneInsert {
    let unit = AVAudioUnitEQ(numberOfBands: 1)
    let state: OpaquePointer

    init() throws {
        unit.bands[0].bypass = true
        guard let state = loom_insert_create() else { throw SketchError.invalid }
        guard loom_insert_attach(state, unit.audioUnit) == noErr else {
            loom_insert_free(state)
            throw SketchError.invalid
        }
        self.state = state
    }

    deinit {
        if loom_insert_detach(state, unit.audioUnit) == noErr { loom_insert_free(state) }
    }
}

// Decode dry/clean before time stretch so neither pitch processing nor the
// stereo rack can alter the relationship between the two versions.
private final class TakePlayer {
    let player = AVAudioPlayerNode()
    private let unit = AVAudioUnitEQ(numberOfBands: 1)
    private let state: OpaquePointer
    var amount: UInt8 = 0 { didSet { loom_take_set(state, amount, pan) } }
    var pan: Float = 0 { didSet { loom_take_set(state, amount, pan) } }

    init() throws {
        unit.bands[0].bypass = true
        guard let state = loom_take_create() else { throw SketchError.invalid }
        guard loom_take_attach(state, unit.audioUnit) == noErr else {
            loom_take_free(state)
            throw SketchError.invalid
        }
        self.state = state
    }

    func connect(_ engine: AVAudioEngine, to destination: AVAudioNode) {
        let level = AVAudioMixerNode()
        engine.attach(player)
        engine.attach(level)
        engine.attach(unit)
        engine.connect(player, to: level, format: ClipPCM.pair)
        engine.connect(level, to: unit, format: ClipPCM.pair)
        engine.connect(unit, to: destination, format: ClipPCM.pair)
    }

    deinit {
        if loom_take_detach(state, unit.audioUnit) == noErr { loom_take_free(state) }
    }
}

/// Each lane owns its own schedule and last rendered slice. A chord must not cancel sibling hits.
// Confined to ClipPlayback's serial queue (the separate, dry calibration
// instance stays on main). Audio taps never mutate the graph directly.
final class ClipVoices {
    private let queue: DispatchQueue
    private let engine = AVAudioEngine()
    private var micTap: UUID?
    var hasVocalMonitor: Bool { micTap != nil }
    private var lastMicBuffer = ContinuousClock.now
    var micFlowing: Bool { engine.isRunning && lastMicBuffer.duration(to: .now) < .seconds(2) }
    var hasHits: Bool { voices.values.contains { $0.hit != nil } }
    private var voices: [Int: LaneVoice] = [:]
    private var projectTempo: Int?
    private var fx: ClipFX?
    private let clipMixer = AVAudioMixerNode()
    private let bus: LaneInsert?

    private struct Hit {
        let serial: Int
        let command: ClipCommand
        let buffer: AVAudioPCMBuffer
        let offset: Int
        let takeNumber: Int?
        var sourceEnded = false
        // A retrigger shares a running player timeline. Keep the prior
        // playhead visible until the new buffer actually takes over.
        var outgoing: (origin: AVAudioFramePosition, offset: Int)?
        var origin: AVAudioFramePosition = 0
        var startsAt: TimeInterval?
        var pauseLead: TimeInterval?
        var pausedHead: Int?
        var finished = false
        var frames: Int { Int(buffer.frameLength) }
    }

    // Keep a lane's nodes together for the life of this engine. Retriggers and
    // splices can reuse them without cutting tails or rewiring other players.
    private final class LaneVoice {
        let take: TakePlayer
        let stutter: TakePlayer
        var player: AVAudioPlayerNode { take.player }
        let stretch = AVAudioUnitTimePitch()
        let insert: LaneInsert
        let delay = AVAudioUnitDelay()
        let reverb = AVAudioUnitReverb()
        private var fx: ClipFX.Lane?
        var hit: Hit?
        var motion: DispatchSourceTimer?
        var held: (effect: ClipThrow, beat: Double, start: Int)?
        private var mixValue: ClipCommand?

        init(engine: AVAudioEngine, output: AVAudioMixerNode) throws {
            // Finish all fallible DSP setup before touching a live graph.
            take = try TakePlayer()
            stutter = try TakePlayer()
            insert = try LaneInsert()
            let stereo = ClipPCM.pair, mixer = AVAudioMixerNode()
            engine.attach(mixer)
            engine.attach(stretch)
            stretch.pitch = 0 // cents; changing rate must never change pitch
            stretch.bypass = true
            engine.attach(insert.unit)
            engine.attach(delay)
            engine.attach(reverb)
            reverb.wetDryMix = 0
            reverb.bypass = true
            delay.delayTime = 0.25
            delay.feedback = 36
            delay.wetDryMix = 0
            take.connect(engine, to: stretch)
            engine.connect(stretch, to: mixer, format: stereo)
            stutter.connect(engine, to: mixer)
            engine.connect(mixer, to: insert.unit, format: stereo)
            engine.connect(insert.unit, to: delay, format: stereo)
            engine.connect(delay, to: reverb, format: stereo)
            // Add only the completed branch to a free mixer bus. The engine
            // may already be rendering siblings or the live microphone.
            engine.connect(reverb, to: output, format: stereo)
        }

        func setRate(_ speed: Float) {
            stretch.rate = speed
            // Even at unity the time-pitch algorithm can buffer several windows.
            stretch.bypass = speed == 1
        }

        func setFX(_ lane: ClipFX.Lane) {
            let old = fx
            guard old != lane else { return }
            fx = lane
            if old?.denoise != lane.denoise {
                take.amount = lane.denoise
                stutter.amount = lane.denoise
            }
            if old?.slots != lane.slots {
                lane.applyInserts(to: insert.state)
            }
            if lane.reverb > 0 && (old?.space != lane.space || old?.reverb == 0) {
                switch lane.space {
                case .room: reverb.loadFactoryPreset(.mediumRoom)
                case .hall: reverb.loadFactoryPreset(.largeHall)
                case .plate: reverb.loadFactoryPreset(.plate)
                }
            }
            reverb.wetDryMix = lane.reverb
            reverb.bypass = lane.reverb == 0
            if lane.reverb == 0 { reverb.reset() }
            if held?.effect != .echo { applyDelay() }
        }

        private func applyDelay() {
            if let fx, fx.delay > 0, delay.delayTime != fx.seconds { delay.delayTime = fx.seconds }
            delay.wetDryMix = fx?.delay ?? 0
            if delay.wetDryMix == 0 { delay.reset() }
        }

        func silenceFX() {
            loom_insert_reset(insert.state)
            _ = loom_insert_peak(insert.state)
            delay.reset()
            reverb.reset()
        }

        var head: Int {
            guard let hit else { return 0 }
            if let paused = hit.pausedHead { return paused }
            let sample = player.lastRenderTime.flatMap { player.playerTime(forNodeTime: $0) }?.sampleTime ?? 0
            if sample < hit.origin, let prior = hit.outgoing {
                return prior.offset + Int(max(0, sample - prior.origin))
            }
            return hit.offset + Int(max(0, sample - hit.origin))
        }

        func mix(_ command: ClipCommand) {
            mixValue = command
            stutter.player.volume = command.volume
            stutter.pan = command.pan
            applyMix()
            if command.volume == 0 { silenceFX() }
        }

        func applyMix() {
            guard let value = mixValue else { return }
            var elapsed = 0.0
            if let held, held.effect == .pan || held.effect == .chop {
                elapsed = Double(max(0, head - held.start)) / Double(ClipPCM.rate)
            }
            let result = (held?.effect ?? .off).mix(level: value.volume, pan: value.pan, elapsed: elapsed, beat: held?.beat ?? 0.5)
            player.volume = result.level
            take.pan = result.pan
        }

        func clearThrow() {
            if held?.effect == .echo {
                delay.reset()
                applyDelay()
            }
            held = nil
            motion?.cancel()
            motion = nil
            stutter.player.stop()
            applyMix()
        }

        func stop() {
            hit = nil
            clearThrow()
            player.stop()
            stretch.reset()
            silenceFX()
        }
    }

    private var serial = 0
    private let playing: (Int, Int?) -> Void
    private let idle: () -> Void

    init(fx: ClipFX?, queue: DispatchQueue = .main, playing: @escaping (Int, Int?) -> Void, idle: @escaping () -> Void) throws {
        self.queue = queue
        self.playing = playing
        self.idle = idle
        self.fx = fx
        // The mic continues straight to mainMixerNode, outside the clip rack.
        bus = try fx == nil ? nil : LaneInsert()
        if let bus {
            engine.attach(clipMixer)
            engine.attach(bus.unit)
            engine.connect(clipMixer, to: bus.unit, format: ClipPCM.pair)
            engine.connect(bus.unit, to: engine.mainMixerNode, format: ClipPCM.pair)
            fx?.bus?.applyInserts(to: bus.state)
        }
        // Sound check starts the engine before the first cue. Warm its
        // one dry branch before recording the calibration probes.
        if fx == nil { _ = try requireVoice(for: 0) }
    }

    private func requireVoice(for lane: Int) throws -> LaneVoice {
        guard (0..<ClipCommand.laneCount).contains(lane) else { throw SketchError.invalid }
        if let existing = voices[lane] { return existing }
        let voice = try LaneVoice(engine: engine, output: bus == nil ? engine.mainMixerNode : clipMixer)
        if let fx { voice.setFX(fx.lanes[lane]) }
        voices[lane] = voice
        return voice
    }

    func prepare(_ lane: Int) throws {
        guard voices[lane] == nil else { return }
        _ = try requireVoice(for: lane)
    }

    /// AVAudioPlayerNode's next .interrupts buffer must not replace an
    /// attack which hasn't rendered yet. Keep later cues in the rolling
    /// queue until the current attack has a running sample timeline.
    func armedUntil(_ lane: Int) -> TimeInterval? { voices[lane]?.hit?.startsAt }

    func setTempo(_ bpm: Int) {
        guard projectTempo != bpm else { return }
        projectTempo = bpm
        // Keep the queued buffers and their source playheads intact.
        for voice in voices.values {
            guard let command = voice.hit?.command, command.followsTempo else { continue }
            voice.setRate(command.playbackRate(at: bpm))
        }
    }

    func setFX(_ next: ClipFX) {
        // Remember the entire snapshot, but don't wake unused lanes.
        if let bus, fx?.bus?.slots != next.bus?.slots {
            (next.bus ?? ClipFX.playbackDefaults.lanes[0]).applyInserts(to: bus.state)
        }
        fx = next
        for (lane, voice) in voices { voice.setFX(next.lanes[lane]) }
    }

    func meterFrame() -> [UInt8]? {
        var peaks = [UInt8](repeating: 0, count: ClipCommand.laneCount)
        for (lane, voice) in voices {
            let peak = loom_insert_peak(voice.insert.state)
            // Half-dB steps above -48 dBFS. Zero is silence, not a fader.
            if peak > 0 { peaks[lane] = UInt8(clamping: max(0, Int((96 + 40 * log10f(peak)).rounded()))) }
        }
        return peaks.contains(where: { $0 != 0 }) ? ClipCommand.mixerPeaks(peaks) : nil
    }

    // Engine suspension is for audio-route changes, not transport: a paused
    // backing must not silence the microphone or a subsequent scrub grain.
    func pause() { engine.pause() }

    func resume() throws {
        if !engine.isRunning { engine.prepare(); try engine.start() }
    }

    // Dedicated dry graph for a sound check. Use the very same player,
    // unprocessed lane, mixer and immediate launch as a synchronized take.
    func playCalibrationClick(_ buffer: AVAudioPCMBuffer, recording: AVAudioRecorder) throws -> Int {
        guard engine.isRunning, recording.isRecording else { throw SketchError.interrupted }
        let player = try requireVoice(for: 0).player
        player.stop()
        player.scheduleBuffer(buffer)
        let cursor = recording.currentTime
        player.play()
        guard (0...5).contains(cursor) else { throw SketchError.interrupted }
        return Int((cursor * Double(ClipPCM.rate)).rounded())
    }

    var estimatedRoundTrip: Int {
        let session = AVAudioSession.sharedInstance()
        let input = ClipTiming.markFrame(cursor: 0, age: 0, inputLatency: session.inputLatency,
                                         ioBuffer: session.ioBufferDuration)
        let output = ClipTiming.outputFrames(presentation: engine.outputNode.presentationLatency,
                                             outputLatency: session.outputLatency, ioBuffer: session.ioBufferDuration)
        return input + Int(output.rounded())
    }

    static var hostNow: TimeInterval { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }

    private static func hostTime(_ seconds: TimeInterval) -> AVAudioTime {
        AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: seconds))
    }

    func pausePlayback() {
        if let bus { loom_insert_reset(bus.state) }
        let now = Self.hostNow
        for (i, voice) in voices {
            guard let hit = voice.hit, hit.pausedHead == nil, hit.command.op != .preview else { continue }
            let head = voice.head
            voice.hit?.pausedHead = head
            if let at = hit.startsAt, at > now { voice.hit?.pauseLead = at - now }
            playing(i, nil)
            voice.player.pause()
            voice.stutter.player.pause()
            voice.silenceFX()
        }
    }

    func resumePlayback(correction: Int) throws {
        guard voices.values.contains(where: { $0.hit?.pausedHead != nil }) else { return }
        try resume()
        guard engine.isRunning else { throw SketchError.interrupted }
        let session = AVAudioSession.sharedInstance()
        for (i, voice) in voices {
            guard let hit = voice.hit, hit.pausedHead != nil else { continue }
            if hit.pauseLead == nil && !hit.finished {
                let path = ClipTiming.outputFrames(presentation: engine.outputNode.presentationLatency,
                                                   outputLatency: session.outputLatency,
                                                   ioBuffer: session.ioBufferDuration) + Double(correction)
                let stretch = voice.stretch.bypass ? 0 : voice.stretch.auAudioUnit.latency
                let skip = max(0, path) / Double(ClipPCM.rate) + stretch
                    + Double(fx?.lanes[i].processingFrames ?? 0) / Double(ClipPCM.rate)
                if rejoin(i, skip: skip) {
                    if voice.held?.effect == .stutter { voice.stutter.player.play() }
                    playing(i, hit.takeNumber)
                    continue
                }
            }
            voice.hit?.pausedHead = nil
            if let remaining = hit.pauseLead {
                let at = Self.hostNow + remaining
                voice.hit?.pauseLead = nil
                voice.hit?.startsAt = at
                if hit.origin == 0 { voice.player.play(at: Self.hostTime(at)) }
                else { voice.player.play() }
            } else if !hit.finished { voice.player.play() }
            if !hit.sourceEnded { playing(i, hit.takeNumber) }
            if voice.held?.effect == .stutter { voice.stutter.player.play() }
        }
    }

    private var songTaps = false

    func recordSong(_ mix: SongMix) throws {
        guard !hasVocalMonitor, !songTaps else { throw SketchError.interrupted }
        // Keep the mixer rendering through empty scenes and before the first clip.
        _ = try requireVoice(for: 0)
        let input = engine.inputNode, output = engine.mainMixerNode
        for format in [input.outputFormat(forBus: 0), output.outputFormat(forBus: 0)] {
            guard format.channelCount >= 2, format.sampleRate == Double(mix.rate),
                  format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else { throw SketchError.interrupted }
        }
        // Input is deliberately NOT connected to the mixer or headphones.
        func tap(_ node: AVAudioNode, _ source: SongMix.Source) {
            node.installTap(onBus: 0, bufferSize: 2048, format: nil) { buffer, time in
                guard time.isHostTimeValid, buffer.format.sampleRate == Double(mix.rate),
                      buffer.format.channelCount >= 2, buffer.stride == 1,
                      let planes = buffer.floatChannelData else { mix.fail(); return }
                let count = Int(buffer.frameLength)
                if count == 0 { return }
                mix.append(source, at: AVAudioTime.seconds(forHostTime: time.hostTime),
                           left: UnsafeBufferPointer(start: planes[0], count: count),
                           right: UnsafeBufferPointer(start: planes[1], count: count))
            }
        }
        tap(input, .master)
        tap(output, .clips)
        songTaps = true
        try resume()
    }

    func removeSongTaps() {
        guard songTaps else { return }
        songTaps = false
        engine.inputNode.removeTap(onBus: 0)
        engine.mainMixerNode.removeTap(onBus: 0)
    }

    /// The live branch is output-only. AVAudioRecorder writes the mic independently.
    func monitorMic(level: Float, canMonitor: () -> Bool, peak: @escaping (Float) -> Void) throws {
        guard canMonitor() else { throw SketchError.interrupted }
        if !hasVocalMonitor {
            // Pause, not stop: keep scheduled backing buffers across an input change.
            if engine.isRunning { engine.pause() }
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0,
                  format.commonFormat == .pcmFormatFloat32 else { throw SketchError.interrupted }
            // Keep the mic at its native format. input.volume controls just its bus
            // on the main mixer, downstream of both the tap and the dry recorder.
            engine.connect(input, to: engine.mainMixerNode, format: format)
            input.volume = 0
            let id = UUID()
            micTap = id
            lastMicBuffer = .now
            input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self, queue] buffer, _ in
                guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
                let measured = ClipMonitor.inputPeak(channels, count: Int(buffer.format.channelCount),
                                                     frames: Int(buffer.frameLength), stride: buffer.stride)
                queue.async { [weak self] in
                    // Re-enabling uses the same input node. Reject the previous tap.
                    guard let self, self.micTap == id else { return }
                    self.lastMicBuffer = .now
                    peak(measured)
                }
            }
        }
        try resume()
        guard canMonitor(), engine.isRunning else { throw SketchError.interrupted }
        engine.inputNode.volume = level
    }

    func muteMic() {
        if hasVocalMonitor { engine.inputNode.volume = 0 }
    }

    func removeMic() {
        guard hasVocalMonitor else { return }
        muteMic()
        micTap = nil
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        engine.disconnectNodeOutput(input)
    }

    func stop() {
        muteMic()
        for voice in voices.values { voice.stop() }
        if let bus { loom_insert_reset(bus.state) }
        engine.stop()
        removeSongTaps()
        removeMic()
    }

    func stopLane(_ lane: Int) {
        guard let voice = voices[lane], voice.hit != nil else { return }
        voice.stop()
        playing(lane, nil)
        if !hasHits {
            if let bus { loom_insert_reset(bus.state) }
            idle()
        }
    }

    func stopAtBoundary(_ boundary: ClipCommand) {
        for (lane, voice) in voices {
            if let hit = voice.hit, boundary.stops(hit.command) { stopLane(lane) }
        }
    }

    private func portion(_ source: AVAudioPCMBuffer, from start: Int, count: Int) throws -> AVAudioPCMBuffer {
        // Keep both planes aligned without copying a minute on the main thread.
        guard start >= 0, count > 0, start + count <= Int(source.frameLength),
              let samples = source.floatChannelData else { throw SketchError.invalid }
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        list.unsafeMutablePointer.pointee.mNumberBuffers = 2
        for c in 0..<2 {
            list[c] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(count * MemoryLayout<Float>.stride),
                                  mData: UnsafeMutableRawPointer(samples[c] + start))
        }
        guard let part = AVAudioPCMBuffer(pcmFormat: source.format, bufferListNoCopy: list.unsafeMutablePointer,
                                          deallocator: { [source] _ in withExtendedLifetime(source) {} }) else {
            throw SketchError.invalid
        }
        part.frameLength = AVAudioFrameCount(count)
        return part
    }

    /// Always schedule one finite grain, even when previewing a very short loop.
    /// Ramp both edges for two milliseconds to avoid clicks while scrubbing.
    private func grain(_ command: ClipCommand, buffer: AVAudioPCMBuffer, offset: Int) throws -> AVAudioPCMBuffer {
        let frames = Int(buffer.frameLength)
        let count = command.previewLength(from: offset, frames: frames)
        guard count > 0, let part = AVAudioPCMBuffer(pcmFormat: ClipPCM.pair, frameCapacity: AVAudioFrameCount(count)) else {
            throw SketchError.invalid
        }
        part.frameLength = part.frameCapacity
        let source = buffer.floatChannelData!, output = part.floatChannelData!
        let ramp = min(ClipPCM.rate / 500, max(1, count / 2))
        for i in 0..<count {
            let gain = Float(min(ramp, i, count - i - 1)) / Float(ramp)
            for c in 0..<2 { output[c][i] = source[c][(offset + i) % frames] * gain }
        }
        return part
    }

    /// Sample the player clock only when the clip screen is actually visible.
    func position(_ lane: Int, showing sound: ClipCommand) -> Double? {
        guard let voice = voices[lane], let hit = voice.hit,
              hit.command.sharesSlice(with: sound), hit.frames > 0 else { return nil }
        let frame = voice.head
        guard frame < hit.frames || sound.mode == .loop else { return nil }
        if hit.command.op == .preview,
           frame - hit.offset >= hit.command.previewLength(from: hit.offset, frames: hit.frames) { return nil }
        let phase = Double(frame % hit.frames) / Double(hit.frames)
        return (Double(sound.start) + Double(sound.end - sound.start) * (sound.mode == .reverse ? 1 - phase : phase)) / 127
    }

    func mix(_ command: ClipCommand) {
        voices[command.lane]?.mix(command)
    }

    /// Throw over the voice that's already running. Stutter uses a second
    /// player; the dry player never seeks, so it comes back on the beat.
    func effect(_ command: ClipCommand) {
        guard let voice = voices[command.lane], let hit = voice.hit else { return }
        voice.clearThrow()
        guard hit.command.op != .preview else { return }
        if hit.finished {
            voice.hit = nil
            if !hasHits { idle() }
            return
        }
        guard engine.isRunning, let effect = ClipThrow(rawValue: command.argument), effect != .off else { return }
        let head = voice.head, beat = command.beatSeconds
        switch effect {
        case .stutter:
            guard head < hit.frames || hit.command.mode == .loop else { return }
            let length = min(hit.frames, Int((Double(ClipPCM.rate) * beat / 4).rounded()))
            let start = min(head % hit.frames, hit.frames - length)
            guard let loop = try? portion(hit.buffer, from: start, count: length) else { return }
            voice.stutter.player.scheduleBuffer(loop, at: nil, options: .loops)
            if hit.pausedHead == nil { voice.stutter.player.play() }
        case .echo:
            voice.delay.delayTime = beat / 2
            voice.delay.wetDryMix = 36
        case .pan, .chop:
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(12))
            timer.setEventHandler { [weak voice] in
                if let voice, voice.hit?.pausedHead == nil { voice.applyMix() }
            }
            voice.motion = timer
            timer.resume()
        case .mute: voice.silenceFX()
        case .off: break
        }
        voice.held = (effect, beat, head)
        voice.applyMix()
    }

    func trigger(_ command: ClipCommand, buffer: AVAudioPCMBuffer, takeNumber: Int,
                 correction: Int, reportLimit: (Bool) -> Void, canPlay: () -> Bool) throws -> Bool {
        let lane = command.lane, existing = voices[lane], previous = existing?.hit
        guard var offset = command.spliceOffset(after: previous?.command, head: existing?.head ?? 0,
                                                previousFrames: previous?.frames ?? 0, frames: Int(buffer.frameLength)) else {
            if command.op.isPositioned { stopLane(lane) }
            return false
        }
        // A lock can carry a mix change without changing the sounding take.
        if command.op == .takeLock, previous?.buffer === buffer,
           previous?.command.followsTempo == command.followsTempo {
            mix(command)
            return true
        }
        let voice = try requireVoice(for: lane)
        try resume()
        guard canPlay(), engine.isRunning else { throw SketchError.interrupted }
        let player = voice.player, stretch = voice.stretch
        var deadline: TimeInterval?
        let session = AVAudioSession.sharedInstance()
        let now = AVAudioTime.seconds(forHostTime: mach_absolute_time())
        if command.leadMS > 0 {
            deadline = ClipTiming.renderTime(command, tempo: projectTempo, now: now,
                presentation: engine.outputNode.presentationLatency, outputLatency: session.outputLatency,
                ioBuffer: session.ioBufferDuration, stretchLatency: stretch.auAudioUnit.latency,
                lane: fx?.lanes[lane], correction: correction)
        }
        if command.op == .trigger || command.op == .takeStart || command.op == .seek {
            reportLimit(command.leadMS > 0 && deadline == nil)
        }
        // Join late launches at the transport's position, not from where the
        // FM-1 asked: the time spent reading the take must not delay the pass.
        if deadline == nil {
            let late = ClipTiming.catchUp(command, tempo: projectTempo, now: now,
                presentation: engine.outputNode.presentationLatency, outputLatency: session.outputLatency,
                ioBuffer: session.ioBufferDuration, stretchLatency: stretch.auAudioUnit.latency,
                lane: fx?.lanes[lane], correction: correction)
            let frames = Int(buffer.frameLength)
            let skip = Int((late * Double(ClipPCM.rate) * Double(command.playbackRate(at: projectTempo))).rounded())
            if skip > 0 {
                if command.mode == .loop { offset = (offset + skip) % frames }
                else if offset + skip < frames { offset += skip }
                else {
                    if command.op.isPositioned { stopLane(lane) }
                    return false
                }
            }
        }
        let first: AVAudioPCMBuffer
        if command.op == .preview { first = try grain(command, buffer: buffer, offset: offset) }
        else if offset > 0 { first = try portion(buffer, from: offset, count: Int(buffer.frameLength) - offset) }
        else { first = buffer }
        // For an occupied lane, enqueue the replacement on the player's
        // sample timeline. Stopping it on receipt would chop up to 600 ms
        // off the preceding phrase. Player time also freezes with PAUSE.
        let speed = command.playbackRate(at: projectTempo)
        var replacement: AVAudioTime?
        if let deadline, let previous, !previous.sourceEnded, player.isPlaying,
           let render = player.lastRenderTime, render.isHostTimeValid,
           let position = player.playerTime(forNodeTime: render), position.isSampleTimeValid {
            let interval = deadline - AVAudioTime.seconds(forHostTime: render.hostTime)
            if interval > 0 && interval < 1 {
                let frames = AVAudioFramePosition((interval * position.sampleRate * Double(stretch.rate)).rounded())
                let origin = position.sampleTime + frames
                if origin > 0 { replacement = AVAudioTime(sampleTime: origin, atRate: position.sampleRate) }
            }
        }
        voice.clearThrow()
        if replacement == nil {
            player.stop()
            stretch.reset()
        }
        voice.setRate(speed)
        voice.mix(command)
        serial += 1
        let hit = serial
        let shownTake = command.op == .preview ? nil : takeNumber
        voice.hit = Hit(serial: hit, command: command, buffer: buffer, offset: offset, takeNumber: shownTake,
                        outgoing: replacement == nil ? nil : previous.map { ($0.origin, $0.offset) },
                        origin: replacement?.sampleTime ?? 0, startsAt: deadline)
        schedule(lane, first: first, at: replacement)
        if replacement == nil {
            if let deadline, deadline > Self.hostNow { player.play(at: Self.hostTime(deadline)) }
            else {
                if deadline != nil { reportLimit(true) }
                player.play()
            }
        }
        playing(lane, shownTake)
        return true
    }

    private func schedule(_ lane: Int, first: AVAudioPCMBuffer, at replacement: AVAudioTime?) {
        guard let voice = voices[lane], let current = voice.hit else { return }
        let player = voice.player, hit = current.serial
        let options: AVAudioPlayerNodeBufferOptions = replacement == nil ? [] : .interrupts
        if current.command.mode == .loop && current.command.op != .preview {
            if current.offset > 0 { player.scheduleBuffer(first) }
            player.scheduleBuffer(current.buffer, at: replacement, options: options.union(.loops))
        } else {
            player.scheduleBuffer(first, at: replacement, options: options, completionCallbackType: .dataPlayedBack) { [weak self, queue] _ in
                // Allow audible tails after a one-shot, but never keep the mic
                // or graph running indefinitely. Retriggers invalidate this cleanup.
                queue.async { [weak self] in
                    guard let self, let voice = self.voices[lane], voice.hit?.serial == hit else { return }
                    voice.hit?.sourceEnded = true
                    self.playing(lane, nil)
                    let fx = self.fx?.lanes[lane]
                    let wet = fx?.hasTail == true || self.fx?.bus?.hasTail == true
                    self.finish(lane, hit: hit, after: wet ? 6 : 2)
                }
            }
        }
    }

    /// RESUME arrives as the FM-1's own audio resumes. A paused player would
    /// continue from its frozen frame and stay behind by the whole output path
    /// until the next scheduled loop start. Re-enter that far into the take.
    private func rejoin(_ lane: Int, skip: Double) -> Bool {
        guard let voice = voices[lane], let hit = voice.hit, let head = hit.pausedHead,
              hit.origin == 0, !hit.sourceEnded, hit.command.op != .preview else { return false }
        let frames = hit.frames
        guard frames > 0 else { return false }
        var start = head + Int((skip * Double(ClipPCM.rate) * Double(voice.stretch.rate)).rounded())
        if hit.command.mode == .loop { start %= frames }
        guard start < frames,
              let first = try? (start > 0 ? portion(hit.buffer, from: start, count: frames - start) : hit.buffer)
        else { return false }
        voice.player.stop()
        voice.stretch.reset()
        serial += 1
        voice.hit = Hit(serial: serial, command: hit.command, buffer: hit.buffer, offset: start,
                        takeNumber: hit.takeNumber)
        schedule(lane, first: first, at: nil)
        voice.player.play()
        return true
    }

    private func finish(_ lane: Int, hit: Int, after seconds: Double) {
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, let voice = self.voices[lane], voice.hit?.serial == hit else { return }
            if voice.held?.effect == .stutter {
                voice.hit?.finished = true
                return
            }
            self.stopLane(lane)
        }
    }
}
#endif
