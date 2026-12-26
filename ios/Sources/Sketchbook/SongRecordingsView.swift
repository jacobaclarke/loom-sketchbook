#if os(iOS)
import AVFAudio
import SwiftUI
import SketchCore

@MainActor private final class SongTransport: ObservableObject {
    @Published var message: String?
    @Published var meter: SongMix.Meter?
    @Published var playing: URL?
    @Published var position = 0.0
    private var player: AVAudioPlayer?
    private var task: Task<Void, Never>?
    private var session: USBClips?
    private var mix: SongMix?

    func record(_ song: Int, book: Book) {
        guard !book.recordingSong, book.loadedSong == song, !book.bluetooth else { return }
        stopPlayback()
        message = nil
        book.recordingSong = true
        task = Task {
            let allowed = await AVAudioApplication.requestRecordPermission()
            guard !Task.isCancelled else { return }
            guard allowed else {
                finish(book, reason: "Allow Microphone in Settings → Apps → LOOM Sketchbook. iOS also requires it for USB input.")
                return
            }
            guard let audio = book.recordingAudio, book.loadedSong == song, !book.bluetooth,
                  !book.reference.capturing, !book.sampler.capturing, book.clipMonitor.capturing == nil else {
                finish(book, reason: "Check the USB connection and finish any other recording first.")
                return
            }
            book.reference.stop()
            session = audio
            do {
                let writer = try await audio.beginSong(song, store: book.songStore) { [weak self = self] in
                    self?.finish(book, reason: "USB recording interrupted.")
                }
                mix = writer
                var stalled = 0
                while !Task.isCancelled {
                    let reading = writer.meter()
                    guard audio.phoneRouteValid, book.connected, !book.bluetooth, !reading.failed else {
                        finish(book, reason: "Recording stopped. Check USB audio and available storage.")
                        return
                    }
                    if reading.seconds > (meter?.seconds ?? 0) { stalled = 0; meter = reading }
                    else { stalled += 1 }
                    guard stalled < 25 else { finish(book, reason: "No audio stream from LOOM. Check USB Audio."); return }
                    try await Task.sleep(for: .milliseconds(100))
                }
            } catch {
                if !Task.isCancelled { finish(book, reason: "Can’t start recording. Stop playback, check USB Audio and try again.") }
            }
        }
    }

    func finish(_ book: Book, reason: String? = nil) {
        guard book.recordingSong else { return }
        task?.cancel(); task = nil
        session?.endSong(); session = nil
        book.recordingSong = false
        meter = nil
        defer { mix = nil }
        message = reason
        guard let mix else { return }
        do {
            let failed = mix.meter().failed
            if try mix.finish() {
                book.readRecordings()
                message = (reason ?? (failed ? "Recording interrupted." : nil)).map { $0 + " Saved the audio so far." }
            } else if reason == nil { message = "No audio recorded." }
        } catch { message = "Couldn’t save the recording. Check iPhone storage." }
    }

    func play(_ take: SongRecording, book: Book) {
        let wasPlaying = playing == take.id
        stopPlayback()
        guard !wasPlaying, !book.recordingSong, let audio = book.recordingAudio else { return }
        do {
            let preview = try audio.playRecording(take.id)
            session = audio; player = preview; playing = take.id; message = nil
            task = Task {
                while !Task.isCancelled && preview.isPlaying {
                    position = preview.currentTime
                    try? await Task.sleep(for: .milliseconds(150))
                }
                if !Task.isCancelled { stopPlayback() }
            }
        } catch { message = "Couldn’t play this recording. Check your audio output." }
    }

    func seek(_ seconds: Double) { player?.currentTime = seconds; position = seconds }

    func stopPlayback() {
        guard playing != nil else { return }
        task?.cancel(); task = nil
        if player?.isPlaying == true { session?.stopAudition() }
        session = nil; player = nil; playing = nil; position = 0
    }
}

struct SongRecordingsView: View {
    @ObservedObject var book: Book
    let song: Int
    @StateObject private var transport = SongTransport()
    @State private var deleting: SongRecording?
    @Environment(\.scenePhase) private var phase

