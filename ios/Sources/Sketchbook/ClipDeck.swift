#if os(iOS)
import SwiftUI
import SketchCore

// Default LOOM b/w panel, track inks and auxiliary ink. Numbers and the
// filled badge identify the selected lane independently of colour.
enum LoomInk {
    static let panel = Color(white: 0.12)
    static let record = Color(red: 1, green: 0.37, blue: 0.32)
    static let lanes = [Color(red: 1, green: 0.36, blue: 0.67), Color(red: 0.16, green: 0.8, blue: 0.75),
                        Color(red: 0.96, green: 0.78, blue: 0.24), Color(red: 0.41, green: 0.60, blue: 1),
                        Color(red: 1, green: 0.53, blue: 0.25), Color(red: 0.43, green: 0.85, blue: 0.43),
                        Color(red: 0.70, green: 0.53, blue: 1), Color(red: 0.84, green: 0.69, blue: 0.53)]
    static func clip(_ index: Int) -> Color {
        lanes.indices.contains(index) ? lanes[index] : Color(white: 0.85)
    }
}

private func clock(_ seconds: Double) -> String {
    let ticks = Int(seconds * 10)
    return String(format: "%02d:%02d.%d", ticks / 600, ticks / 10 % 60, ticks % 10)
}

private extension ClipCommand.Mode {
    var name: String {
        switch self {
        case .once: "Once"
        case .loop: "Loop"
        case .reverse: "Reverse"
        case .verse: "Verse"
        }
    }
}

private extension ClipThrow {
    var name: String {
        switch self {
        case .off: ""
        case .mute: "Mute"
        case .stutter: "Stutter"
        case .echo: "Echo"
        case .pan: "Pan"
        case .chop: "Chop"
        }
    }
}

/// An always-visible receipt when REC is pressed while browsing the library.
struct CaptureStrip: View {
    let monitor: ClipMonitor
    let show: () -> Void

    var body: some View {
        if let lane = monitor.capturing {
            Button(action: show) {
                HStack {
                    let state = monitor.pass > 0 ? "Take \(monitor.pass)" : monitor.captureMode?.isArmed == true ? "Armed" : "REC"
                    Label("C\(lane + 1) · \(state)", systemImage: "record.circle.fill")
                    Spacer()
                    Text(monitor.meter.map { clock($0.seconds) } ?? "Check microphone")
                    Image(systemName: "chevron.right")
                }
                .font(.headline.monospacedDigit()).foregroundStyle(LoomInk.record)
                .padding(.horizontal, 20).frame(minHeight: 44).background(.bar)
            }
            .accessibilityHint("Show clip recording")
        }
    }
}

struct ClipDeck: View {
    static let followAnchor = "live-follow-clips"
    let book: Book
    var followArea: FollowContext.Area? = nil
    private var monitor: ClipMonitor { book.clipMonitor }
    private var index: Int { monitor.selected }
    private var lane: ClipMonitor.Slot { monitor.lanes[index] }
    private var ink: Color { LoomInk.clip(index) }
    private var recording: Bool { monitor.meter != nil }

