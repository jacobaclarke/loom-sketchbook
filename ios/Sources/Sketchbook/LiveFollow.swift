#if os(iOS)
import SwiftUI
import SketchCore

struct ProjectSlotSection: View {
    @ObservedObject var book: Book
    let context: FollowContext
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var naming: FollowContext?
    @State private var unloading: FollowContext?
    @State private var choosingSlot: FollowContext?
    @State private var placing: SlotChoice?
    @State private var draft = ""

    private struct SlotChoice: Hashable {
        let slot: Int, context: FollowContext
    }

    var body: some View {
        let slots = context.projectSlots
        Section {
            ForEach(FollowProjectSlots.numbers, id: \.self) { slot in
                if slots?.canOpen(slot) == true {
                    Button { book.openSlot(slot, in: context) } label: {
                        projectRow(slot) { Text("Open") }
                    }
                    .disabled(!book.canSendSound)
                } else if slots?.active == slot {
                    current(slot, slots: slots)
                } else {
                    projectRow(slot) {
                        Text(slots == nil ? "Unknown" : slots?.isSaved(slot) == true ? "Saved" : "Empty")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let slots, slots.supportsLibrary {
                if slots.active == nil { current(nil, slots: slots) }
                if let song = slots.loadedSong {
                    NavigationLink(value: BrowserRoute.recordings(song)) {
                        Label("Recordings", systemImage: "waveform").frame(minHeight: 44)
                    }
                    .accessibilityLabel("Recordings for \(book.songTitle(song))")
                } else {
                    Text("Name the project to record a full song.").font(.footnote).foregroundStyle(.secondary)
                }
                Button {
                    draft = slots.loadedSong.flatMap(book.songName) ?? ""
                    naming = context
                } label: {
                    Label(slots.loadedSong.flatMap(book.songName) == nil ? "Name Current Project" : "Rename Current Project",
                          systemImage: "pencil").frame(minHeight: 44)
                }
                .disabled(!book.canSendSound || slots.block != nil || book.slotSave != nil)
                if let message = book.slotSaveMessage {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(message).font(.subheadline)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if !book.busy { Button("Cancel") { book.cancelSlotSave() } }
                    }
                    .frame(minHeight: 44)
                    .accessibilityElement(children: .combine)
                } else if slots.active == nil {
                    Button {
                        draft = slots.loadedSong.flatMap(book.songName) ?? ""
                        choosingSlot = context
                    } label: {
                        Label("Save to a Slot", systemImage: "square.and.arrow.down").frame(minHeight: 44)
                    }
                    .disabled(!book.canSendSound || slots.block != nil)
                }
                if let active = slots.active, slots.isSaved(active) {
                    Button { unloading = context } label: {
                        Label("Back Up & Unload", systemImage: "arrow.down.to.line").frame(minHeight: 44)
                    }
                    .disabled(!book.canSendSound || !slots.canUnload)
                }
            }
            Button { book.openNewProject(in: context) } label: {
                Label("Open New Project", systemImage: "plus.circle").frame(minHeight: 44)
            }
            .disabled(!book.canSendSound || slots?.canOpenNewProject != true)
        } header: {
            Text("On LOOM")
        } footer: {
            Text(slotHint(slots) ?? "Sketchbook backs up the current project before switching.")
        }
        .alert(naming?.projectSlots?.loadedSong.flatMap(book.songName) == nil ? "Name Current Project" : "Rename Current Project",
               isPresented: presented($naming), presenting: naming) { source in
            TextField("Song name", text: $draft)
            Button("Save") { book.nameCurrent(trimmed, in: source) }.disabled(trimmed.isEmpty)
            Button("Cancel", role: .cancel) { }
        } message: { source in
            Text(source.projectSlots?.loadedSong == nil
                ? "Saves a copy on this iPhone and gives the current project a song ID."
                : "This name follows the song across slots on this iPhone.")
        }
        .confirmationDialog("Save the working project to", isPresented: presented($choosingSlot),
                            titleVisibility: .visible, presenting: choosingSlot) { source in
            ForEach(FollowProjectSlots.numbers, id: \.self) { slot in
                Button(slotChoiceTitle(slot, in: source)) { placing = SlotChoice(slot: slot, context: source) }
            }
            Button("Cancel", role: .cancel) { }
        } message: { source in
            Text(source.projectSlots?.emptySlots.isEmpty == false
                ? "Choose an empty slot to keep every song on LOOM."
                : "All slots are full. The song you replace is backed up to this iPhone first.")
        }
        .alert(placing.map(placeTitle) ?? "", isPresented: presented($placing), presenting: placing) { choice in
            if choice.context.projectSlots?.loadedSong == nil {
                TextField("Song name", text: $draft)
            }
            Button(isReplacing(choice) ? "Replace" : "Save", role: isReplacing(choice) ? .destructive : nil) {
                book.saveWorkingProject(to: choice.slot, name: trimmed, in: choice.context)
            }
            .disabled(choice.context.projectSlots?.loadedSong == nil && trimmed.isEmpty)
            Button("Cancel", role: .cancel) { }
        } message: { choice in
            Text(placeMessage(choice))
        }
        .alert("Back Up & Unload?", isPresented: presented($unloading), presenting: unloading) { source in
            Button("Back Up & Unload", role: .destructive) {
                if let slot = source.projectSlots?.active { book.unloadSlot(slot, in: source) }
            }
            Button("Cancel", role: .cancel) { }
        } message: { source in
            let slot = source.projectSlots?.active ?? 0
            let name = source.projectSlots?.loadedSong.flatMap(book.songName) ?? "the current project"
            Text("Save and verify \(name) on this iPhone, then clear Project \(slot) on LOOM. Audio files are not included.")
        }
    }

    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func occupant(_ slot: Int, in context: FollowContext) -> String? {
        guard let slots = context.projectSlots, slots.isSaved(slot) else { return nil }
        return slots.savedSong(in: slot).flatMap(book.songName) ?? "Project \(slot)"
    }

    private func slotChoiceTitle(_ slot: Int, in context: FollowContext) -> String {
        guard let name = occupant(slot, in: context) else { return "Project \(slot) · Empty" }
        return name == "Project \(slot)" ? "Replace Project \(slot)" : "Replace Project \(slot) · \(name)"
    }

    private func isReplacing(_ choice: SlotChoice) -> Bool { occupant(choice.slot, in: choice.context) != nil }

    private func placeTitle(_ choice: SlotChoice) -> String {
        isReplacing(choice) ? "Replace Project \(choice.slot)?" : "Save to Project \(choice.slot)?"
    }

    private func placeMessage(_ choice: SlotChoice) -> String {
        let confirm = "Press SEL on LOOM when asked."
        guard let name = occupant(choice.slot, in: choice.context) else {
            return "Sketchbook saves a copy on this iPhone, then loads it into Project \(choice.slot). \(confirm)"
        }
        return "Sketchbook backs up \(name) to this iPhone and empties Project \(choice.slot), " +
            "then loads the working project there. \(confirm)\n\nSamples sent from this iPhone that " +
            "aren’t saved on LOOM yet aren’t in the copy and will be lost."
    }

    private func current(_ slot: Int?, slots: FollowProjectSlots?) -> some View {
        projectRow(slot) {
            let saved = slot.map { slots?.isSaved($0) == true } ?? false
            Label(saved ? "Current" : "Current · Unsaved", systemImage: "checkmark.circle.fill")
                .foregroundStyle(Kind.project.ink)
        }
    }

    private func projectRow<Status: View>(_ slot: Int?, @ViewBuilder status: () -> Status) -> some View {
        let slots = context.projectSlots
        let isCurrent = slot == slots?.active
        let id = isCurrent ? slots?.loadedSong : slot.flatMap { slots?.savedSong(in: $0) }
        let location = slot.map { "Project \($0)" } ?? "Working project"
        let name = id.flatMap(book.songName)
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 8))
        return layout {
            VStack(alignment: .leading, spacing: 3) {
                Text(name ?? location)
                    .fontWeight(isCurrent ? .semibold : nil)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                if let id {
                    let code = String(format: "#%07X", id)
                    let detail = isCurrent ? location + " · " + code : location
                    Text(name == nil ? code : detail)
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            status().layoutPriority(1)
        }
        .frame(minHeight: 44).contentShape(Rectangle())
    }

    private func slotHint(_ slots: FollowProjectSlots?) -> String? {
        guard let slots else { return "Update FM-1 firmware to see and open its saved slots here." }
        switch slots.block {
        case .playing: return "Stop playback on LOOM to switch projects."
        case .unsaved: return "Save your changes on LOOM before switching projects."
        case .busy: return "Finish the current action on LOOM to switch projects."
        case nil:
            guard slots.supportsNewProject else { return "Update FM-1 firmware to open a new project here." }
            guard slots.supportsLibrary else { return "Update FM-1 firmware to name, load and unload projects." }
            if slots.protectsSamples { return "Can’t unload: this project protects samples that aren’t in its phone copy." }
            if slots.active == nil {
                return "Save to a Slot keeps the working project in Project 1, 2 or 3."
            }
            if slots.emptySlots.isEmpty {
                return "All slots are full. To free one, open the song you want to remove, then choose Back Up & Unload."
            }
            return "To restore a copy, tap … beside it, choose an empty slot and press SEL on LOOM."
        }
    }
}

struct LiveFollow<Row: View, CatalogRow: View>: View {
    @ObservedObject var book: Book
    @ObservedObject var firmware: FirmwareUpdates
    let catalog: [CatalogPreset]
    let row: (Sketch, FollowContext) -> Row
    let catalogRow: (CatalogPreset, FollowContext) -> CatalogRow
    let showHistory: (FollowContext) -> Void

    private var simulatorExample: FollowContext? {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--demo-follow-sampler") { return .simulatorSampler }
        if ProcessInfo.processInfo.arguments.contains("--demo-follow-projects") { return .simulatorProjects }
        if ProcessInfo.processInfo.arguments.contains("--demo-follow-clips") { return .simulatorClipTrim }
        if ProcessInfo.processInfo.arguments.contains("--demo-follow-steps") { return .simulatorSteps }
        if ProcessInfo.processInfo.arguments.contains("--demo-follow") { return .simulatorExample }
        #endif
        return nil
    }

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var height

    // Leave room to scroll above connection alerts on short or large-text screens.
    private var pinControls: Bool { height != .compact && !typeSize.isAccessibilitySize }

    private var currentContext: FollowContext? {
        if let simulatorExample { return simulatorExample }
        guard book.connected, case .following(let context) = book.followStatus else { return nil }
        return context
    }

    private var samplerTrack: Int? {
        guard let context = currentContext, context.showsSampler else { return nil }
        return context.track
    }

    private var showsClips: Bool { currentContext?.showsClips == true }

    var body: some View {
        ScrollViewReader { proxy in
            pages
                .onChange(of: samplerTrack) { _, track in
                    if track != nil { proxy.scrollTo(SampleRecorder.anchor, anchor: .top) }
                }
                .onChange(of: showsClips) { _, shown in
                    if shown { proxy.scrollTo(ClipDeck.followAnchor, anchor: .top) }
                }
        }
        .navigationTitle("Live Follow")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top, spacing: 0) {
            if pinControls, let context = currentContext {
                heading(context).padding(.horizontal, 20).padding(.vertical, 8).background(.black)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if pinControls, let context = currentContext {
                    actions(context).padding(.horizontal, 20).padding(.top, 6).background(LoomInk.panel)
                }
                ConnectionBar(book: book, history: true, inlinePresetProgress: true)
            }
        }
        .onDisappear {
            stopVocalMonitor()
            book.stopSampleAudio()
        }
        .onChange(of: showsClips && !firmware.busy) { _, shown in
            if !shown { stopVocalMonitor() }
        }
    }

    private func stopVocalMonitor() {
        guard book.clipMonitor.vocalMonitorEnabled else { return }
        book.clipMonitor.vocalMonitorEnabled = false
        book.updateVocalMonitor()
    }

    private var pages: some View {
        List {
            if !pinControls, let context = currentContext {
                Section {
                    heading(context)
                    actions(context)
                }
            }
            // Pin an unfinished take even if follow data goes away or the musician moves on.
            if samplerTrack != nil || book.sampler.phase != .idle {
                SampleRecorder(book: book, firmware: firmware, track: samplerTrack)
            }
            if let context = currentContext {
                followPage(context)
            } else if !book.connected {
                ContentUnavailableView("Connect LOOM", systemImage: "cable.connector",
                    description: Text("Connect by USB or pair in Bluetooth MIDI."))
            } else if firmware.busy || book.busy || book.sampling != nil {
                Label("Follow resumes after the transfer", systemImage: "pause.circle")
            } else {
                switch book.followStatus {
                case .connecting:
                    ProgressView("Finding the current LOOM page…")
                case .unavailable:
                    ContentUnavailableView("No page data", systemImage: "dot.radiowaves.left.and.right",
                        description: Text("Check your MIDI connection and update FM‑1 firmware if needed."))
                case .following:
                    EmptyView()
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(.black)
        .contentMargins(.top, 8, for: .scrollContent)
    }

    @ViewBuilder private func followPage(_ context: FollowContext) -> some View {
        if context.primaryKind == .project {
            projects(context)
        } else if context.showsClips {
            ClipDeck(book: book, followArea: context.area)
        } else {
            content(context)
        }
    }

    @ViewBuilder private func projects(_ context: FollowContext) -> some View {
        ProjectSlotSection(book: book, context: context)

        let saved = book.sketches.filter(context.matches).sorted { $0.captured > $1.captured }
        let autosaves = saved.filter(\.autosaved)
        Section("Autosaves on this iPhone") {
            #if targetEnvironment(simulator)
            if simulatorExample != nil {
                LabeledContent("Latest autosave", value: "124 BPM")
                LabeledContent("Earlier autosave", value: "108 BPM")
            } else {
                autosaveRows(autosaves, in: context)
            }
            #else
            autosaveRows(autosaves, in: context)
            #endif
        }
        let copies = saved.filter { !$0.autosaved }
        if !copies.isEmpty {
            Section("Other project copies") {
                ForEach(copies) { row($0, context) }
            }
        }
    }

    @ViewBuilder private func autosaveRows(_ autosaves: [Sketch], in context: FollowContext) -> some View {
        if autosaves.isEmpty {
            Text("No autosaves yet. Play on LOOM with autosave enabled to start one.")
                .foregroundStyle(.secondary)
        } else {
            ForEach(autosaves) { row($0, context) }
        }
    }

    private func heading(_ context: FollowContext) -> some View {
        let ink = context.showsSampler || context.showsClips ? Kind.sample.ink : context.primaryKind?.ink ?? .primary
        let target = [context.trackName, context.engineName].compactMap { $0 }.joined(separator: " · ")
        return ViewThatFits(in: .horizontal) {
            HStack {
                if !target.isEmpty {
                    Text(target).foregroundStyle(ink).fixedSize()
                    Spacer(minLength: 12)
                }
                Text(context.page).font(target.isEmpty ? .title2.bold() : .headline).fixedSize()
            }
            VStack(alignment: .leading, spacing: 2) {
                if !target.isEmpty { Text(target).foregroundStyle(ink) }
                Text(context.page).font(.headline)
            }
        }
        .font(.title2.bold()).monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func actions(_ context: FollowContext) -> some View {
        if context.primaryKind == .preset && context.supportsInstantPresets {
            HStack(spacing: 12) {
                soundStep(.previous, context: context)
                soundStep(.next, context: context)
            }
            .buttonStyle(.borderless).tint(Kind.preset.ink)
        } else if context.primaryKind == .sequence {
            VStack(spacing: 0) {
                Button { book.capture(.sequence) } label: {
                    Label("Save Current Sequence", systemImage: "square.and.arrow.down")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless).tint(Kind.sequence.ink)
                .disabled(!book.canSendSound)
                .accessibilityHint("Copies the selected track’s current pattern to this iPhone. Stop playback first.")
                Text("Stop playback first. Saves to this iPhone.")
                    .font(.footnote).foregroundStyle(.secondary).padding(.bottom, 6)
            }
        }
    }

    @ViewBuilder private func content(_ context: FollowContext) -> some View {
        let saved = simulatorExample == nil ? book.sketches :
            catalog.lazy.filter { context.matches($0.sketch) }.prefix(3).map(\.sketch)
        let results = saved.filter(context.matches).sorted {
            if $0.favorite != $1.favorite { return $0.favorite }
            return $0.captured > $1.captured
        }
        if let kind = context.primaryKind {
            let showCollectionsFirst = kind == .preset && results.isEmpty && catalog.contains { context.matches($0.sketch) }
            Section {
                if kind == .preset {
                    HoldPreviewPicker()
                    Text(context.supportsInstantPresets
                         ? "Stop playback first. Apply replaces this track’s sound immediately."
                         : "Stop playback, tap Send, then press SEL on LOOM to replace the sound.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if kind == .sequence, !results.isEmpty {
                    Label(context.engine == 8 ? "Hold a sequence name to hear it with this kit. Lift to stop." :
                          "Hold a sequence name to hear it with this track’s sound. Lift to stop.", systemImage: "hand.tap")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if results.isEmpty && !showCollectionsFirst {
                    Text(emptyMessage(kind, context: context)).foregroundStyle(.secondary)
                } else {
                    ForEach(results) { row($0, context) }
                }
            } header: {
                if !showCollectionsFirst {
                    Text("\(sectionTitle(kind, context: context)) · \(results.count)")
                }
            }
        } else {
            Text("No library suggestions for this page.").foregroundStyle(.secondary)
        }
        if context.suggestsSamples {
            let samples = book.sketches.filter { $0.kind == .sample }
            Section {
                if samples.isEmpty {
                    Text("No samples saved here yet.").foregroundStyle(.secondary)
                } else {
                    ForEach(samples) { row($0, context) }
                }
            } header: {
                Text("Samples on this iPhone")
            } footer: {
                Text("Send replaces this track’s sound without saving. Press SAVE on LOOM to keep the project.")
            }
        }
        if context.primaryKind == .preset {
            catalog(context, openFirst: results.isEmpty)
        }
        if book.versions.contains(where: context.matchesBackup) {
            Section {
                Button("Sound backups for this track and engine", systemImage: "clock.arrow.circlepath") {
                    showHistory(context)
                }
            }
        }
    }

    private func soundStep(_ step: SoundStep, context: FollowContext) -> some View {
        let title = step == .previous ? "Previous Sound" : "Next Sound"
        let sound = book.recentSound(step, in: context)
        return Button { book.stepSound(step, in: context) } label: {
            VStack(spacing: 2) {
                Label(step == .previous ? "Previous" : "Next", systemImage: step == .previous ? "arrow.uturn.backward" : "arrow.uturn.forward")
                    .font(.headline)
                // Reserve one line so a change in history doesn't shift the list.
                Text(sound ?? " ").font(.caption).lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .disabled(sound == nil || !book.canSendSound)
        .accessibilityLabel(title)
        .accessibilityValue(sound ?? "Unavailable")
    }

    @ViewBuilder private func catalog(_ context: FollowContext, openFirst: Bool) -> some View {
        let collections = Dictionary(grouping: catalog.filter { context.matches($0.sketch) }, by: \.collection)
        let names = collections.keys.sorted()
        if !names.isEmpty {
            Section {
                ForEach(names, id: \.self) { name in
                    let entries = collections[name, default: []]
                    FollowPresetGroup(title: "\(name) · \(entries.count)", initiallyExpanded: openFirst && name == names.first) {
                        ForEach(entries) { catalogRow($0, context) }
                    }
                }
            } header: {
                Text("Sound collections")
            }
            .id(context.engine)
        }
    }

    private func sectionTitle(_ kind: Kind, context: FollowContext) -> String {
        switch kind {
        case .preset: "My Sounds"
        case .sequence: context.engine == 8 ? "Drum sequences" : "Melodic sequences"
        case .project, .sample: kind.title
        }
    }

    private func emptyMessage(_ kind: Kind, context: FollowContext) -> String {
        switch kind {
        case .preset: "No saved presets for \(context.engineName ?? "this engine") yet."
        case .sequence: "No saved sequences match this track type yet."
        case .project: "No projects saved on this iPhone yet."
        case .sample: "No samples saved on this iPhone yet."
        }
    }
}

private struct FollowPresetGroup<Rows: View>: View {
    let title: String
    let rows: Rows
    @State private var expanded: Bool

    init(title: String, initiallyExpanded: Bool, @ViewBuilder rows: () -> Rows) {
        self.title = title
        self.rows = rows()
        self._expanded = State(initialValue: initiallyExpanded)
    }

    var body: some View {
        DisclosureGroup(title, isExpanded: $expanded) { rows }
    }
}
#endif
