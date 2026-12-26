#if os(iOS)
import AVFAudio
import AudioToolbox
import SwiftUI
import SketchCore

/// One foreground reference, independent of the song slots and clip lanes.
@MainActor final class ReferenceDeck: ObservableObject {
    @Published private(set) var song: ReferenceFile?
    @Published private(set) var grid: ReferenceGrid?
    @Published private(set) var region = ReferenceRegion(total: 1)
    @Published private(set) var playing = false
    @Published private(set) var previewing = false
    @Published private(set) var wired = false
    @Published private(set) var ready = false
    @Published private(set) var loading = false
    @Published private(set) var recording: ReferenceMeter?
    @Published private(set) var openingInput = false
    var capturing: Bool { openingInput || recording != nil }
    @Published var offerManualCapture = false
    private var lease: PhoneCaptureLease?
    private var captureTask: Task<Void, Never>?
    private var recorder: AVAudioRecorder?
    @Published private(set) var sixteenth = 0
    @Published private(set) var cursor = 0.0
    @Published var message: String?
    var audio: () -> USBClips? = { nil }
    var clock: () -> ReferenceClock? = { nil }
    var send: ([UInt8]) -> Void = { _ in }
    private weak var session: USBClips?
    private var playback: ReferencePlayback?
    private var heartbeat: Task<Void, Never>?
    private var analysis: Task<ReferenceFile, Error>?
    private var foreground = false
    private var advertised = false

    func setWired(_ value: Bool) {
        guard wired != value else { return }
        offerManualCapture = false
        if capturing { finishRecording(error: Self.checkCable) }
        suspendLink()
        wired = value
        updateLink()
    }

    func active(_ value: Bool) {
        foreground = value
        if !value && capturing { finishRecording(useTake: true) }
        if value { updateLink() } else { suspendLink() }
    }

    private static let checkCable = "Connect the FM-1 by USB and use it for iPhone audio output."
    private static let lostCapture = "The FM-1 stopped confirming Phone capture. Check USB and try again."
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func renewCapture() {
        if let request = lease?.request(at: now) { send(request) }
    }

