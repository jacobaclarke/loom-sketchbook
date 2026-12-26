#if os(iOS)
import SwiftUI
import SketchCore

/// Same inline controls in the library and Live Follow. Neither opening the
/// section nor choosing another track requests permission or starts the mic.
struct SampleRecorder: View {
    @ObservedObject var book: Book
    @ObservedObject var firmware: FirmwareUpdates
    var track: Int?
    @State private var discard = false

    static let anchor = "sample-recorder"
    private var sampler: LiveSampler { book.sampler }
    private var saved: Sketch? {
        guard let id = sampler.savedID else { return nil }
        return book.sketches.first { $0.id == id && $0.kind == .sample }
    }
    private var clipBusy: Bool { book.clipMonitor.capturing != nil }
    private let ink = LoomInk.lanes[3]

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label(track.map { "Sample · T\($0)" } ?? "Sample", systemImage: "mic.fill")
                        .font(.headline)
                    Spacer()
                    if sampler.phase == .recording {
                        Label("Recording", systemImage: "record.circle.fill")
                            .font(.subheadline.bold()).foregroundStyle(LoomInk.record)
                    } else {
                        Text("iPhone mic").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                controls
                if let message = sampler.message {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 5)
            .listRowBackground(LoomInk.panel)
            .id(Self.anchor)
            if let saved {
                Label("Saved \(saved.title) · \(duration(saved.sampleDuration))", systemImage: "checkmark.circle")
                    .font(.subheadline.monospacedDigit())
                Button("Trim Again", systemImage: "scissors") { sampler.trimAgain() }
                if book.connected {
                    Button("Send to Active Track", systemImage: "arrow.up.circle") { book.recall(saved) }
                        .disabled(!book.canSendSound || clipBusy)
                }
            }
        } footer: {
            if saved != nil {
                if book.connected {
                    Text("Stop LOOM first. Send replaces the track’s sound temporarily. Press SAVE on LOOM to keep the project.")
                }
                Text("Trim Again makes another cut from the original until you record again or quit the app.")
            } else if sampler.phase == .idle {
                Text(clipBusy ? "Finish the CLIPS recording first." : "Record up to 8 seconds, then trim and save on this iPhone.")
            }
        }
        .confirmationDialog("Discard this recording?", isPresented: $discard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { book.stopSampleAudio(); sampler.reset() }
        }
    }

    @ViewBuilder private var controls: some View {
        switch sampler.phase {
        case .idle:
            action("Record Sample", icon: "record.circle", perform: book.recordSample)
                .disabled(clipBusy || firmware.busy)
        case .requesting:
            HStack {
                ProgressView("Checking microphone…")
                Spacer()
                Button(action: book.finishSample) { Text("Cancel").frame(minHeight: 44) }.buttonStyle(.borderless)
            }
        case .recording:
            if let meter = sampler.meter {
                HStack {
                    Text(String(format: "%.1f / %d s", meter.seconds, MicSample.seconds))
                    Spacer()
                    Text(String(format: "%.0f dBFS", meter.decibels))
                }.font(.subheadline.monospacedDigit())
                ClipWaveform(peaks: Array(meter.peaks.prefix(4 * MicSample.seconds)), ink: LoomInk.record,
                             cursor: min(1, meter.seconds / Double(MicSample.seconds))).frame(height: 88)
            }
            action("Stop Recording", icon: "stop.fill", perform: book.finishSample)
        case .preparing: ProgressView("Preparing preview…")
        case .saving: ProgressView("Saving sample…")
        case .review:
            if let take = sampler.draft { review(take) }
        }
    }

    private func action(_ title: String, icon: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label(title, systemImage: icon).font(.headline).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent).tint(LoomInk.record).foregroundStyle(.black)
    }

    @ViewBuilder private func review(_ take: MicSample) -> some View {
        let count = Double(take.frames.count)
        let lo = Double(sampler.trim.lowerBound) / count
        let hi = Double(sampler.trim.upperBound) / count
        ClipWaveform(peaks: take.preview.peaks, ink: ink, selection: lo..<hi).frame(height: 96)
        edge("Start", start: true, frames: take.frames.count)
        edge("End", start: false, frames: take.frames.count)
        HStack {
            Button(action: book.auditionSample) {
                Label(sampler.previewing ? "Stop" : "Listen", systemImage: sampler.previewing ? "stop.fill" : "play.fill")
                    .frame(minHeight: 44).contentShape(Rectangle())
            }.disabled(clipBusy || firmware.busy)
            Spacer()
            Text(duration(Double(sampler.trim.count) / Double(MicSample.rate)))
                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            Spacer()
            Button(role: .destructive) { discard = true } label: {
                Text("Discard").frame(minHeight: 44).contentShape(Rectangle())
            }
        }.buttonStyle(.borderless).frame(minHeight: 44)
        if sampler.trim.count > MicSample.rate * 4 {
            Text("LOOM needs free sample space. With the factory bank, aim for four seconds or less.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        Button(action: book.saveMicSample) {
            Label("Save Sample", systemImage: "square.and.arrow.down")
                .font(.headline).frame(maxWidth: .infinity, minHeight: 44)
        }.buttonStyle(.borderedProminent).tint(ink).foregroundStyle(.black)
    }

    private func duration(_ seconds: Double) -> String { String(format: "%.3f s", seconds) }

    private func edge(_ label: String, start: Bool, frames: Int) -> some View {
        let value = Binding<Double>(get: {
            Double(start ? sampler.trim.lowerBound : sampler.trim.upperBound)
        }, set: { newValue in
            guard sampler.phase == .review, !sampler.trim.isEmpty else { return }
            if sampler.previewing { book.stopSampleAudio() }
            let x = max(0, min(frames, Int(newValue.rounded())))
            let range = sampler.trim
            sampler.trim = start ? min(x, range.upperBound - 1)..<range.upperBound :
                                   range.lowerBound..<max(x, range.lowerBound + 1)
        })
        let time = duration(value.wrappedValue / Double(MicSample.rate))
        return HStack {
            Text(label).frame(minWidth: 38, alignment: .leading)
            Slider(value: value, in: 0...Double(frames)) { Text(label) }
                .accessibilityValue(time).tint(ink)
            Text(time).monospacedDigit()
        }.font(.subheadline)
    }
}
#endif
