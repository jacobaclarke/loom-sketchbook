#if os(iOS)
import AVFAudio
import AudioToolbox
import OSLog
import Foundation
import SketchCore

/// One foreground audio owner. Only a USB connection receives CLIPS commands;
/// a local session can record samples or play takes and presets without a cable.
@MainActor final class USBClips: NSObject, AVAudioRecorderDelegate, AVAudioPlayerDelegate {
    private let sampler: LiveSampler
    private let listening: Listening
    private let usb: Bool
    private var player: AVAudioPlayer?
    private let monitor: ClipMonitor
    private var meterTask: Task<Void, Never>?
    private let send: ([UInt8]) -> Void
    private let report: (String) -> Void
    private var framer = FM1Framer()
    static let recordings = ClipStore(directory: URL.applicationSupportDirectory.appendingPathComponent("LOOM Clips"))
    private let store = USBClips.recordings
    private var previews: [Int: ClipPreview] = [:]
    private let recordingQueue = DispatchQueue(label: "LOOM recording writes", qos: .userInitiated)
    private let waveformQueue = DispatchQueue(label: "LOOM clip previews", qos: .utility)
    private var previewing: Set<Int> = []
    private let playback: ClipPlayback
    private var voices: ClipPlayback? // only while we own the active session
    private var sessionActive = false
    private var shortBufferRequested = false
    private var session: AVAudioSession { AVAudioSession.sharedInstance() }
    private var observers: [NSObjectProtocol] = []
    private var capture: ClipCommand?
    private var passes = ClipPasses()
    private var supportsGroups = false
    private var clipRows = ClipRows()  // CLIPS undo for the FM-1
    private var monitorTask: Task<Void, Never>?
    private var pendingRecord: Task<Void, Never>?
    private var recorder: AVAudioRecorder?

