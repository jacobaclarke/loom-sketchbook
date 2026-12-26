#if os(iOS)
import AVFAudio
import SwiftUI
import SketchCore

enum ListenSource {
    case take(URL, ClipCommand?)
    case preset(Sketch)
    #if targetEnvironment(simulator)
    case fixture
    #endif

    var preset: Sketch? {
        if case let .preset(item) = self { return item }
        return nil
    }

    var reason: String? { preset.flatMap(PresetAudition.unavailableReason) }

    func readClip() throws -> ListeningClip {
        switch self {
        case let .take(url, sound):
            let buffer = try ClipPCM.read(url)
            guard let data = buffer.floatChannelData?[0] else { throw SketchError.invalid }
            return try withExtendedLifetime(buffer) {
                try ListeningClip(mono: UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)), sound: sound)
            }
        case .preset: throw SketchError.invalid
        #if targetEnvironment(simulator)
        case .fixture:
            let samples: [Float] = (0..<(ListeningPCM.rate * 4)).map { frame in
                let t = Double(frame) / Double(ListeningPCM.rate)
                let beat = Int(t * 4)
                return Float(0.24 * sin(2 * .pi * t * (beat.isMultiple(of: 3) ? 330 : 220)) * exp(-Double(beat % 5 + 1) * (t * 4 - Double(beat))))
            }
            // Exercise the real CAF reader, outside the user's recording library.
            let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
            defer { try? FileManager.default.removeItem(at: file) }
            do {
                let out = try AVAudioFile(forWriting: file, settings: ClipPCM.recordingSettings)
                defer { out.close() } // Finalize the CAF header before the reader opens it.
                guard let pcm = AVAudioPCMBuffer(pcmFormat: out.processingFormat, frameCapacity: AVAudioFrameCount(samples.count)),
                      let channel = pcm.floatChannelData?[0] else { throw SketchError.invalid }
                pcm.frameLength = pcm.frameCapacity
                samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: $0.count) }
                try out.write(from: pcm)
            }
            var take = try ListenSource.take(file, nil).readClip()
            guard take.frames == samples.count, take.preview.peaks.contains(where: { $0 > 0 }) else {
                throw SketchError.invalid
            }
            NSLog("SketchbookListen decoded 16-bit CAF frames=%d", take.frames)
            take.move(start: true, to: ListeningPCM.rate / 2)
            take.move(start: false, to: ListeningPCM.rate * 7 / 2)
            return take
        #endif
        }
    }
}

struct ListenButton: View {
    let book: Book
    let source: ListenSource
    let title: String
    var fullLabel = false
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            let symbol = source.reason == nil ? "play.circle.fill" : "speaker.slash.circle"
            if fullLabel {
                Label("Play trimmed clip", systemImage: symbol).frame(minHeight: 44)
            } else {
                Image(systemName: symbol).font(.title2).frame(width: 44, height: 44)
            }
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(source.reason == nil ? "Play \(title)" : "Why can’t I preview \(title)?")
        .disabled(book.firmware.busy || book.sampler.capturing || book.clipMonitor.capturing != nil)
        .sheet(isPresented: $showing) { ListenPanel(book: book, source: source, title: title) }
    }
}