    func recordPhone(manual: Bool = false) {
        guard foreground, !loading, !capturing else { return }
        guard wired else { message = Self.checkCable; return }
        suspendLink()
        offerManualCapture = false
        message = nil; openingInput = true
        let interrupted: () -> Void = { [weak self] in
            self?.finishRecording(error: "USB recording interrupted. Check the cable and try again.")
        }
        captureTask = Task {
            guard !Task.isCancelled else { return }
            let allowed = await AVAudioApplication.requestRecordPermission()
            guard !Task.isCancelled else { return }
            guard allowed else {
                finishRecording(error: "Allow Microphone in Settings → Apps → LOOM Sketchbook. iOS requires it for USB audio input too.")
                return
            }
            guard let audio = audio(), wired, foreground else { finishRecording(error: Self.checkCable); return }
            session = audio
            do {
                let channels = try await audio.beginPhoneReturn(interrupt: interrupted)
                try Task.checkCancellation()
                if !manual {
                    lease = PhoneCaptureLease(now: now, token: .random(in: 1...127))
                    while lease?.ready(at: now) != true {
                        guard audio.phoneRouteValid else { throw SketchError.interrupted }
                        if lease?.expired(at: now) != false {
                            finishRecording()
                            offerManualCapture = true
                            return
                        }
                        renewCapture()
                        try await Task.sleep(for: .milliseconds(25))
                    }
                }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("Reference-\(UUID().uuidString).wav")
                let take = try AVAudioRecorder(url: url, settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100,
                    AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16
                ])
                recorder = take
                take.channelAssignments = channels
                take.isMeteringEnabled = true
                guard manual || lease?.ready(at: now) == true, audio.phoneRouteValid,
                      take.record(forDuration: ReferenceMeter.limit), audio.phoneRouteValid else {
                    throw SketchError.interrupted
                }
                var meter = ReferenceMeter()
                recording = meter; openingInput = false
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(80))
                    guard audio.phoneRouteValid else { throw SketchError.interrupted }
                    if lease?.expired(at: now) == true {
                        finishRecording(error: Self.lostCapture)
                        return
                    }
                    renewCapture()
                    guard take.isRecording else {
                        if meter.seconds >= ReferenceMeter.limit - 1 { finishRecording(useTake: true) }
                        else { finishRecording(error: "Recording stopped unexpectedly. Check available storage and the FM-1 connection.") }
                        return
                    }
                    take.updateMeters()
                    meter.update(seconds: take.currentTime, leftDB: take.peakPower(forChannel: 0), rightDB: take.peakPower(forChannel: 1))
                    recording = meter
                }
            } catch {
                if !Task.isCancelled { finishRecording(error: "Stop any other recording. \(Self.checkCable)") }
            }
        }
    }

    func finishRecording(useTake: Bool = false, error: String? = nil) {
        guard capturing else { return }
        captureTask?.cancel(); captureTask = nil
        let url = recorder?.url
        let valid = session?.phoneRouteValid == true
        let meter = recording
        recorder?.stop(); recorder = nil
        let expired = lease?.expired(at: now) == true
        if lease != nil { lease = nil; send(PhoneCaptureLease.release) }
        session?.endReference(); session = nil
        recording = nil; openingInput = false
        if useTake, let url, valid, !expired, let meter, meter.seconds >= 1, meter.heardAudio {
            load(url, recording: true)
            return
        }
        if let url { try? FileManager.default.removeItem(at: url) }
        message = error
        if useTake, let meter {
            if !valid { message = Self.checkCable }
            else if expired { message = Self.lostCapture }
            else if !meter.heardAudio { message = "No audio received. Resume the song in Control Center. Some apps pause during recording." }
            else { message = "Record at least one second of audio." }
        }
        updateLink()
    }

    func load(_ url: URL, recording: Bool = false) {
        guard !loading, !capturing else { return }
        stop()
        loading = true; message = nil
        withdraw()
        let task = Task.detached(priority: .userInitiated) { try ReferenceFile.load(url, recording: recording) }
        analysis = task
        Task {
            do {
                let new = try await task.value
                if task.isCancelled {
                    try? FileManager.default.removeItem(at: new.url)
                    return
                }
                removeFile()
                song = new; grid = new.grid
                region = ReferenceRegion(total: new.grid.bars)
                cue()
            } catch {
                guard !task.isCancelled else { return }
                message = recording ? "Couldn’t read the recording. Try recording a shorter passage." : "Choose a readable mono or stereo audio file from Files (1 second to 20 minutes)."
            }
            loading = false; analysis = nil
            updateLink()
        }
    }

    private func removeFile() {
        if let song { try? FileManager.default.removeItem(at: song.url) }
        song = nil; grid = nil
    }

    func cancelAnalysis() {
        analysis?.cancel(); analysis = nil; loading = false
        updateLink()
    }

    func unload() {
        finishRecording()
        analysis?.cancel(); analysis = nil; loading = false
        suspendLink(); removeFile(); message = nil
    }

    private func suspendLink() {
        stop(); withdraw()
        heartbeat?.cancel(); heartbeat = nil
    }

    private func withdraw() {
        if advertised { send(ReferenceRemote.unload) }
        advertised = false; ready = false
    }

    private func updateLink() {
        guard foreground, song != nil, !loading, !capturing else { return }
        publish()
        guard heartbeat == nil else { return }
        heartbeat = Task { [weak self] in
            var phase = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                self?.refresh()
                phase = (phase + 1) % 5
                if phase == 0 { self?.publish() }
            }
        }
    }

    private func publish() {
        guard foreground, wired, song != nil, !loading, !capturing else { return }
        advertised = true
        send(ReferenceRemote.status(region, playing: playing, sixteenth: playing ? sixteenth : 0))
    }

    private func refresh() {
        guard let playback, let grid else { return }
        guard let frame = playback.position else {
            stop(); cue(); publish()
            return
        }
        cursor = Double(frame) / grid.rate
        if playing {
            let position = grid.position(frame: frame)
            if region.bar != position.bar { region.seek(position.bar) }
            if sixteenth != position.sixteenth { sixteenth = position.sixteenth; publish() }
        }
    }

    private func cue() {
        cursor = grid?.seconds(bar: region.bar) ?? 0
        sixteenth = 0
    }

    func stop() {
        playback?.stop(); playback = nil
        session?.endReference(); session = nil
        playing = false; previewing = false
        sixteenth = 0
        publish()
    }

    private func start(preview: Bool = false) {
        guard foreground, !loading, !capturing, let song, let grid else { return }
        stop()
        let output = preview || !wired ? nil : clock()
        guard preview || !wired || output != nil else {
            message = "Wait for the FM-1 USB connection to finish opening."
            return
        }
        do {
            guard let audio = audio() else { throw SketchError.interrupted }
            try audio.beginReference(requireUSB: output != nil) { [weak self] in self?.stop() }
            session = audio
            let run = preview ? nil : ReferenceRun(grid: grid, region: region)
            if let range = run?.repeated, Double(range.count) < 0.15 * grid.rate {
                stop()
                message = "The last bar is too short to loop by itself. Move Start back one bar."
                return
            }
            let next = try ReferencePlayback(song: song, run: run, preview: cursor, clock: output)
            playback = next
            try next.start { [weak self, weak next] in
                Task { @MainActor in
                    guard let self, let next, self.playback === next else { return }
                    self.stop(); self.message = "MIDI clock interrupted. Check USB and retry."
                }
            }
            message = nil
            playing = !preview; previewing = preview
            publish()
        } catch {
            stop()
            message = wired ? "Stop recording and select FM-1 as the USB audio output, then retry." : "Couldn’t start audio. Stop recording and try again."
        }
    }

    func remote(_ command: ReferenceRemote) {
        if case .captureAck(let token) = command {
            lease?.acknowledge(token, at: now)
            return
        }
        guard advertised else { return }
        if command == .ready { ready = true; return }
        control(command)
    }

    func control(_ command: ReferenceRemote) {
        guard song != nil, !loading, !capturing else { return }
        let wasPlaying = playing
        let previous = region
        switch command {
        case .ready, .captureAck: return
        case .play:
            if playing { stop() } else { cue(); start() }
            return
        case .retry: region.seek(region.first)
        case .seek(let n): region.seek(region.bar + n)
        case .start(let n): region.start(region.first + n)
        case .end(let n): region.end(region.last + n)
        case .toggle: region.setLoop(!region.looping)
        case .loop(let on): region.setLoop(on)
        }
        let retry = command == .retry
        guard retry || region != previous else { return }
        if retry || region.bar != previous.bar || region.looping || previous.looping {
            cue()
            if retry || wasPlaying { start() } else if previewing { stop() }
        }
        publish()
    }

    func scrub(_ seconds: Double) {
        if playback != nil { stop() }
        cursor = min(max(0, (grid?.duration ?? 0) - 0.001), max(0, seconds))
    }

    func preview() {
        if previewing { stop() } else { start(preview: true) }
    }

    func pin(reset: Bool = false) {
        guard var adjusted = grid else { return }
        stop()
        if reset { adjusted.reset() }
        else if !adjusted.mark(bar: region.bar, seconds: cursor) {
            message = "Keep bar starts in order. Reset the grid to remove earlier marks."
            return
        }
        message = nil; grid = adjusted
        region = region.resized(adjusted.bars)
        cue(); publish()
    }
}
#endif