    private var ready: Bool {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--show-recordings") { return true }
        #endif
        return book.loadedSong == song && !book.bluetooth
    }
    private func clock(_ seconds: Double) -> String {
        String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }

    var body: some View {
        let takes = book.recordings.filter { $0.song == song }
        List {
            Section {
                if book.recordingSong {
                    if let meter = transport.meter {
                        HStack {
                            Label("Recording", systemImage: "record.circle.fill").foregroundStyle(.red)
                            Spacer()
                            Text(clock(meter.seconds)).font(.title2.monospacedDigit())
                        }
                        ProgressView(value: min(1, meter.peak)).tint(meter.peak >= 1 ? .red : Kind.project.ink)
                            .accessibilityLabel("Peak level")
                    } else { ProgressView("Opening USB audio…") }
                    Button(transport.meter == nil ? "Cancel" : "Stop & Save", systemImage: "stop.fill") {
                        transport.finish(book)
                    }.frame(minHeight: 44)
                } else {
                    Button { transport.record(song, book: book) } label: {
                        Label("Record Song", systemImage: "record.circle").font(.headline).frame(minHeight: 44)
                    }.tint(.red).disabled(!ready)
                }
                if let message = transport.message { Text(message).font(.callout) }
            } header: {
                Text(book.songTitle(song)).textCase(nil).font(.headline).foregroundStyle(.primary)
            } footer: {
                if book.recordingSong { Text("Play on LOOM. Keep Sketchbook open until you stop and save.") }
                else if ready { Text("Set USB Audio to Stereo, then tap Record Song before pressing PLAY on LOOM. Includes the FM-1 mix and Clips.") }
                else { Text("Connect LOOM by USB and open this project to record. You can listen to saved recordings offline.") }
            }
            Section("On this iPhone") {
                if takes.isEmpty { Text("No recordings yet").foregroundStyle(.secondary) }
                ForEach(takes) { take in
                    takeRow(take).disabled(book.recordingSong)
                }
            }
        }
        .navigationTitle("Recordings")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(book.recordingSong)
        .scrollContentBackground(.hidden).background(Color.black)
        .onChange(of: book.followStatus) { _, status in
            // A missed MIDI poll isn't a project switch; keep recording USB audio.
            if case .following(let context) = status, context.projectSlots?.loadedSong != song {
                transport.finish(book, reason: "Project changed.")
            }
        }
        .onChange(of: phase) { _, phase in
            if phase == .background { close() }
        }
        .onDisappear { close() }
        .alert("Delete recording?", isPresented: presented($deleting), presenting: deleting) { take in
            Button("Delete", role: .destructive) {
                if transport.playing == take.id { transport.stopPlayback() }
                do { try FileManager.default.removeItem(at: take.id); book.readRecordings() }
                catch { transport.message = "Couldn’t delete this recording." }
            }
            Button("Cancel", role: .cancel) {}
        } message: { take in
            Text("Remove the \(clock(take.seconds)) recording from \(take.date.formatted())? This can’t be undone.")
        }
    }

    private func close() {
        transport.finish(book, reason: "Recording interrupted.")
        transport.stopPlayback()
    }

    private func takeRow(_ take: SongRecording) -> some View {
        let playing = transport.playing == take.id
        return VStack {
            HStack {
                Button { transport.play(take, book: book) } label: {
                    Image(systemName: playing ? "stop.fill" : "play.fill").frame(width: 44, height: 44)
                }.accessibilityLabel(playing ? "Stop" : "Play")
                VStack(alignment: .leading, spacing: 4) {
                    Text(take.date.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                    Text((playing ? clock(transport.position) + " / " : "") + clock(take.seconds) + " · Stereo WAV")
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    ShareLink(item: take.id) { Label("Share WAV", systemImage: "square.and.arrow.up") }
                    Button("Delete", systemImage: "trash", role: .destructive) { deleting = take }
                } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
                .accessibilityLabel("Recording actions")
            }.buttonStyle(.borderless)
            if playing {
                Slider(value: Binding(get: { transport.position }, set: transport.seek), in: 0...take.seconds)
                    .accessibilityLabel("Playback position")
            }
        }
    }
}
#endif