struct ListenPanel: View {
    let book: Book
    let source: ListenSource
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var clip: ListeningClip?
    @State private var failure: String?
    @State private var loop = false
    @State private var phrase: PresetPhrase?
    @State private var note = 60
    @State private var base = 60
    private var audio: Listening { book.listening }
    private var ink: Color { LoomInk.lanes[source.preset == nil ? 2 : 1] }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(source.preset?.presetEngine ?? (clip?.reversed == true ? "Reverse clip" : "Recording"))
                            .font(.subheadline.bold()).foregroundStyle(ink)
                        Text(title).font(.title.bold()).fontWidth(.condensed)
                    }
                    if let reason = source.reason ?? failure {
                        Label(reason, systemImage: "speaker.slash")
                    } else if clip != nil || source.preset != nil {
                        if let clip { trimEditor(clip) }
                        if source.preset != nil { phraseButtons }
                        TimelineView(.animation(minimumInterval: 1 / 20, paused: phrase == nil || audio.position == nil)) { _ in
                            let keys = soundingKeys
                            VStack(spacing: 12) {
                                transport(keys)
                                keyboard(keys)
                            }
                        }
                        if let message = audio.message {
                            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(LoomInk.record)
                        }
                        Text(clip == nil ? "Preview only. This won’t send the sound to LOOM." :
                            "Drag Start to hear the cut. C4 plays at the recorded speed. This preview won’t change the recording or the kit.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else { ProgressView("Opening recording…") }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
            }
            .navigationTitle("Listen").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.large]).tint(ink)
        .task {
            guard source.reason == nil else { return }
            if source.preset == nil {
                do {
                    let input = source
                    let decoded = try await Task.detached(priority: .userInitiated) { try input.readClip() }.value
                    guard !Task.isCancelled else { return }
                    clip = decoded
                    #if targetEnvironment(simulator)
                    if case .fixture = source { loop = true }
                    #endif
                } catch {
                    #if targetEnvironment(simulator)
                    if case .fixture = source { NSLog("SketchbookListen fixture failed: %@", String(describing: error)) }
                    #endif
                    failure = "Couldn’t read the original audio on this iPhone."
                    return
                }
            }
            play(60)
            #if targetEnvironment(simulator)
            if source.preset != nil, ProcessInfo.processInfo.arguments.contains("--demo-phrases") {
                loop = true
                play(.chords)
            }
            if ProcessInfo.processInfo.arguments.contains("--check-listening") {
                await checkPlayback()
            }
            #endif
        }
        .onDisappear { book.stopListening() }
    }

    #if targetEnvironment(simulator)
    // The Simulator has no panel or microphone. Verify actual AVAudioPlayer
    // progress after each retrigger, not merely that a note was requested.
    private func checkPlayback() async {
        for pitch in [60, 67] {
            if pitch != 60 {
                if var cut = clip {
                    cut.move(start: true, to: ListeningPCM.rate)
                    clip = cut
                }
                play(pitch, moving: clip != nil)
            }
            var passed = false
            for _ in 0..<80 {
                do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
                if audio.note == pitch, !audio.rendering, let progress = audio.position?(), progress > 0.025 {
                    NSLog("SketchbookListen pitch=%d progress=%.4f", pitch, progress)
                    passed = true
                    break
                }
            }
            if !passed { NSLog("SketchbookListen failed at pitch=%d", pitch); return }
        }
    }
    #endif

    private func play(_ key: Int, moving: Bool = false) {
        phrase = nil
        note = key
        if let clip {
            book.listen(note: key, loop: loop, moving: moving) { try clip.audio(note: key) }
        } else if let preset = source.preset {
            book.listen(note: key) { try ListeningPCM.note(PresetAudition.render(preset, note: key)) }
        }
    }

    private func play(_ selection: PresetPhrase) {
        guard let preset = source.preset else { return }
        let octave = base
        phrase = selection
        book.listen(note: octave, loop: loop) {
            try ListeningPCM.note(selection.render(preset, base: octave))
        }
    }

    private var soundingKeys: [Int] {
        guard let pitch = audio.note else { return [] }
        guard let phrase else { return [pitch] }
        guard !audio.rendering, let progress = audio.position?() else { return [] }
        return phrase.notes(at: progress, base: pitch)
    }

    private var phraseButtons: some View {
        HStack(spacing: 12) {
            ForEach(PresetPhrase.allCases, id: \.self) { choice in
                let title = choice == .melody ? "Melody" : "Chords"
                let playing = phrase == choice && audio.note != nil
                Button {
                    if playing { book.stopListening() } else { play(choice) }
                } label: {
                    Label(title, systemImage: playing ? "stop.fill" : "play.fill")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .tint(playing ? ink : Color.secondary.opacity(0.18))
                .foregroundStyle(playing ? Color.black : Color.primary)
                .accessibilityLabel((playing ? "Stop " : "Play ") + title)
            }
        }
    }

    private func transport(_ keys: [Int]) -> some View {
        HStack(spacing: 16) {
            let active = audio.note != nil
            if clip != nil {
                Button {
                    if active { book.stopListening() } else { play(note) }
                } label: {
                    Label(active ? "Stop" : "Play", systemImage: active ? "stop.fill" : "play.fill")
                        .font(.headline).frame(minWidth: 86, minHeight: 30)
                }.buttonStyle(.borderedProminent).foregroundStyle(.black)
            }
            Toggle(clip == nil ? "Loop phrase" : "Loop", isOn: Binding(get: { loop }, set: {
                loop = $0
                if active, let phrase { play(phrase) }
                else if active, clip != nil { play(note) }
            })).toggleStyle(.button).frame(minHeight: 44)
            Spacer()
            if source.preset != nil && (phrase == nil || !active) {
                Button {
                    if active { book.stopListening() } else { play(note) }
                } label: {
                    Label(name(note), systemImage: active ? "stop.fill" : "play.fill")
                        .font(.headline.monospaced()).frame(minHeight: 44)
                }.accessibilityLabel((active ? "Stop " : "Play ") + name(note))
            } else {
                Text(phrase == nil ? name(note) : keys.map(name).joined(separator: " "))
                    .font(.title2.monospaced().bold()).foregroundStyle(ink).minimumScaleFactor(0.7)
            }
        }
    }

    private func trimEditor(_ take: ListeningClip) -> some View {
        VStack(spacing: 4) {
            TimelineView(.animation(minimumInterval: 1 / 24, paused: audio.position == nil)) { _ in
                let range = take.selection
                let cursor = audio.position?().map { fraction in
                    range.lowerBound + (take.reversed ? 1 - fraction : fraction) * (range.upperBound - range.lowerBound)
                }
                ClipWaveform(peaks: take.preview.peaks, ink: ink, cursor: cursor, selection: range)
            }.frame(height: 96).padding(.bottom, 6)
            trimControl(take, start: true)
            trimControl(take, start: false)
        }
    }

    private func trimControl(_ take: ListeningClip, start: Bool) -> some View {
        let label = start ? "Start" : "End"
        let frame = start ? take.trim.lowerBound : take.trim.upperBound
        let time = String(format: "%.3fs", Double(frame) / Double(ListeningPCM.rate))
        let value = Binding<Double>(get: { Double(frame) }, set: { next in
            guard var updated = clip else { return }
            let previous = updated.trim
            updated.move(start: start, to: Int(next.rounded()))
            guard previous != updated.trim else { return }
            clip = updated
            play(note, moving: true)
        })
        return HStack {
            Text(label).frame(minWidth: 40, alignment: .leading)
            Slider(value: value, in: 0...Double(take.frames)) { Text(label) }.accessibilityValue(time)
            Text(time).monospacedDigit().frame(minWidth: 70, alignment: .trailing)
        }.font(.subheadline).frame(minHeight: 44)
    }

    private func name(_ key: Int) -> String {
        ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"][key % 12] + String(key / 12 - 1)
    }

    private func keyboard(_ keys: [Int]) -> some View {
        VStack(spacing: 10) {
            Picker("Octave", selection: $base) {
                Text("C3 – C4").tag(48)
                Text("C4 – C5").tag(60)
            }.pickerStyle(.segmented)
                .onChange(of: base) { _, _ in
                    if let phrase, audio.note != nil { play(phrase) }
                }
            GeometryReader { geometry in
                let width = geometry.size.width / 8
                ZStack(alignment: .topLeading) {
                    let naturals = [0, 2, 4, 5, 7, 9, 11, 12]
                    ForEach(naturals.indices, id: \.self) { index in
                        key(base + naturals[index], keys: keys, dark: false, width: width - 2)
                            .offset(x: CGFloat(index) * width)
                    }
                    ForEach([1, 2, 4, 5, 6], id: \.self) { gap in
                        key(base + naturals[gap] - 1, keys: keys, dark: true, width: width * 0.74)
                            .offset(x: (CGFloat(gap) - 0.37) * width - 1)
                    }
                }
            }.frame(height: 138)
        }
    }

    private func key(_ key: Int, keys: [Int], dark: Bool, width: CGFloat) -> some View {
        Button { play(key) } label: {
            Text(dark ? "" : name(key)).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                .foregroundStyle(.black).padding(.bottom, 10)
                .frame(width: width, height: dark ? 82 : 138, alignment: .bottom)
                .background(keys.contains(key) ? ink : dark ? LoomInk.panel : Color(white: 0.95),
                            in: RoundedRectangle(cornerRadius: 5))
        }.buttonStyle(.plain).accessibilityLabel("Play \(name(key))")
    }
}
#endif