    var body: some View {
        Section {
            if monitor.connected {
                TimelineView(.animation(minimumInterval: 1 / 15, paused: monitor.playbackPosition == nil)) { _ in
                    VStack(alignment: .leading, spacing: 12) {
                        header
                        if let number = monitor.playingTakes[index] {
                            Label("Now playing · Take \(number)", systemImage: "play.fill")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundStyle(ink)
                        }
                        if let meter = monitor.meter {
                            microphone(meter)
                        } else {
                            take
                        }
                        Text(hint).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 6)
                .listRowBackground(LoomInk.panel)
            } else {
                Label(followArea == nil ? "Record with LOOM over USB" : "Connect LOOM over USB for live clips",
                      systemImage: "cable.connector")
                    .font(.headline)
                Text(followArea == nil
                     ? "Open CLIPS on LOOM, choose a clip with black keys 1–\(ClipCommand.laneCount) and press REC. You can play saved recordings here without a cable."
                     : "Bluetooth follows the page. Use USB to see the active waveform and trim as you edit on LOOM. Saved recordings are still available below.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .id(Self.followAnchor)
        if monitor.connected {
            vocalMonitor
            if followArea == nil { timingCalibration }
            if let sound = lane.sound, let url = USBClips.recordings.file(sound.takeID) {
                Section {
                    ListenButton(book: book, source: .take(url, sound), title: "Clip \(index + 1)", fullLabel: true)
                }
            }
        }
        Section {
            NavigationLink { Recordings(book: book) } label: {
                Label("Recordings on this iPhone", systemImage: "waveform")
            }
        }
        if monitor.connected {
            Section {
                ForEach(monitor.lanes.indices, id: \.self) { number in
                    laneRow(number).listRowBackground(LoomInk.panel)
                }
            } header: {
                Text("Audio kit").font(.caption.bold()).tracking(1.4)
            } footer: {
                Text("Black keys 1–\(ClipCommand.laneCount) select clips. Hold REC and turn knob 4 for Auto, Loop, Punch or Replace. Turn PRESET to browse recordings.")
            }
        }
    }

    private var calibrationHint: String {
        if monitor.calibrating { return "Hold the earpiece still until the clicks stop." }
        if !monitor.usbOutput { return "Select the FM-1 as the iPhone audio output." }
        if monitor.vocalMonitorEnabled { return "Turn off Vocal monitor before calibrating." }
        if monitor.capturing != nil || monitor.transportRunning || monitor.playbackPosition != nil {
            return "Stop playback and recording before calibrating."
        }
        if book.speaker.playing || book.speaker.starting { return "Turn off iPhone speaker mode first." }
        return "Take off your headphones. Plug them into the FM-1 at low volume and hold one earpiece by the bottom iPhone mic. You’ll hear five pairs of clicks, sometimes twice. No take is saved."
    }

    private func calibrationFeedback(_ report: ClipCalibration.Report) -> String {
        switch report.outcome {
        case .silent: return "No mic signal. Uncover the bottom iPhone mic and retry. Check for mute before changing the volume."
        case .ambiguous:
            if report.observations.contains(where: { if case .paths = $0 { return true }; return false }) {
                return "Two times matched the clicks. Hold one wired earpiece near the mic and move the other away."
            }
            if report.observations.contains(where: { if case .disagreement = $0 { return true }; return false }) {
                return "The click pattern and volume peaks gave different times. Lower the FM-1 volume and hold still."
            }
            return "Extra bursts matched the click spacing. Pause other audio and keep one earpiece near the mic."
        case .unclear where report.observations.filter({ $0 == .single }).count >= 3:
            return "Only one click came through in most pairs. Check that you hear two clicks each time."
        case .unclear where report.peakDB >= -12:
            return "The mic signal is strong. Don’t turn it up. Pause other audio and keep the earpiece still."
        case .unclear: return "Too few clear pairs. Hold the earpiece near the bottom mic in a quiet spot."
        case .overloaded: return "Lower the FM-1 volume or move the earpiece away to avoid clipping."
        case .unstable: return "Hold the earpiece still and retry. Click timing varied."
        case .outsideRange: return "Connect wired headphones directly to the FM-1 and retry. Delay was outside the supported range."
        case .confirm: return "Checking the delay again."
        case .calibrated: return "Timing saved."
        }
    }

    private func pairResult(_ observation: ClipCalibration.Report.Observation) -> String {
        switch observation {
        case .delay(let ms): return "\(ms) ms"
        case .quiet: return "No burst"
        case .single: return "One click"
        case .gap: return "Wrong gap"
        case .echo: return "Extra pair"
        case .paths(let first, let second): return "\(first)/\(second) ms"
        case .disagreement(let tone, let burst): return "\(tone) vs \(burst) ms"
        case .shape: return "Distorted"
        case .edge: return "Cut off"
        case .clipped: return "Clipped"
        }
    }

    private func calibrationMeter(_ db: Double, report: ClipCalibration.Report?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent {
                Text(db <= ClipMonitor.micFloor ? "No signal" : "\(Int(db.rounded())) dBFS")
                    .monospacedDigit()
            } label: {
                Label(report == nil ? "iPhone mic" : "iPhone mic peak", systemImage: "mic")
            }
            levelMeter(db, floor: ClipMonitor.micFloor)
            if let report {
                LabeledContent("Pairs in range", value: "\(report.heard) of \(ClipCalibration.count)")
                    .monospacedDigit()
                Text(calibrationFeedback(report)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if report.reading == nil && !report.observations.isEmpty {
                    Text(report.observations.map(pairResult).joined(separator: " · "))
                        .font(.footnote.monospacedDigit()).fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Pair results: " + report.observations.map(pairResult).joined(separator: ", "))
                }
                if report.reading == nil && monitor.calibration != nil {
                    Text("Previous timing kept.").fontWeight(.medium)
                }
            }
        }
        .font(.subheadline)
        .padding(.vertical, 4)
    }

    private var timingCalibration: some View {
        Section {
            if let report = monitor.calibrationReport {
                calibrationMeter(report.peakDB, report: report)
            } else if let live = monitor.calibrationLiveDB {
                calibrationMeter(live, report: nil)
            }
            if monitor.calibrating {
                HStack {
                    ProgressView()
                    Text("Measuring delay…")
                    Spacer()
                    Button("Cancel") { book.cancelCalibration() }.buttonStyle(.borderless)
                }
            } else {
                if let reading = monitor.calibration {
                    let ms = 1000.0 / Double(ClipPCM.rate)
                    let delta = Double(reading.residual) * ms
                    LabeledContent("Saved round trip", value: String(format: "%.1f ms", Double(reading.measured) * ms))
                        .monospacedDigit()
                    if monitor.calibrationMismatch {
                        Text("Audio settings changed. Using estimated timing.").font(.subheadline)
                    } else {
                        LabeledContent("Extra correction", value: abs(delta) < 0.05 ? "None needed" :
                            String(format: delta > 0 ? "%.1f ms earlier" : "%.1f ms later", abs(delta)))
                            .monospacedDigit()
                    }
                }
                Button { book.calibrateClips() } label: {
                    Label(monitor.calibration == nil ? "Calibrate timing" : "Calibrate again", systemImage: "metronome")
                }
                .disabled(!monitor.usbOutput || monitor.vocalMonitorEnabled || monitor.transportRunning ||
                          monitor.capturing != nil || monitor.playbackPosition != nil || book.firmware.busy ||
                          book.speaker.playing || book.speaker.starting)
                if monitor.calibration != nil {
                    Button("Use estimated timing") { book.resetCalibration() }
                }
            }
        } header: {
            Text("Take timing")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if let note = monitor.calibrationNote { Text(note).foregroundStyle(LoomInk.lanes[2]) }
                if !monitor.limitedLanes.isEmpty {
                    let clips = monitor.limitedLanes.sorted().map { "C\($0 + 1)" }.joined(separator: ", ")
                    Text("Missed the scheduled start: \(clips). Playback may sound late.")
                        .foregroundStyle(LoomInk.lanes[2])
                }
                Text(calibrationHint)
            }
        }
    }

    private var vocalMonitor: some View {
        Section {
            Toggle(isOn: Binding(get: { monitor.vocalMonitorEnabled }, set: {
                monitor.vocalMonitorEnabled = $0
                book.updateVocalMonitor()
            })) {
                Label("Vocal monitor", systemImage: "headphones")
            }
            .disabled(monitor.calibrating)
            if monitor.vocalMonitorEnabled {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Monitor level")
                        Spacer()
                        Text(monitor.vocalMonitorLevel, format: .percent.precision(.fractionLength(0)))
                            .monospacedDigit().foregroundStyle(.secondary)
                    }.font(.subheadline)
                    Slider(value: Binding(get: { monitor.vocalMonitorLevel }, set: {
                        monitor.vocalMonitorLevel = $0
                        book.updateVocalMonitor()
                    }), in: 0...1, step: 0.05) {
                        Text("Monitor level")
                    }
                    .accessibilityValue("\(Int((monitor.vocalMonitorLevel * 100).rounded())) percent")
                    if let db = monitor.vocalMonitorDB {
                        HStack {
                            Label("iPhone mic", systemImage: "mic")
                            Spacer()
                            if db <= ClipMonitor.micFloor {
                                Text("No signal").foregroundStyle(LoomInk.lanes[2])
                            } else {
                                Text("\(Int(db.rounded())) dBFS").monospacedDigit()
                            }
                        }.font(.subheadline).accessibilityElement(children: .combine)
                        levelMeter(db, floor: ClipMonitor.micFloor)
                    }
                }
            }
        } footer: {
            Text(vocalMonitorHint)
        }
    }

    private var vocalMonitorHint: String {
        if let error = monitor.vocalMonitorError { return error }
        if !monitor.usbOutput { return "Select the FM-1 as the iPhone audio output to monitor." }
        if !monitor.vocalMonitorEnabled { return "Plug headphones into the FM-1 first. Turning this on opens the iPhone mic immediately." }
        if monitor.vocalMonitorLevel == 0 { return "Monitor muted. Raise the level to hear your voice." }
        if monitor.vocalMonitorDB == nil { return "Connecting the iPhone mic to the FM-1…" }
        if !monitor.receivedMicSignal { return "No input yet. Sing close to the iPhone mic. If the meter stays flat, reconnect USB and try again." }
        if monitor.capturing != nil { return "Monitor level changes what you hear, not the saved take." }
        return "Listen through the FM-1 headphones. Press REC on the FM-1 to start a take."
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack { title; Spacer(); route }
            VStack(alignment: .leading) { title; route }
        }
    }

