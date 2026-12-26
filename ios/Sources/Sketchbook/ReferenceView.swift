#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers
import SketchCore

struct ReferenceView: View {
    @ObservedObject var deck: ReferenceDeck
    @State private var importing = false
    @State private var showGrid = false
    private let accent = LoomInk.lanes[1]

    var body: some View {
        List {
            if let meter = deck.recording {
                capture(meter)
            } else if deck.openingInput {
                Section {
                    ProgressView("Opening FM-1 USB audio…")
                    Button("Cancel", role: .cancel) { deck.finishRecording() }
                }
            } else if deck.loading {
                Section {
                    ProgressView("Finding the beat…")
                    Button("Cancel", role: .cancel) { deck.cancelAnalysis() }
                }
            } else if let song = deck.song, let grid = deck.grid {
                transport(song, grid)
                Section {
                    Toggle("Loop bars \(deck.region.first)–\(deck.region.last)", isOn: Binding(
                        get: { deck.region.looping }, set: { deck.control(.loop($0)) }))
                    barControl("Start", bar: deck.region.first, change: ReferenceRemote.start)
                    barControl("End", bar: deck.region.last, change: ReferenceRemote.end)
                } footer: {
                    Text("Retry plays from Start. Seeking outside the loop turns it off.")
                }
                corrections(grid)
                link
                Section {
                    if song.recorded {
                        ShareLink(item: song.url) { Label("Save or share recording…", systemImage: "square.and.arrow.up") }
                    }
                    recordButton
                    Button("Replace song…", systemImage: "folder") { importing = true }
                    Button("Unload reference", role: .destructive) { deck.unload() }
                } footer: {
                    Text(song.recorded ? "Save to Files before replacing or unloading this temporary recording." : "Unloading removes the working copy and marks, not the original file.")
                }
            } else {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Practice a passage").font(.title2.bold())
                        Text("Record a song through the FM-1 or open a file. Sketchbook finds the beat so you can loop by bar.")
                            .foregroundStyle(.secondary)
                        recordButton.buttonStyle(.borderedProminent).foregroundStyle(.black).controlSize(.large)
                    }.padding(.vertical, 8)
                    Button("Choose audio…", systemImage: "folder") { importing = true }
                } footer: {
                    Text("4/4 · Up to 20 minutes · Mono or stereo")
                }
                Section("Record through USB") {
                    Label(deck.wired ? "FM-1 connected" : "Connect the FM-1 by USB", systemImage: "cable.connector")
                    Text("Sketchbook switches the FM-1 to Phone capture while you record, then restores your USB audio setting.")
                    Text("Queue a song, tap Record iPhone audio, then press Play in Control Center. Keep Reference open.")
                }.font(.callout)
            }
        }
        .navigationTitle("Reference").navigationBarTitleDisplayMode(.inline)
        .onDisappear { deck.finishRecording(useTake: true) }
        #if targetEnvironment(simulator)
        // Simulator smoke test: exercise the real decoder and detector on a local fixture.
        .task {
            let fixture = URL.documentsDirectory.appendingPathComponent("Tempo Study.wav")
            guard ProcessInfo.processInfo.arguments.contains("--show-reference"), deck.song == nil,
                  FileManager.default.fileExists(atPath: fixture.path) else { return }
            if ProcessInfo.processInfo.arguments.contains("--check-return-file") {
                let copy = FileManager.default.temporaryDirectory.appendingPathComponent("USB Test.wav")
                try? FileManager.default.removeItem(at: copy)
                do { try FileManager.default.copyItem(at: fixture, to: copy) } catch { return }
                deck.load(copy, recording: true)
            } else {
                deck.load(fixture)
            }
            while deck.loading {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            deck.control(.start(16)); deck.control(.end(3)); deck.control(.loop(true))
        }
        #endif
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
            do { deck.load(try result.get()); showGrid = false }
            catch { deck.message = error.localizedDescription }
        }
        .alert("FM-1 didn’t confirm Phone capture", isPresented: $deck.offerManualCapture) {
            Button("I’ve selected Phone capture") { deck.recordPhone(manual: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Update the FM-1 for automatic switching. Or select GLO → SEL → USB AUDIO → Phone capture on the FM-1 and switch it back yourself after recording.")
        }
        .alert("Reference", isPresented: Binding(get: { deck.message != nil }, set: { if !$0 { deck.message = nil } })) {
            Button("OK") { deck.message = nil }
        } message: { Text(deck.message ?? "") }
    }

    private var recordButton: some View {
        Button("Record iPhone audio", systemImage: "record.circle") {
            showGrid = false
            deck.recordPhone()
        }
    }

    private func capture(_ meter: ReferenceMeter) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 14) {
                Label("FM-1 USB · Stereo", systemImage: "record.circle.fill").foregroundStyle(.red)
                Text(time(meter.seconds)).font(.largeTitle.bold().monospacedDigit())
                ProgressView(value: meter.level).tint(accent).accessibilityLabel("USB input level")
                Text(meter.heardAudio ? "Keep Reference open. Pause the song in Control Center when you’re done." : "Waiting for audio. Press Play in Control Center.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Stop and analyze", systemImage: "stop.fill") { deck.finishRecording(useTake: true) }
                    .buttonStyle(.borderedProminent).foregroundStyle(.black).controlSize(.large)
                    .disabled(meter.seconds < 1)
            }.padding(.vertical, 8)
            Button("Discard recording", role: .destructive) { deck.finishRecording() }
        } footer: {
            Text("Only the FM-1 USB input is recorded. Some apps pause or mute playback during recording. Recording stops after 20 minutes or when you leave Reference.")
        }
    }

    private var link: some View {
        Section {
            Label(deck.ready ? "FM-1 panel connected" : deck.wired ? "FM-1 USB" : "Local playback",
                  systemImage: deck.wired ? "cable.connector" : "iphone")
            Text("Use USB audio and MIDI. Set FM-1 SETUP → CLOCK to receive and use 4/4. Press HOME through Arrange and Song to Reference. Turn ALGO to seek and press SEL to retry.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func barControl(_ label: String, bar: Int, change: @escaping (Int) -> ReferenceRemote) -> some View {
        Stepper(value: Binding(get: { bar }, set: { deck.control(change($0 - bar)) }), in: 1...deck.region.total) {
            HStack { Text(label); Spacer(); Text("\(bar)").monospacedDigit().bold() }
        }
    }

    private func transport(_ song: ReferenceFile, _ grid: ReferenceGrid) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Text(song.title).font(.headline).lineLimit(2)
                HStack(alignment: .firstTextBaseline) {
                    Text("Bar \(deck.region.bar)").font(.title.bold())
                    Text("/ \(grid.bars)").foregroundStyle(.secondary)
                    Spacer()
                    Text("\(grid.bpm(bar: deck.region.bar), specifier: "%.1f") BPM").foregroundStyle(accent)
                }.monospacedDigit()
                ReferenceLane(peaks: song.peaks, grid: grid, region: deck.region, seconds: deck.cursor)
                Slider(value: Binding(get: { Double(deck.region.bar) }, set: { deck.control(.seek(Int($0) - deck.region.bar)) }),
                       in: 1...Double(max(2, grid.bars)), step: 1).disabled(grid.bars == 1)
                    .accessibilityLabel("Seek by bar")
                HStack {
                    Button(deck.playing ? "Stop" : "Play", systemImage: deck.playing ? "stop.fill" : "play.fill") { deck.control(.play) }
                        .buttonStyle(.borderedProminent).foregroundStyle(.black)
                    Button("Retry", systemImage: "backward.end.fill") { deck.control(.retry) }.buttonStyle(.bordered)
                    Spacer()
                    Text(time(deck.cursor)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
            }.padding(.vertical, 6)
        }
    }

    private func time(_ t: Double) -> String { String(format: "%d:%05.2f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60)) }

    private func corrections(_ grid: ReferenceGrid) -> some View {
        Section {
            DisclosureGroup(isExpanded: $showGrid) {
                barControl("Target bar", bar: deck.region.bar, change: ReferenceRemote.seek)
                Slider(value: Binding(get: { deck.cursor }, set: deck.scrub), in: 0...grid.duration)
                    .accessibilityLabel("Listen from time")
                HStack {
                    Button("−10 ms") { deck.scrub(deck.cursor - 0.01) }
                    Spacer(); Text(time(deck.cursor)).monospacedDigit(); Spacer()
                    Button("+10 ms") { deck.scrub(deck.cursor + 0.01) }
                }.buttonStyle(.borderless)
                Button(deck.previewing ? "Pause preview" : "Preview from here", systemImage: "headphones") { deck.preview() }
                Button("Mark bar \(deck.region.bar) here", systemImage: "flag.fill") { deck.pin() }
                if !grid.marks.isEmpty { Button("Reset beat grid", role: .destructive) { deck.pin(reset: true) } }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Correct downbeats")
                    Text(grid.marks.isEmpty ? (grid.automatic ? "Automatic · 4/4" : "No clear beat · 120 BPM starting grid") : "\(grid.marks.count) marked bar starts")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } footer: {
            if showGrid { Text("Choose a bar, scrub to its first beat and mark it. Preview is audio only. Mark another bar to fit the beats between them.") }
        }
    }
}

private struct ReferenceLane: View {
    let peaks: [Float]
    let grid: ReferenceGrid
    let region: ReferenceRegion
    let seconds: Double
    var body: some View {
        Canvas { context, size in
            let scale = size.width / grid.duration
            let height = size.height
            let a = grid.seconds(bar: region.first) * scale
            let b = region.last == grid.bars ? size.width : grid.seconds(bar: region.last + 1) * scale
            let accent = LoomInk.lanes[1]
            let rect = CGRect(x: a, y: 0, width: b - a, height: height)
            context.fill(Path(rect), with: .color(accent.opacity(region.looping ? 0.22 : 0.06)))
            let maxPeak = max(0.001, Double(peaks.max() ?? 0))
            var signal = Path()
            for (i, peak) in peaks.enumerated() {
                let x = size.width * CGFloat(i) / CGFloat(peaks.count)
                let h = max(1, height * 0.45 * sqrt(Double(peak) / maxPeak))
                signal.move(to: CGPoint(x: x, y: height / 2 - h))
                signal.addLine(to: CGPoint(x: x, y: height / 2 + h))
            }
            context.stroke(signal, with: .color(.secondary), lineWidth: 1)
            context.stroke(Path(rect), with: .color(accent), lineWidth: 1)
            context.fill(Path(CGRect(x: seconds * scale, y: 0, width: 2, height: height)), with: .color(.white))
        }.frame(height: 56).accessibilityHidden(true)
    }
}
#endif