    init(monitor: ClipMonitor, sampler: LiveSampler, listening: Listening, usb: Bool, playback: ClipPlayback? = nil,
         send: @escaping ([UInt8]) -> Void, report: @escaping (String) -> Void) {
        self.sampler = sampler
        self.listening = listening
        self.usb = usb
        self.playback = playback ?? ClipPlayback(store: Self.recordings)
        self.monitor = monitor
        self.send = send
        self.report = report
        super.init()
        self.playback.connect { [weak self] event in self?.playbackEvent(event) }
        monitor.connected = usb
        monitor.usbOutput = usb && loomOutput
        refreshCalibration()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.observers.isEmpty else { return }
                self.monitor.usbOutput = self.usb && self.loomOutput
                self.refreshCalibration()
                if self.soundCheck != nil, reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue ||
                    !self.loomOutput || (self.soundCheck?.route != nil &&
                        (!self.builtInMic || self.calibrationRoute != self.soundCheck?.route)) {
                    self.cancelCalibration()
                    self.monitor.calibrationNote = "Audio route changed. Check USB and try again."
                }
                guard self.sessionActive || self.monitorTask != nil || self.capture != nil || self.sampler.capturing || self.listening.note != nil else { return }
                if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue ||
                    (self.phoneRoute != nil && self.phoneRoute != self.currentPhoneRoute) ||
                    ((self.voices != nil || self.monitorTask != nil || self.capture != nil || self.referenceUSB) && !self.loomOutput) ||
                    ((self.recorder != nil || self.voices?.hasVocalMonitor == true) && !self.builtInMic) {
                    self.voices?.muteMic()
                    self.interrupt()
                }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                DispatchQueue.main.async { [weak self] in self?.interrupt() }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in self?.interrupt() }
        })
    }

    func disconnect() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        playback.stop(disconnect: true)
        interrupt()
        monitor.disconnect()
    }

    private func loomPort(_ port: AVAudioSessionPortDescription) -> PhoneReturn.Port? {
        PhoneReturn.Port(usb: port.portType == .usbAudio, name: port.portName, id: port.uid)
    }

    nonisolated static var hasUSBOutput: Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        guard outputs.count == 1, let port = outputs.first else { return false }
        return PhoneReturn.Port(usb: port.portType == .usbAudio, name: port.portName, id: port.uid) != nil
    }

    private var loomOutput: Bool { Self.hasUSBOutput }

    private var builtInMic: Bool {
        let inputs = session.currentRoute.inputs
        return inputs.count == 1 && inputs[0].portType == .builtInMic
    }

    // The phone always records through its built-in mic. Match the USB port,
    // hardware clock and actual I/O block size again at playback, not just
    // when the cable connects (the audio session can be inactive then).
    private static let calibrationKey = "clips.loopback.v1"
    private var soundCheck: ClipSoundCheck?
    private var calibrationTask: Task<Void, Never>?
    private var savedCalibration: ClipCalibration? = UserDefaults.standard.data(forKey: USBClips.calibrationKey)
        .flatMap { try? JSONDecoder().decode(ClipCalibration.self, from: $0) }

    private var calibrationRoute: ClipCalibration.Route? {
        guard usb, loomOutput, let port = session.currentRoute.outputs.first else { return nil }
        return ClipCalibration.Route(output: port.uid, sampleRate: session.sampleRate, buffer: session.ioBufferDuration)
    }

    @discardableResult private func refreshCalibration() -> Int {
        guard usb, let savedCalibration else { return 0 }
        let correction = savedCalibration.correction(for: calibrationRoute)
        // While inactive, iOS may report default values instead of the actual
        // USB clock. Show what was saved for this port, but never apply a
        // correction without matching the active session above.
        let sameOutput = loomOutput && session.currentRoute.outputs.first?.uid == savedCalibration.route.output
        let reading = sameOutput ? savedCalibration : nil
        if monitor.calibration != reading { monitor.calibration = reading }
        let mismatch = sessionActive && sameOutput && correction == nil
        if monitor.calibrationMismatch != mismatch { monitor.calibrationMismatch = mismatch }
        playback.calibrate(correction ?? 0)
        return correction ?? 0
    }

    func resetCalibration() {
        guard soundCheck == nil else { return }
        savedCalibration = nil
        playback.calibrate(0)
        UserDefaults.standard.removeObject(forKey: Self.calibrationKey)
        monitor.clearTiming()
        monitor.calibration = nil
        monitor.calibrationMismatch = false
        monitor.calibrationReport = nil
        monitor.calibrationNote = nil
    }

    func cancelCalibration() {
        guard let soundCheck else { return }
        calibrationTask?.cancel()
        soundCheck.stop()
        endCalibration(note: nil)
    }

    private func endCalibration(note: String?) {
        soundCheck = nil
        calibrationTask = nil
        monitor.calibrating = false
        monitor.calibrationLiveDB = nil
        monitor.calibrationNote = note
        deactivateIfIdle()
        refreshCalibration()
    }

    func calibrate() {
        guard soundCheck == nil else { return }
        monitor.calibrationReport = nil
        guard usb, loomOutput else {
            monitor.calibrationNote = "Select the FM-1 as the iPhone audio output."
            return
        }
        guard capture == nil, recorder == nil, pendingRecord == nil, !sampler.capturing,
              !monitor.vocalMonitorEnabled, monitorTask == nil, voices == nil, player == nil,
              listening.note == nil, !receivingPhone, interruptReference == nil,
              !playback.busy, !monitor.transportRunning else {
            monitor.calibrationNote = "Stop playback, recording and Vocal monitor, then try again."
            return
        }
        let check = ClipSoundCheck()
        soundCheck = check
        monitor.calibrating = true
        monitor.calibrationNote = nil
        calibrationTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let allowed = await AVAudioApplication.requestRecordPermission()
            guard let self, !Task.isCancelled, self.soundCheck === check else { return }
            guard allowed else {
                self.endCalibration(note: "Allow Microphone in iPhone Settings → Apps → LOOM Sketchbook.")
                return
            }
            do {
                try await self.prepareMic(.calibration)
                try Task.checkCancellation()
                guard let route = self.calibrationRoute else { throw SketchError.interrupted }
                let report = try await check.run(on: route, monitor: self.monitor) {
                    self.soundCheck === check && self.calibrationRoute == route && self.builtInMic &&
                        !AVAudioApplication.shared.isInputMuted
                }
                guard !Task.isCancelled, self.soundCheck === check else { return }
                guard self.calibrationRoute == route, self.builtInMic,
                      !AVAudioApplication.shared.isInputMuted else { throw SketchError.interrupted }
                guard let report else {
                    self.endCalibration(note: "Incomplete mic recording. Keep Sketchbook open and try again.")
                    return
                }
                self.monitor.calibrationReport = report
                guard let reading = report.reading else {
                    self.endCalibration(note: nil)
                    return
                }
                let data = try JSONEncoder().encode(reading)
                UserDefaults.standard.set(data, forKey: Self.calibrationKey)
                self.savedCalibration = reading
                self.monitor.clearTiming()
                self.endCalibration(note: nil)
            } catch {
                guard self.soundCheck === check else { return }
                if AVAudioApplication.shared.isInputMuted {
                    self.endCalibration(note: "iOS has muted the microphone. Unmute it and try again.")
                } else if !self.builtInMic {
                    self.endCalibration(note: "The iPhone mic isn’t active. Disconnect other audio inputs and try again.")
                } else {
                    self.endCalibration(note: "Calibration stopped. Check the FM-1 USB output and try again.")
                }
            }
        }
    }

    var beforeAudio: () -> Void = {}
    var referenceRemote: (ReferenceRemote) -> Void = { _ in }
    private var interruptReference: (() -> Void)?
    private var referenceUSB = false

    private var receivingPhone = false
    private var recordingSong = false
    private var phoneRoute: PhoneReturn?
    private var currentPhoneRoute: PhoneReturn? {
        let route = session.currentRoute
        return PhoneReturn(inputs: route.inputs.map(loomPort), outputs: route.outputs.map(loomPort),
                           channels: session.inputNumberOfChannels)
    }

    var phoneRouteValid: Bool { phoneRoute != nil && phoneRoute == currentPhoneRoute }

    // Own the same session as clips, but never use prepareMic or monitor the return.
    func beginPhoneReturn(interrupt: @escaping () -> Void) async throws -> [AVAudioSessionChannelDescription] {
        try await openStereoInput(song: false, interrupt: interrupt)
    }

    func beginSong(_ song: Int, store: SongRecordings, interrupt: @escaping () -> Void) async throws -> SongMix {
        _ = try await openStereoInput(song: true, interrupt: interrupt)
        try Task.checkCancellation()
        guard phoneRouteValid else { throw SketchError.interrupted }
        let engine = try makeVoices()
        voices = engine
        let mix = try store.start(song: song, rate: Int(session.sampleRate))
        do { try engine.recordSong(mix) }
        catch { _ = try? mix.finish(); throw error }
        return mix
    }

    func endSong() {
        guard recordingSong else { return }
        recordingSong = false
        voices?.removeSongTaps()
        if voices?.hasHits != true { releaseEngine() }
        endReference()
    }

    private func openStereoInput(song: Bool, interrupt: @escaping () -> Void) async throws -> [AVAudioSessionChannelDescription] {
        cancelCalibration()
        guard usb, !receivingPhone, capture == nil, !sampler.capturing, pendingRecord == nil,
              !song || (voices?.hasHits != true && interruptReference == nil) else {
            throw SketchError.interrupted
        }
        stopAudition(); stopVoices(); beforeAudio()
        receivingPhone = true
        recordingSong = song
        interruptReference = interrupt
        try session.setCategory(.playAndRecord, mode: .default, options: song ? [] : [.mixWithOthers])
        try session.setPrefersInterruptionOnRouteDisconnect(true)
        try session.setActive(true)
        sessionActive = true
        let inputs = (session.availableInputs ?? []).filter { loomPort($0) != nil }
        guard inputs.count == 1 else { throw SketchError.interrupted }
        let input = inputs[0]
        try session.setPreferredInput(input)
        for _ in 0..<40 {
            try Task.checkCancellation()
            if let pair = currentPhoneRoute, pair.inputID == input.uid,
               let channels = session.currentRoute.inputs.first?.channels, channels.count >= 2 {
                phoneRoute = pair
                return Array(channels.prefix(2)) // FM-1 channels 3–10 are individual tracks.
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw SketchError.interrupted
    }

    func beginReference(requireUSB: Bool, interrupt: @escaping () -> Void) throws {
        cancelCalibration()
        guard !receivingPhone, capture == nil, !sampler.capturing else { throw SketchError.interrupted }
        stopAudition()
        do { try activate(sample: !requireUSB) }
        catch { deactivateIfIdle(); throw error }
        interruptReference = interrupt
        referenceUSB = requireUSB
    }

    func endReference() {
        if receivingPhone {
            receivingPhone = false; phoneRoute = nil
            try? session.setPreferredInput(nil)
        }
        interruptReference = nil
        referenceUSB = false
        deactivateIfIdle()
    }

    private func activate(mic: ClipMicUse? = nil, sample: Bool = false) throws {
        let recording = mic != nil
        if receivingPhone {
            // During a song only CLIPS playback may share the active session.
            guard recordingSong, !sample, !recording, phoneRouteValid, voices != nil else { throw SketchError.interrupted }
            return
        }
        if sample || recording { interruptReference?() }
        let needsUSB = !sample || voices != nil
        guard !needsUSB || loomOutput else { throw SketchError.interrupted }
        beforeAudio()
        if !sessionActive || (recording && session.category != .playAndRecord) {
            try session.setCategory(recording ? .playAndRecord : .playback, mode: .default)
            try session.setPrefersInterruptionOnRouteDisconnect(true)
            if let mic {
                shortBufferRequested = mic.requestBuffer(audible: usb && loomOutput && monitor.vocalMonitorGain != nil,
                                                         sampleRate: session.sampleRate) {
                    try session.setPreferredIOBufferDuration($0)
                }
            } else if usb {
                try? session.setPreferredIOBufferDuration(ClipMicUse.normalBuffer)
            }
            do { try session.setActive(true) }
            catch {
                guard shortBufferRequested else { throw error }
                restoreBuffer()
                try session.setActive(true)
            }
            sessionActive = true
        }
        if recording {
            guard let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else {
                throw SketchError.interrupted
            }
            if !builtInMic { try session.setPreferredInput(mic) }
        }
        guard !needsUSB || loomOutput else { throw SketchError.interrupted }
    }

    private func restoreBuffer() {
        guard shortBufferRequested else { return }
        try? session.setPreferredIOBufferDuration(ClipMicUse.normalBuffer)
        shortBufferRequested = false
    }

    private func deactivateIfIdle() {
        guard sessionActive, soundCheck == nil, interruptReference == nil, monitorTask == nil,
              voices == nil, capture == nil, !sampler.capturing, player == nil else { return }
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        sessionActive = false
        restoreBuffer()
        refreshCalibration()
    }

    private func stopVoices() {
        monitorTask?.cancel()
        monitorTask = nil
        monitor.resetVocalMonitor()
        releaseEngine(force: true)
    }

    private func makeVoices() throws -> ClipPlayback {
        try playback.enable(correction: refreshCalibration())
        monitor.playbackPosition = { [weak playback, weak monitor] index in
            guard let sound = monitor?.lanes[index].sound else { return nil }
            return playback?.position(index, showing: sound)
        }
        return playback
    }

    private func playbackEvent(_ event: ClipPlayback.Event) {
        guard !observers.isEmpty else { return }
        switch event {
        case let .meters(frame): send(frame)
        case .activate:
            guard playback.consumeActivation() else { return }
            cancelCalibration()
            do {
                try activate()
                voices = try makeVoices()
            } catch { playbackEvent(.failed) }
        case .idle:
            if !recordingSong, voices?.hasVocalMonitor != true { releaseEngine() }
        case .failed:
            monitor.message = "Playback failed. Check LOOM USB audio and press SEL to try again."
            if !loomOutput { interrupt() }
            else {
                if recordingSong { interruptReference?() }
                stopVoices()
            }
        case let .playing(lane, number):
            if voices != nil { monitor.showPlayingTake(number, in: lane) }
        case let .timing(lane, limited): monitor.reportTiming(lane: lane, limited: limited)
        case let .missing(id): monitor.describe(id: id, preview: nil)
        case let .loaded(id, group):
            if let group { monitor.groups[id] = group }
            guard previews[id] == nil, previewing.insert(id).inserted else { return }
            waveformQueue.async { [weak self, store] in
                let preview = store.file(id).flatMap { try? ClipPCM.preview($0) }
                DispatchQueue.main.async { [weak self] in
                    self?.previewing.remove(id)
                    if let preview { self?.cache(preview, id: id) }
                }
            }
        }
    }

    private var canMonitorMic: Bool {
        usb && sessionActive && !sampler.capturing && loomOutput && builtInMic && monitor.vocalMonitorGain != nil
    }

    // Use one permission/route transition at a time. If REC arrives during a
    // sound check it takes over startup, not the other way around.
    func updateVocalMonitor(retrying: Bool = false) {
        cancelCalibration()
        monitor.vocalMonitorError = nil
        guard monitor.vocalMonitorEnabled, monitor.vocalMonitorLevel > 0 else {
            stopVocalMonitor(muted: monitor.vocalMonitorEnabled)
            return
        }
        monitor.usbOutput = usb && loomOutput
        guard monitor.usbOutput else {
            stopVocalMonitor(error: "Select the FM-1 as the iPhone audio output, then try again.")
            return
        }
        guard !sampler.capturing else {
            stopVocalMonitor(error: "Finish recording the sample first.")
            return
        }
        if capture != nil && recorder == nil { return }
        if voices?.hasVocalMonitor == true || recorder != nil {
            connectMonitor()
            return
        }
        guard monitorTask == nil else { return }
        monitorTask = Task { [weak self] in
            let allowed = await AVAudioApplication.requestRecordPermission()
            guard !Task.isCancelled, let self else { return }
            guard allowed else {
                self.stopVocalMonitor(error: "Allow Microphone in iPhone Settings → Apps → LOOM Sketchbook.")
                return
            }
            do {
                try await self.prepareMic(retrying ? .monitorRetry : .monitor)
                try Task.checkCancellation()
                self.monitorTask = nil
                self.connectMonitor(retrying: retrying)
            } catch {
                if !Task.isCancelled { self.monitorFailed() }
            }
        }
    }

    private func checkMicMute() -> Bool {
        guard AVAudioApplication.shared.isInputMuted else { return false }
        stopVocalMonitor(error: "iOS has muted the microphone. Unmute it, then turn Vocal monitor on again.")
        return true
    }

    private func connectMonitor(retrying: Bool = false) {
        guard !checkMicMute() else { return }
        guard canMonitorMic, let gain = monitor.vocalMonitorGain else { monitorFailed(); return }
        let engine: ClipPlayback
        do {
            engine = try voices ?? makeVoices()
            voices = engine
            guard canMonitorMic else { throw SketchError.interrupted }
            try engine.monitorMic(level: gain) { [weak self] peak in
                guard let self, self.voices?.hasVocalMonitor == true else { return }
                self.monitor.monitorPeak(peak)
            }
        } catch { monitorFailed(); return }
        guard monitorTask == nil else { return }
        let rate = session.sampleRate
        let frames = session.ioBufferDuration * rate
        Logger(subsystem: "com.quartzsoftware.loomsketchbook", category: "VocalMonitor")
            .info("Active I/O buffer: \(frames, privacy: .public) frames at \(rate, privacy: .public) Hz")
        refreshCalibration()
        monitorTask = Task { [weak self, weak engine] in
            let started = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, let engine, self.voices === engine, !self.checkMicMute() else { return }
                guard self.canMonitorMic else { self.monitorFailed(); return }
                // A new USB route can deliver callbacks containing only zeros.
                // Reopen once on a silent start, never over a take or backing.
                if !retrying, !self.monitor.receivedMicSignal, started.duration(to: .now) >= .seconds(2),
                   self.capture == nil, self.recorder == nil, self.player == nil, !engine.hasHits {
                    self.stopVocalMonitor(muted: true)
                    self.updateVocalMonitor(retrying: true)
                    return
                }
                guard engine.micFlowing else { self.monitorFailed(); return }
            }
        }
    }

    private func monitorFailed() {
        stopVocalMonitor(error: recorder?.isRecording == true ?
            "Monitor stopped. Your take is still recording. Check USB audio and turn the monitor on again." :
            "Can’t monitor the iPhone mic. Check the FM-1 USB output and try again.")
    }

    private func stopVocalMonitor(muted: Bool = false, error: String? = nil) {
        monitorTask?.cancel()
        monitorTask = nil
        monitor.resetVocalMonitor(muted: muted, error: error)
        if let voices {
            voices.removeMic()
            if !voices.hasHits && !recordingSong { releaseEngine() }
            else if loomOutput { try? voices.resume() }
        }
        deactivateIfIdle()
    }

    private func releaseEngine(force: Bool = false) {
        guard playback.stop(ifIdle: !force) else { return }
        monitor.playbackPosition = nil
        monitor.clearPlayingTakes()
        voices = nil
        deactivateIfIdle()
    }

    private func interrupt() {
        cancelCalibration()
        interruptReference?()
        stopAudition()
        stopSample(interrupted: true)
        stopVoices()
        // Keep a usable partial take after an unplug; only explicit CANCEL throws a capture away.
        if let capture {
            finish(capture, interrupted: true)
            monitor.message = "Recording interrupted. Check the mic and USB cable, then press REC again."
        }
    }

    func receive(_ bytes: [UInt8], received: TimeInterval) {
        guard usb else { return }
        for frame in framer.receive(bytes) {
            if let command = ReferenceRemote(frame) { referenceRemote(command); continue }
            if ClipRows.matches(frame) { clipRows.receive(frame).forEach(send); continue }
            guard let command = ClipCommand(frame) else { continue }
            if command.interruptsCalibration { cancelCalibration() }
            if command.op != .record && !command.op.isArmed { monitor.receive(command, cached: previews[command.takeID]) }
            switch command.op {
            case .groups:
                supportsGroups = true
                if let ack = command.helloAcknowledgement { clipRows.reset(); send(ack) }
            case .info, .previous, .next, .pick: browse(command)
            case .removeTake: removeTake(command)
            case .record, .armLoop, .armPunch: requestRecording(command)
            case .mark:
                guard let capture, command.matchesCapture(capture), capture.op.isArmed, let recorder else { continue }
                let cursor = recorder.currentTime
                let now = AVAudioTime.seconds(forHostTime: mach_absolute_time())
                let frame = ClipTiming.markFrame(cursor: cursor, age: now - received,
                                                 inputLatency: session.inputLatency, ioBuffer: session.ioBufferDuration)
                guard passes.mark(command, capture: capture, frame: frame) else {
                    // Retain the raw recording, not a bad split across a missed edge.
                    finish(capture, interrupted: true)
                    monitor.message = "Missed a take boundary. Check Recordings for the continuous audio."
                    continue
                }
                if command.argument > takeCapacity {
                    finish(capture) // The extra boundary closes the final available take.
                    continue
                }
                monitor.pass = command.argument
                if command.argument == 1 { playback.mark(command) }
            case .finish:
                // The recorder's own 60s stop may already be writing the
                // group. Don't race its success with a duplicate FINISH error.
                guard let capture, command.matchesCapture(capture) else { continue }
                finish(command)
            case .cancel:
                guard let capture, command.matchesCapture(capture) else { continue }
                stopVocalMonitor()
                discard()
            case .trigger, .switchTake, .takeStart, .prepare, .seek, .preview, .takeLock,
                 .effect, .mix, .pause, .resume, .stop, .laneStop, .transport, .tempo:
                break // Already submitted directly by the wired CoreMIDI endpoint.
            }
        }
    }

    private func reply(_ command: ClipCommand, _ status: ClipCommand.Status, id: Int = 0, preview: ClipPreview? = nil) {
        let group = status == .ready && id > 0 ? store.group(for: id) : nil
        if let group { for member in group.ids { monitor.groups[member] = group } }
        // Don't send extended replies to Build 13 and earlier.
        if let bytes = command.reply(status, id: id, preview: preview, group: supportsGroups ? group : nil) { send(bytes) }
    }

    private func browse(_ command: ClipCommand) {
        monitor.usbOutput = loomOutput
        guard loomOutput else { reply(command, .error); return }
        if command.op == .pick {
            guard let id = store.group(for: command.takeID)?.take(command.argument) else {
                reply(command, .missing); return
            }
            describe(command, id: id)
            return
        }
        if command.op == .info {
            if command.takeID == 0 { reply(command, .ready) }
            else { describe(command, id: command.takeID) }
            return
        }
        do {
            guard let id = try store.step(from: command.takeID, previous: command.op == .previous) else {
                monitor.message = "No saved takes yet. Press REC on LOOM to make one."
                reply(command, .missing); return
            }
            describe(command, id: id)
        } catch { reply(command, .error) }
    }

    private func removeTake(_ command: ClipCommand) {
        guard usb, capture == nil, let count = command.removalCount else { reply(command, .error); return }
        let store = self.store
        recordingQueue.async { [weak self] in
            let edited = try? store.forkRemoving(command.argument, from: command.takeID, expectedCount: count)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard let edited, let id = edited.take(min(command.argument, edited.ids.count)) else {
                    self.reply(command, .error)
                    return
                }
                self.describe(command, id: id)
            }
        }
    }

    private func cache(_ preview: ClipPreview, id: Int) {
        previews[id] = preview
        monitor.describe(id: id, preview: preview)
    }

    private func describe(_ command: ClipCommand, id: Int) {
        guard let file = store.file(id) else {
            monitor.describe(id: id, preview: nil)
            reply(command, .missing)
            return
        }
        if let cached = previews[id] { reply(command, .ready, id: id, preview: cached); return }
        // Scanning up to a minute of audio must not block incoming hits or the USB transfer pump.
        waveformQueue.async { [weak self] in
            let preview = try? ClipPCM.preview(file)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard let preview else { self.reply(command, .error); return }
                self.cache(preview, id: id)
                self.reply(command, .ready, id: id, preview: preview)
            }
        }
    }

    func recordSample() {
        guard !receivingPhone else { sampler.message = "Finish USB recording first."; return }
        cancelCalibration()
        guard sampler.phase == .idle else { return }
        guard capture == nil else { sampler.message = "Finish recording the clip on LOOM first."; return }
        stopAudition()
        stopVocalMonitor()
        sampler.arm()
        requestMic(nil)
    }

    func stopSample(interrupted: Bool = false) {
        guard sampler.capturing else { return }
        if let file = stopCapture() {
            sampler.finish(file, interrupted: interrupted)
        } else {
            sampler.reset(interrupted ? "Recording interrupted. Tap Record Sample to try again." : nil)
        }
        deactivateIfIdle()
    }

    private func clearPlayer() {
        player?.delegate = nil
        player?.stop()
        player = nil
        sampler.previewing = false
        listening.position = nil
    }

    func stopAudition() {
        listening.stop()
        clearPlayer()
        deactivateIfIdle()
    }

    func listen(note: Int, sampleID: UUID?, holdID: UUID? = nil, loop: Bool, moving: Bool, render: @escaping @Sendable () throws -> Data) {
        cancelCalibration()
        guard capture == nil, !sampler.capturing else {
            listening.message = "Finish recording before listening."
            return
        }
        listening.request(note: note, sampleID: sampleID, holdID: holdID, moving: moving, render: render) { [weak self] result in
            guard let self else { return }
            do {
                let preview = try AVAudioPlayer(data: result.get())
                preview.numberOfLoops = loop ? -1 : 0
                try self.activate(sample: true)
                self.clearPlayer()
                self.player = preview
                preview.delegate = self
                guard preview.play() else { throw SketchError.interrupted }
                self.listening.position = { [weak preview] in
                    guard let preview, preview.duration > 0 else { return nil }
                    return min(1, max(0, preview.currentTime / preview.duration))
                }
            } catch {
                self.clearPlayer()
                self.deactivateIfIdle()
                let message: String
                if sampleID != nil {
                    message = (error as? SketchError) == .invalid ? "This sample’s audio is damaged." :
                        "Couldn’t play this sample. Check your audio output."
                } else {
                    message = (error as? LocalizedError)?.errorDescription ??
                        "Couldn’t play this preview. Try another note or check your audio output."
                }
                self.listening.fail(message)
            }
        }
    }

    func playRecording(_ url: URL) throws -> AVAudioPlayer {
        guard !receivingPhone, capture == nil, !sampler.capturing else { throw SketchError.interrupted }
        stopAudition()
        let preview = try AVAudioPlayer(contentsOf: url)
        do {
            try activate(sample: true)
            player = preview
            preview.delegate = self
            guard preview.play() else { throw SketchError.interrupted }
            return preview
        } catch { stopAudition(); throw error }
    }

    func audition() {
        cancelCalibration()
        if listening.note != nil { stopAudition() }
        if player != nil { stopAudition(); return }
        guard capture == nil, sampler.phase == .review, let take = sampler.draft else { return }
        do {
            try activate(sample: true)
            let preview = try AVAudioPlayer(data: take.audition(trim: sampler.trim))
            player = preview
            preview.delegate = self
            guard preview.play() else { throw SketchError.interrupted }
            sampler.previewing = true
        } catch {
            stopAudition()
            deactivateIfIdle()
            sampler.message = "Can’t play the preview. Check your audio output."
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.player === player else { return }
            if self.listening.rendering { self.clearPlayer() }
            else { self.stopAudition() }
        }
    }

    private var appendTakeID: Int?
    private var takeCapacity = ClipPasses.limit

    private func requestRecording(_ command: ClipCommand) {
        monitor.usbOutput = loomOutput
        guard !receivingPhone, capture == nil, !sampler.capturing, loomOutput else { reply(command, .error); return }
        let base = command.appendsTakes && store.file(command.takeID) != nil ? command.takeID : nil
        if command.alignedAuto && base == nil {
            monitor.message = "The original clip is missing on this iPhone. Choose another clip."
            reply(command, .missing)
            return
        }
        let capacity = ClipPasses.limit - (base.map { store.group(for: $0)?.ids.count ?? 1 } ?? 0)
        guard capacity > 0 else {
            monitor.message = "This clip already has 16 takes. Choose another clip to record more."
            reply(command, .error)
            return
        }
        stopAudition()
        monitor.receive(command, cached: previews[command.takeID])
        appendTakeID = base
        takeCapacity = capacity
        capture = command
        if voices?.hasVocalMonitor != true {
            monitorTask?.cancel()
            monitorTask = nil
        }
        passes = ClipPasses()
        if command.op.isArmed { supportsGroups = true }
        requestMic(command)
    }

    // The phone Sample button and panel REC share one permission request,
    // recorder and input check. Only a panel recording gets a SysEx reply.
    private func requestMic(_ command: ClipCommand?) {
        pendingRecord = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let allowed = await AVAudioApplication.requestRecordPermission()
            guard !Task.isCancelled, let self else { return }
            if allowed { await self.begin(command) }
            else {
                self.failedToStart(command, message: "Allow Microphone in iPhone Settings → Apps → LOOM Sketchbook.")
            }
            if !Task.isCancelled { self.pendingRecord = nil }
        }
    }

    private func failedToStart(_ command: ClipCommand?, message: String) {
        stopVocalMonitor()
        discard()
        if let command {
            monitor.message = message
            reply(command, .error)
            report(message)
        } else {
            sampler.reset(message)
            deactivateIfIdle()
        }
    }

    private func prepareMic(_ use: ClipMicUse) async throws {
        let sample = use == .sample
        // Never feed the USB return back into itself while iOS switches inputs.
        if session.category != .playAndRecord || !builtInMic { voices?.pause() }
        try activate(mic: use, sample: sample)
        for _ in 0..<20 {
            if builtInMic { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try Task.checkCancellation()
        guard (sample && voices == nil) || loomOutput, builtInMic else { throw SketchError.interrupted }
    }

    private func begin(_ command: ClipCommand?) async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).caf")
        do {
            try await prepareMic(command == nil ? .sample : .take)
            try Task.checkCancellation()
            try voices?.resume()
            let recorder = try AVAudioRecorder(url: url, settings: ClipPCM.recordingSettings)
            self.recorder = recorder
            recorder.delegate = self
            recorder.isMeteringEnabled = true
            let duration = command == nil ? MicSample.seconds : ClipPCM.seconds
            guard builtInMic, command == nil || loomOutput, recorder.record(forDuration: Double(duration)) else {
                throw SketchError.interrupted
            }
            if let command {
                if monitor.vocalMonitorEnabled { updateVocalMonitor() }
                reply(command, .recording)
                monitor.meter = ClipMonitor.Meter()
            } else { sampler.started() }
            meterTask = Task { [weak self, weak recorder, weak monitor, weak sampler] in
                var sendIn = 0
                while !Task.isCancelled, let recorder {
                    recorder.updateMeters()
                    let t = recorder.currentTime, db = Double(recorder.peakPower(forChannel: 0))
                    if let command {
                        monitor?.meter?.sample(seconds: t, decibels: db)
                        if sendIn == 0 {
                            if recorder.isRecording, let meter = monitor?.meter, let frame = command.livePeaks(meter) {
                                self?.send(frame)
                            }
                            sendIn = 3
                        }
                        sendIn -= 1
                    } else { sampler?.meter?.sample(seconds: t, decibels: db) }
                    do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            if recorder == nil { try? FileManager.default.removeItem(at: url) }
            failedToStart(command, message: command == nil ? "Couldn’t start. Check the iPhone microphone and try again." :
                "Couldn’t start. Check microphone access and the LOOM USB audio output.")
        }
    }

    private func stopCapture() -> URL? {
        // Finishing a take closes the file, not an explicitly enabled sound check.
        // A finish before permission was granted must not open the mic later.
        if recorder == nil && voices?.hasVocalMonitor != true { stopVocalMonitor() }
        meterTask?.cancel()
        meterTask = nil
        monitor.endCapture()
        pendingRecord?.cancel()
        pendingRecord = nil
        capture = nil
        let current = recorder
        recorder = nil
        current?.delegate = nil
        current?.stop()
        if voices != nil {
            if !loomOutput { stopVoices() }
            else if current == nil { try? voices?.resume() }
        }
        deactivateIfIdle()
        return current?.url
    }

    private func discard() {
        if let url = stopCapture() { try? FileManager.default.removeItem(at: url) }
    }

    private func finish(_ command: ClipCommand, interrupted: Bool = false) {
        let armed = capture?.op.isArmed == true
        guard let url = stopCapture() else { reply(command, .error); return }
        if armed && passes.starts.isEmpty {
            try? FileManager.default.removeItem(at: url)
            monitor.message = "No take started. Press PLAY while armed."
            reply(command, .error)
            return
        }
        if armed && !interrupted {
            let store = self.store, passes = self.passes, base = appendTakeID, capacity = takeCapacity
            recordingQueue.async { [weak self] in
                do {
                    let id = try ClipPCM.split(url, passes: passes, store: store, appendingTo: base, capacity: capacity)
                    try? FileManager.default.removeItem(at: url)
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        if base != nil, let group = store.group(for: id) {
                            self.playback.appended(group)
                        }
                        self.describe(command, id: id)
                    }
                } catch {
                    let recovered = (try? store.save(url)) != nil
                    DispatchQueue.main.async { [weak self] in
                        self?.reply(command, .error)
                        self?.monitor.message = recovered ? "Couldn’t split the takes. The full recording is in Recordings." : "Couldn’t save the takes. Check iPhone storage."
                    }
                }
            }
            return
        }
        do {
            guard try AVAudioFile(forReading: url).length > 0 else { throw SketchError.invalid }
            let id = try store.save(url)
            if interrupted { reply(command, .error) }
            else { describe(command, id: id) }
        } catch {
            try? FileManager.default.removeItem(at: url)
            reply(command, .error)
            report("Couldn’t save the clip. Check iPhone storage.")
        }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, recorder === self.recorder else { return }
            if let capture = self.capture { self.finish(capture, interrupted: !flag) }
            else { self.stopSample(interrupted: !flag) }
        }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, recorder === self.recorder else { return }
            self.interrupt()
        }
    }
}
#endif