    private var title: some View {
        Text("Clip \(index + 1)").font(.title2.bold()).fontWidth(.condensed).foregroundStyle(ink)
    }

    private var route: some View {
        Label(monitor.usbOutput ? "USB output" : "Check USB output", systemImage: monitor.usbOutput ? "cable.connector" : "exclamationmark.triangle")
            .font(.subheadline.weight(.medium)).foregroundStyle(monitor.usbOutput ? Color.secondary : LoomInk.lanes[2])
    }

    private var micLabel: String {
        guard monitor.captureMode?.isArmed == true else { return "Recording · iPhone mic" }
        return monitor.pass == 0 ? "Armed · iPhone mic" : "Recording · Take \(monitor.pass)"
    }

    @ViewBuilder private func microphone(_ meter: ClipMonitor.Meter) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(clock(meter.seconds)).font(.largeTitle.bold()).monospacedDigit()
            Text("/ 01:00").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
        }
        .lineLimit(1).minimumScaleFactor(0.65)
        ClipWaveform(peaks: meter.peaks, ink: ink, cursor: meter.seconds / 60).frame(height: 104)
        HStack {
            Label(micLabel, systemImage: "record.circle.fill").foregroundStyle(LoomInk.record)
            Spacer(minLength: 4)
            Text("\(Int(meter.decibels)) dBFS").monospacedDigit()
        }.font(.subheadline.bold())
        levelMeter(meter.decibels)
    }

    private func levelMeter(_ decibels: Double, floor: Double = -60) -> some View {
        Canvas { context, size in
            let width = size.width / 40
            for i in 0..<40 {
                let threshold = floor * Double(40 - i) / 40
                let color = threshold < -12 ? LoomInk.lanes[1] : threshold < -3 ? LoomInk.lanes[2] : LoomInk.record
                let lit = decibels > threshold
                context.fill(Path(CGRect(x: CGFloat(i) * width, y: 0, width: width - 2, height: size.height)),
                             with: .color(lit ? color : .white.opacity(0.15)))
            }
        }.frame(height: 10).accessibilityHidden(true)
    }

    @ViewBuilder private var take: some View {
        if let sound = lane.sound, let preview = lane.preview, let range = lane.range {
            ClipWaveform(peaks: preview.peaks, ink: ink, sound: sound, cursor: monitor.playbackPosition?(index))
                .frame(height: 120)
            HStack {
                Text(clock(Double(range.lowerBound) / 100))
                Spacer()
                Text(clock(Double(range.upperBound) / 100))
            }
            .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            .accessibilityElement(children: .combine).accessibilityLabel("Trim from \(range.lowerBound) to \(range.upperBound) centiseconds")
            let level = Int((sound.volume * 127).rounded())
            let pan = Int((sound.pan * (sound.pan < 0 ? 64 : 63)).rounded())
            HStack {
                Text(sound.mode.name).foregroundStyle(ink)
                Spacer()
                Text("Level \(level)")
                Spacer()
                Text(pan == 0 ? "Center" : "\(pan < 0 ? "L" : "R") \(abs(pan))")
            }.font(.headline.monospacedDigit())
        } else if monitor.capturing != nil {
            Label("Checking microphone…", systemImage: "mic")
        } else if lane.missing {
            Label("Take not on this iPhone", systemImage: "waveform.slash")
        } else if lane.sound?.takeID == 0 {
            Label("Empty sound", systemImage: "waveform")
        }
    }

    private var hint: String {
        if recording, let mode = monitor.captureMode, mode.isArmed {
            if monitor.pass == 0 {
                return mode == .armLoop ? "Waiting for step 1. Start playback or press REC to cancel." : "Waiting for the next step. Start playback or press REC to cancel."
            }
            return "Press REC to finish and keep playing, or stop transport. Up to 16 takes or one minute including the wait."
        }
        if recording { return "Press REC on LOOM to finish. The take stops at one minute." }
        if monitor.capturing != nil { return "Allow microphone access if asked. Press REC again to cancel." }
        if !monitor.usbOutput { return "MIDI is connected. Select LOOM as the iPhone audio output or reconnect the USB cable." }
        if let message = monitor.message { return message }
        if lane.missing { return "Reconnect the original phone or turn PRESET to choose another take." }
        guard let sound = lane.sound else { return "Open CLIPS on LOOM or press a black key to refresh the kit." }
        if sound.takeID == 0 { return "Press REC on LOOM to record. For vocals, use headphones on the FM-1." }
        if followArea == .edit {
            if let group = monitor.groups[sound.takeID], let number = group.number(of: sound.takeID) {
                return "Default: take \(number) of \(group.ids.count). On Trim, tap a white key to choose a take. To write a switch during playback, hold the selected clip’s black key and tap the take’s white key."
            }
            return "Adjust START and END on LOOM to update the trim here. Tap white key 1 to audition."
        }
        if let group = monitor.groups[sound.takeID], let number = group.number(of: sound.takeID) {
            return "Default: take \(number) of \(group.ids.count). On EDIT → Trim, tap a white key to choose a take. To write a switch during playback, hold the selected clip’s black key and tap the take’s white key."
        }
        if sound.mode == .verse { return "Only the first start plays. The verse carries across scenes until it ends or you stop." }
        return "EDIT trims this sound. Hold REC and turn knob 4 for Loop or Punch. For a vocal across repeats, choose Verse with knob 4 on SEQ."
    }

    private func laneRow(_ i: Int) -> some View {
        let slot = monitor.lanes[i]
        let color = LoomInk.clip(i)
        let name: String
        if monitor.capturing == i { name = recording ? "REC" : "Mic" }
        else if let effect = monitor.effects[i] { name = effect.name }
        else if slot.missing { name = "Missing" }
        else if let sound = slot.sound {
            if let number = monitor.groups[sound.takeID]?.number(of: sound.takeID) { name = "Take \(number)" }
            else { name = sound.takeID == 0 ? "Empty" : sound.mode.name }
        } else { name = "—" }
        return HStack(spacing: 10) {
            Text("\(i + 1)").font(.headline.bold().monospacedDigit()).frame(minWidth: 32, minHeight: 28)
                .foregroundStyle(index == i ? .black : color)
                .background(index == i ? color : color.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.subheadline.weight(.semibold)).foregroundStyle(index == i ? color : .primary)
                if let number = monitor.playingTakes[i] {
                    Label("Playing take \(number)", systemImage: "play.fill")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(color)
                }
            }
            .frame(minWidth: 60, alignment: .leading).layoutPriority(1)
            if let preview = slot.preview, monitor.capturing != i {
                ClipWaveform(peaks: preview.peaks, ink: color, sound: slot.sound).frame(height: 28)
                Text(String(format: "%.1fs", Double(slot.range?.count ?? 0) / 100)).font(.caption.monospacedDigit())
                    .fixedSize()
            } else if let meter = monitor.meter, monitor.capturing == i {
                ClipWaveform(peaks: meter.peaks, ink: color).frame(height: 28)
            } else {
                Rectangle().fill(.white.opacity(0.12)).frame(height: 1)
            }
        }
        .frame(minHeight: 36)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(index == i ? .isSelected : [])
    }
}

