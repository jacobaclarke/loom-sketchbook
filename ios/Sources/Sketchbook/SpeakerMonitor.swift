#if os(iOS)
import AVFAudio
import SwiftUI

/// Monitor the FM-1's input-only stereo USB profile, never the phone microphone.
@MainActor final class SpeakerMonitor: ObservableObject {
    @Published private(set) var starting = false
    @Published private(set) var playing = false
    @Published private(set) var message: String?
    private var request: Task<Void, Never>?
    private var engine: AVAudioEngine?
    private var ownsSession = false
    private var observers: [NSObjectProtocol] = []
    private var inputID: String?
    private var session: AVAudioSession { .sharedInstance() }

    func start() {
        guard !starting, !playing else { return }
        message = nil
        starting = true
        request = Task { [weak self] in await self?.begin() }
    }

    private func begin() async {
        guard await AVAudioApplication.requestRecordPermission() else {
            if !Task.isCancelled { stop("Allow microphone access in iPhone Settings to receive USB audio. The iPhone mic isn’t used.") }
            return
        }
        guard !Task.isCancelled else { return }
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            ownsSession = true
            try session.setPrefersInterruptionOnRouteDisconnect(true)
            try session.setPreferredIOBufferDuration(0.006)
            try session.setActive(true)
            guard let input = session.availableInputs?.first(where: { port in
                port.portType == .usbAudio && port.portName.range(of: #"\bloom\b"#, options: [.regularExpression, .caseInsensitive]) != nil
            }) else {
                stop("Connect LOOM by USB and select iPhone speaker on the FM-1.")
                return
            }
            inputID = input.uid
            try session.setPreferredInput(input)
            for _ in 0..<12 {
                if validRoute { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled else { return }
            guard validRoute else {
                stop("On FM-1, set Setup → USB Audio to iPhone speaker. Disconnect other iPhone audio outputs and try again.")
                return
            }
            let engine = AVAudioEngine()
            let node = engine.inputNode
            let format = node.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount == 2 else {
                stop("The FM-1 must be in iPhone speaker mode to send its stereo mix.")
                return
            }
            observe(engine)
            self.engine = engine
            engine.connect(node, to: engine.mainMixerNode, format: format)
            try engine.start()
            guard validRoute else { stop("Audio route changed. Tap Start Listening to reconnect."); return }
            starting = false
            playing = true
        } catch is CancellationError {
            // stop() already released this session.
        } catch {
            stop("Couldn’t start USB audio. \(error.localizedDescription)")
        }
    }

    private var validRoute: Bool {
        let route = session.currentRoute
        guard let inputID, route.inputs.count == 1, route.outputs.count == 1 else { return false }
        return route.inputs[0].portType == .usbAudio && route.inputs[0].uid == inputID &&
            route.outputs[0].portType == .builtInSpeaker
    }

    private func observe(_ engine: AVAudioEngine) {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.engine != nil, !self.validRoute else { return }
                self.stop("Audio route changed. Tap Start Listening to reconnect.")
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
            MainActor.assumeIsolated { self?.stop("Listening was interrupted.") }
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop("Audio configuration changed. Tap Start Listening to reconnect.") }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop("Audio restarted. Tap Start Listening to reconnect.") }
        })
    }

    func stop(_ reason: String? = nil) {
        request?.cancel()
        request = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        engine?.stop()
        engine = nil
        inputID = nil
        if ownsSession {
            try? session.setPreferredInput(nil)
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            ownsSession = false
        }
        starting = false
        playing = false
        if let reason { message = reason }
    }
}

struct SpeakerSection: View {
    @ObservedObject var monitor: SpeakerMonitor
    let available: Bool
    let start: () -> Void

    var body: some View {
        Section {
            if monitor.playing || monitor.starting {
                Button("Stop Listening", systemImage: "stop.circle") { monitor.stop() }
                if monitor.starting { ProgressView("Connecting to FM-1 audio…") }
            } else {
                Button("Start Listening", systemImage: "speaker.wave.2", action: start)
                    .disabled(!available)
            }
            if let message = monitor.message { Text(message).foregroundStyle(.secondary) }
        } header: {
            Text("iPhone Speaker")
        } footer: {
            Text("Connect by USB and select iPhone speaker in FM-1 Setup → USB Audio. Keep Sketchbook open. Switch back to your usual USB Audio setting to play CLIPS through the FM-1.")
        }
    }
}
#endif