struct ClipWaveform: View {
    let peaks: [UInt8]
    let ink: Color
    var sound: ClipCommand?
    var cursor: Double?
    var selection: Range<Double>?

    var body: some View {
        Canvas { context, size in
            let step = size.width / CGFloat(peaks.count)
            let start = size.width * CGFloat(selection?.lowerBound ?? Double(sound?.start ?? 0) / 127)
            let end = size.width * CGFloat(selection?.upperBound ?? Double(sound?.end ?? 127) / 127)
            let trimmed = sound != nil || selection != nil
            let height = size.height
            func stripe(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ h: CGFloat, _ color: Color) {
                context.fill(Path(CGRect(x: x, y: y, width: width, height: h)), with: .color(color))
            }
            stripe(0, 0, size.width, height, .black)
            if trimmed { stripe(start, 0, end - start, height, ink.opacity(0.09)) }
            for tick in 1..<4 { stripe(size.width * CGFloat(tick) / 4, 0, 1, height, .white.opacity(0.15)) }
            for (i, peak) in peaks.enumerated() {
                let x = CGFloat(i) * step
                let h = max(1, CGFloat(peak) / 127 * height * 0.9)
                stripe(x, (height - h) / 2, max(1, step - 0.5), h, x < start || x >= end ? .gray : ink)
            }
            if trimmed && height > 40 {
                stripe(start, 0, 1, height, .white)
                stripe(start, 0, 6, 3, .white)
                stripe(end - 1, 0, 1, height, .white)
                stripe(end - 6, height - 3, 6, 3, .white)
            }
            if let cursor { stripe(CGFloat(cursor) * (size.width - 2), 0, 2, height, .white) }
        }.accessibilityHidden(true)
    }
}

private struct Recordings: View {
    let book: Book
    @State private var takes: [(date: Date, id: Int)] = []
    @State private var numbers: [Int: String] = [:]
    @State private var failed = false

    var body: some View {
        List {
            Section {
                ForEach(takes, id: \.id) { take in
                    if let url = USBClips.recordings.file(take.id) {
                        let date = take.date.formatted(date: .abbreviated, time: .standard)
                        HStack(spacing: 10) {
                            VStack(alignment: .leading) {
                                if let number = numbers[take.id] { Text(number).font(.headline) }
                                Text(date).font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            ShareLink(item: url) {
                                Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
                            }.accessibilityLabel("Share original recording from \(date)")
                            ListenButton(book: book, source: .take(url, nil), title: numbers[take.id] ?? date)
                        }.buttonStyle(.borderless)
                    }
                }
            } footer: {
                Text("Play a take to audition a cut or try it on the keys. Share exports the original CAF.")
            }
        }
        .overlay {
            if takes.isEmpty { ContentUnavailableView(failed ? "Couldn’t open recordings" : "No recordings yet", systemImage: "waveform") }
        }
        .navigationTitle("Recordings")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            do {
                let store = USBClips.recordings
                let listing = try await Task.detached {
                    let all = try store.recordings()
                    var labels: [Int: String] = [:]
                    for (_, id) in all where labels[id] == nil {
                        guard let group = store.group(for: id) else { continue }
                        for (index, member) in group.ids.enumerated() {
                            labels[member] = "Take \(index + 1) of \(group.ids.count)"
                        }
                    }
                    return (all, labels)
                }.value
                numbers = listing.1
                takes = listing.0.reversed()
            }
            catch { failed = true }
        }
    }
}

#if targetEnvironment(simulator)
// Preview the real monitor views with deterministic, synthetic panel messages.
// No audio session, microphone, saved files, or connected instrument needed.
extension ClipMonitor {
    func showFixtureIfRequested() {
        let args = ProcessInfo.processInfo.arguments
        if !connected && args.contains("--demo-calibration") {
            connected = true
            usbOutput = true
            calibrating = true
            calibrationLiveDB = -4
            calibrationNote = "3 of 5 pairs in range. Checking again. Keep the earpiece still."
            return
        }
        let mic = args.contains("--demo-mic")
        let multi = args.contains("--demo-takes") || args.contains("--demo-follow-clips")
        guard !connected, multi || mic || args.contains("--demo-verse") else { return }
        connected = true
        usbOutput = true
        let focus = args.contains("--demo-c11") ? ClipCommand.laneCount - 1 : 1
        for i in lanes.indices {
            let mode: UInt8 = i == focus ? 3 : i == 0 ? 1 : 0
            let frames = i == focus ? 3640 : i == 0 ? 800 : i == 2 ? 120 : 0
            let samples: [Float] = (0..<frames).map { frame in
                let n = Double(frame / 7 + 19 * i)
                return Float(abs(sin(n * 0.52) * cos(n * 0.11)) * (frame % 320 < 43 ? 0.08 : 1))
            }
            let preview = samples.withUnsafeBufferPointer { ClipPreview(samples: $0, sampleRate: 100) }
            let op: UInt8 = i != focus ? 10 : mic ? (multi ? 11 : 2) : 1
            let id = frames == 0 || (mic && i == focus) ? 0 : i + 1
            let bytes: [UInt8] = [240, 125, 76, 67, 1, op, UInt8(i), 1, UInt8(id), 0, 0, 0, 5, 119, 108, 64, mode, 247]
            if let cmd = ClipCommand(bytes) { receive(cmd, cached: id == 0 ? nil : preview) }
        }
        if multi {
            groups[focus + 1] = ClipGroup([7, focus + 1, 9, 12])
            if mic { pass = 3 }
            else if args.contains("--demo-lock") {
                showPlayingTake(1, in: 0)
                showPlayingTake(3, in: focus)
            }
        }
        if mic {
            var micMeter = Meter()
            for i in 0...114 {
                let level = -46 + abs(sin(Double(i) * 0.48) * 38)
                micMeter.sample(seconds: Double(i) / 4, decibels: level)
            }
            meter = micMeter
        }
        if args.contains("--demo-vocal-monitor") {
            vocalMonitorEnabled = true
            monitorPeak(args.contains("--demo-silent-mic") ? 0 : 0.12)
        }
    }
}
#endif
#endif
