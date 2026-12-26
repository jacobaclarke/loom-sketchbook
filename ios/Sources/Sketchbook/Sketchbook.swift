#if os(iOS)
import SwiftUI
import CoreAudioKit
import UniformTypeIdentifiers
import SketchCore

@main struct SketchbookApp: App {
    @StateObject private var book = Book()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Browser(book: book, firmware: book.firmware)
                .preferredColorScheme(.dark)
                .tint(LoomInk.lanes[1])
                .onChange(of: phase, initial: true) { _, phase in
                    switch phase {
                    case .active: book.open()
                    case .background: book.close()
                    default: break
                    }
                }
        }
    }
}

extension Kind {
    var title: String {
        switch self {
        case .project: "Projects"
        case .preset: "Presets"
        case .sequence: "Sequences"
        case .sample: "Samples"
        }
    }
    var symbol: String {
        switch self {
        case .project: "square.stack"
        case .preset: "slider.horizontal.3"
        case .sequence: "pianokeys"
        case .sample: "waveform"
        }
    }
    var ink: Color {
        switch self {
        case .project: LoomInk.lanes[0]
        case .preset: LoomInk.lanes[1]
        case .sample: LoomInk.lanes[2]
        case .sequence: LoomInk.lanes[3]
        }
    }
    var action: String {
        switch self {
        case .project: "Current project"
        case .preset: "Selected track’s preset"
        case .sequence: "Selected track’s sequence"
        case .sample: "Choose samples…"
        }
    }
    var confirmation: String {
        switch self {
        case .project: "replace the project and unsaved edits"
        case .preset: "replace the selected track’s sound"
        case .sequence: "use a free pattern on the selected track"
        case .sample: "try the sample on the selected track"
        }
    }
}

extension Sketch {
    var title: String { name.isEmpty ? captured.formatted(date: .abbreviated, time: .standard) : name }
    var time: String { captured.formatted(date: .omitted, time: .standard) }
}

func presented<T>(_ value: Binding<T?>) -> Binding<Bool> {
    Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
}

enum BrowserRoute: Hashable {
    case recordings(Int)
    case notes(Int)
    case reference
    case follow
    case history(UUID?)
    case followHistory(FollowContext)
}

private struct BluetoothMIDIPicker: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> CABTMIDICentralViewController {
        CABTMIDICentralViewController()
    }
    func updateUIViewController(_ controller: CABTMIDICentralViewController, context: Context) {}
}

private struct Browser: View {
    @ObservedObject var book: Book
    @ObservedObject var firmware: FirmwareUpdates
    private static let soundCatalog = LegacySoundCatalog.catalog(at: URL.applicationSupportDirectory.appending(path: "SoundCatalog-v1.json"))
    @AppStorage("autosavePlayedProjects") private var autosave = true
    @AppStorage("backupSoundEdits") private var backupSounds = true
    @AppStorage("backupOnConnection") private var backupOnConnection = true
    @Environment(\.scenePhase) private var phase
    private enum Shelf: String, CaseIterable {
        case projects = "Projects", sounds = "Sounds", clips = "Clips", more = "More"

        var ink: Color {
            switch self {
            case .projects: LoomInk.lanes[0]
            case .sounds: LoomInk.lanes[1]
            case .clips: LoomInk.lanes[2]
            case .more: LoomInk.lanes[3]
            }
        }
    }
    @Environment(\.dynamicTypeSize) private var typeSize
    private enum Sounds: String, CaseIterable { case mine = "My Sounds", packs = "Local Packs", factory = "Factory", imported = "Imported" }
    #if targetEnvironment(simulator)
    @State private var demoListen = false
    @State private var shelf: Shelf = {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--show-sequences") { return .more }
        if args.contains("--demo-verse") || args.contains("--demo-mic") || args.contains("--demo-takes") || args.contains("--show-clips") { return .clips }
        return args.contains("--show-sounds") || args.contains("--show-sound-packs") ? .sounds : .projects
    }()
    @State private var sounds: Sounds = ProcessInfo.processInfo.arguments.contains("--show-sound-packs") ? .packs :
        ProcessInfo.processInfo.arguments.contains("--show-sounds") ? .factory : .mine
    #else
    @State private var shelf: Shelf = .projects
    @State private var sounds: Sounds = .mine
    #endif
    @State private var importing = false
    @State private var engine: String?
    @State private var role: String?
    @State private var moreKind: Kind = .sequence
    @State private var favorites = false
    @State private var query = ""
    @State private var rename: Sketch?
    @State private var draft = ""
    @State private var deletion: Sketch?
    @State private var help = ProcessInfo.processInfo.arguments.contains("--show-settings")
    @State private var bluetoothPicker = false
    @State private var path: [BrowserRoute] = {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--show-recordings") { return [.recordings(1042)] }
        if ProcessInfo.processInfo.arguments.contains("--show-reference") { return [.reference] }
        if ProcessInfo.processInfo.arguments.contains("--show-follow") ||
            ProcessInfo.processInfo.arguments.contains("--demo-follow-sampler") ||
            ProcessInfo.processInfo.arguments.contains("--demo-follow-projects") ||
            ProcessInfo.processInfo.arguments.contains("--demo-follow-steps") ||
            ProcessInfo.processInfo.arguments.contains("--demo-follow-clips") { return [.follow] }
        #endif
        return []
    }()
    @AppStorage("keepAwakeConnected") private var stayAwake = false

    private var workspaceTabs: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: typeSize.isAccessibilitySize ? 2 : 4)
        return LazyVGrid(columns: columns, spacing: 6) {
            ForEach(Shelf.allCases, id: \.self) { item in
                Button { shelf = item } label: {
                    Text(item.rawValue).font(.subheadline.bold()).fontWidth(.condensed)
                        .foregroundStyle(shelf == item ? .black : item.ink)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(shelf == item ? item.ink : LoomInk.panel, in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(shelf == item ? .isSelected : [])
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 6)
        .background(.black)
    }

    private var workspaceList: some View {
        List {
                if shelf == .projects { deviceProjects }
                if firmware.updateAvailable || firmware.busy || firmware.result != nil || firmware.port == .loader {
                    Button { help = true } label: {
                        Label(firmware.activity ?? firmware.result ?? (firmware.port == .loader ? "FM‑1 in update mode" : "FM‑1 update available"),
                              systemImage: "arrow.down.circle")
                    }
                }
                if book.unreadable > 0 {
                    Label("\(book.unreadable) unreadable sketches left on this phone.", systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                }
                switch shelf {
                case .projects: projects
                case .sounds: soundLibrary
                case .clips: ClipDeck(book: book)
                case .more: otherLibrary
                }
        }
        .scrollContentBackground(.hidden)
        .background(Color.black)
        .contentMargins(.top, 10, for: .scrollContent)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                workspaceTabs
                if shelf != .clips { CaptureStrip(monitor: book.clipMonitor) { shelf = .clips } }
            }
        }
    }

    @ViewBuilder private var searchableLibrary: some View {
        if shelf == .clips { workspaceList }
        else { workspaceList.searchable(text: $query, prompt: shelf == .sounds ? "Name, engine or role" : "Name, date or BPM") }
    }

    private var navigation: some View {
        NavigationStack(path: $path) { configuredWorkspace }
    }

    private var configuredWorkspace: some View {
        searchableLibrary
            .navigationDestination(for: BrowserRoute.self) { route in
                switch route {
                case .recordings(let song):
                    SongRecordingsView(book: book, song: song)
                case .notes(let song):
                    SongNotesView(book: book, song: song)
                case .reference:
                    ReferenceView(deck: book.reference)
                case .follow:
                    LiveFollow(book: book, firmware: firmware, catalog: Self.soundCatalog, row: { sketch, context in
                        row(sketch, follow: context)
                    }, catalogRow: { catalogRow($0, follow: $1) }) { context in
                        path.append(.followHistory(context))
                    }
                case .history(let session):
                    SoundBackups(book: book, session: session)
                case .followHistory(let context):
                    SoundBackups(book: book, session: nil, context: context)
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) { ConnectionBar(book: book, activityOnly: true) }
            .navigationTitle("LOOM")
            .navigationBarTitleDisplayMode(.inline)
            #if targetEnvironment(simulator)
            .task {
                book.clipMonitor.showFixtureIfRequested()
                let args = ProcessInfo.processInfo.arguments
                demoListen = args.contains("--demo-listen-clip") || args.contains("--demo-listen-preset")
            }
            .sheet(isPresented: $demoListen) {
                if ProcessInfo.processInfo.arguments.contains("--demo-listen-clip") {
                    ListenPanel(book: book, source: .fixture, title: "Take 2 of 4")
                } else if let item = Self.soundCatalog.first(where: {
                    $0.sketch.presetEngine == "Rayon" && PresetAudition.unavailableReason($0.sketch) == nil
                }) ?? Self.soundCatalog.first(where: { PresetAudition.unavailableReason($0.sketch) == nil }) {
                    ListenPanel(book: book, source: .preset(item.sketch), title: item.sketch.title)
                }
            }
            #endif
            .onChange(of: shelf) { _, _ in query = ""; favorites = false }
            .toolbar { workspaceToolbar }
            .onChange(of: bluetoothPicker) { _, open in book.setBluetoothPickerOpen(open) }
            .sheet(isPresented: $bluetoothPicker) { bluetoothSheet }
            .fileImporter(isPresented: $importing,
                          allowedContentTypes: [UTType(filenameExtension: "syx") ?? .data],
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    sounds = .imported
                    query = ""; favorites = false
                    book.importPresets(urls)
                case .failure(let error): book.error = error.localizedDescription
                }
            }
            .sheet(isPresented: $help) { instructions }
            .sheet(isPresented: presented($book.sampling)) {
                if let bank = book.sampling { SamplePicker(bank: bank, save: book.saveSamples) }
            }
    }

    @ToolbarContentBuilder private var workspaceToolbar: some ToolbarContent {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Live", systemImage: "dot.radiowaves.left.and.right") {
                        path.append(.follow)
                    }
                    .labelStyle(.titleAndIcon)
                    .accessibilityLabel("Live Follow")
                    .accessibilityHint("Shows what fits the current LOOM screen")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    let connection = LoomConnectionStatus(book: book)
                    Button { bluetoothPicker = true } label: {
                        Image(systemName: connection.symbol)
                    }
                    .accessibilityLabel("LOOM-8 connection")
                    .accessibilityValue(connection.text)
                    .accessibilityHint("Opens connection details and Bluetooth MIDI pairing")
                    .disabled(book.busy || firmware.busy)
                    Button("Settings and help", systemImage: "gearshape") { help = true }
                    Menu {
                        Section("Save from LOOM • Stop playback first") {
                            ForEach(Kind.allCases, id: \.self) { kind in
                                Button(kind.action, systemImage: kind.symbol) {
                                    shelf = kind == .project ? .projects : kind == .preset ? .sounds : .more
                                    if kind == .preset { sounds = .mine }
                                    if kind == .sequence || kind == .sample { moreKind = kind }
                                    query = ""; favorites = false
                                    book.capture(kind)
                                }
                            }
                        }
                    } label: { Label("Save from LOOM", systemImage: "plus") }
                    .disabled(!book.connected || book.busy || firmware.busy)
                }
    }

    private var bluetoothSheet: some View {
                NavigationStack {
                    BluetoothMIDIPicker()
                        .safeAreaInset(edge: .top, spacing: 0) { ConnectionBar(book: book) }
                        .navigationTitle("Bluetooth MIDI")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button("Done") { bluetoothPicker = false } }
                }
    }

    // Both screens use the same MIDI context. Keep one poller across navigation.
    private var needsContext: Bool {
        // The first iOS recording permission prompt temporarily makes us inactive.
        guard phase == .active || (phase == .inactive && book.recordingSong), book.connected else { return false }
        if case .recordings = path.last { return true }
        return path.last == .follow || (path.isEmpty && shelf == .projects)
    }

    var body: some View {
        navigation
        .task(id: needsContext) {
            book.stopFollowing()
            guard needsContext else { return }
            while !Task.isCancelled {
                book.pollFollow()
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
        .onChange(of: shelf == .clips && path.isEmpty && !firmware.busy) { _, shown in
            if !shown { book.cancelCalibration() }
            if !shown, book.clipMonitor.vocalMonitorEnabled {
                book.clipMonitor.vocalMonitorEnabled = false
                book.updateVocalMonitor()
            }
        }
        .onChange(of: shelf == .more && moreKind == .sample && path.isEmpty) { _, shown in
            if !shown { book.stopSampleAudio() }
        }
        .onChange(of: phase == .active && (path.last == .reference || book.recordingSong || firmware.busy || book.clipMonitor.vocalMonitorGain != nil || book.sampler.capturing || book.clipMonitor.capturing != nil || (stayAwake && book.connected)), initial: true) { _, awake in
            UIApplication.shared.isIdleTimerDisabled = awake
        }
        .task(id: [autosave, backupSounds, backupOnConnection, phase == .active, book.connected, book.bluetooth]) {
            book.stopPolling()
            guard phase == .active && book.connected else { return }
            // Never launch competing requests. Reserve every fourth tick for the rolling project.
            var tick = 0
            while !Task.isCancelled {
                if !book.checkConnection(automatic: backupOnConnection) && !book.busy {
                    if autosave && tick == 0 { book.poll(sounds: false) }
                    else if backupSounds { book.poll(sounds: true) }
                    tick = (tick + 1) % 4
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
        .alert(rename?.kind == .project ? "Rename Project" : "Rename sketch", isPresented: presented($rename)) {
            TextField(rename?.kind == .project ? "Song name" : "Sketch name", text: $draft)
            Button("Save") {
                if let rename { book.rename(rename, to: draft.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }
            .disabled(rename?.kind == .project && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { }
        } message: { Text(rename?.kind == .project ? "This name follows the song across slots on this iPhone." : "Leave blank to use the capture date and time.") }
        .alert(deletion?.kind == .project ? "Delete this iPhone copy?" : "Delete sketch?", isPresented: presented($deletion), presenting: deletion) { sketch in
            Button("Delete", role: .destructive) {
                if book.listening.sampleID == sketch.id { book.stopListening() }
                book.delete(sketch)
            }
            Button("Cancel", role: .cancel) { }
        } message: { item in
            if item.kind == .project {
                let date = item.captured.formatted(date: .abbreviated, time: .standard)
                Text("\(book.projectTitle(item)) · \(date)\nThis can’t be undone. Nothing on LOOM will change.")
            } else {
                Text("Remove “\(item.title)” from this iPhone? This can’t be undone.")
            }
        }
        .alert("Sketchbook", isPresented: presented($book.error), presenting: book.error) { _ in
            Button("OK", role: .cancel) { }
        } message: { Text($0) }
    }

    private func matchesSaved(_ item: Sketch) -> Bool {
        guard !favorites || item.favorite else { return false }
        var display = item
        if let name = item.songID.flatMap(book.songName) { display.name = name }
        return display.matches(query)
    }

    @ViewBuilder private var deviceProjects: some View {
        if book.connected {
            switch book.followStatus {
            case .following(let context):
                ProjectSlotSection(book: book, context: context)
            case .connecting:
                Section("On LOOM") { ProgressView("Checking project slots…") }
            case .unavailable:
                Section("On LOOM") {
                    Text("Can’t read project slots. Check the MIDI connection and FM‑1 firmware.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        #if targetEnvironment(simulator)
        if !book.connected && ProcessInfo.processInfo.arguments.contains("--demo-project-library") {
            ProjectSlotSection(book: book, context: .simulatorProjects)
        }
        #endif
    }

    @ViewBuilder private var projects: some View {
        let groups = ProjectGroup.organize(book.sketches)
        let current = !favorites && query.isEmpty ? book.lastAutosave : nil
        let visible = groups.filter { group in
            group.projects.contains { $0.id != current?.id && matchesSaved($0) }
        }
        // A performance can outlive every snapshot of its project.
        let audioOnly = Set(book.recordings.map(\.song)).subtracting(book.sketches.compactMap(\.embeddedSongID))
            .filter { !favorites && (query.isEmpty || book.songTitle($0).localizedCaseInsensitiveContains(query)) }.sorted()
        if book.songExportCount > 0 && query.isEmpty && !favorites {
            Section {
                ShareLink(item: book.songExportFile(),
                          preview: SharePreview("LOOM songs for AI feedback")) {
                    Label("Export for AI feedback", systemImage: "square.and.arrow.up").frame(minHeight: 44)
                }
            } footer: {
                Text("One Markdown file with every song’s sounds, scenes, song order and notes, decoded from its newest saved copy, plus instructions for the AI to critique composition, instrumentation and melody. Choose Copy to paste it into a chat. Audio isn’t included.")
            }
        }
        if !audioOnly.isEmpty {
            Section("Project recordings") {
                ForEach(audioOnly, id: \.self) { song in
                    NavigationLink(value: BrowserRoute.recordings(song)) {
                        Label(book.songTitle(song), systemImage: "waveform")
                    }
                    notesLink(song)
                }
            }
        }
        if !groups.isEmpty {
            Section("On this iPhone") { Toggle("Favorites only", systemImage: "star", isOn: $favorites) }
        }
        if let current {
            Section("Latest autosave") {
                row(current)
                if let song = current.embeddedSongID { notesLink(song) }
                if let song = current.songID { recordingLink(song) }
                Button("Keep Take", systemImage: "square.on.square") { book.keep(current) }
                    .disabled(book.alreadyKept(current))
            }
        }
        if visible.isEmpty && current == nil && audioOnly.isEmpty {
            if !query.isEmpty { ContentUnavailableView.search(text: query) }
            else if favorites { ContentUnavailableView("No favorite projects", systemImage: "star") }
            else { ContentUnavailableView("No projects on this iPhone", systemImage: "square.stack",
                description: Text("Play on LOOM to start an autosave, or stop and choose + → Current project.")) }
        }
        if !visible.isEmpty {
            Section("Project library") {
                ForEach(visible) { group in
                    let items = group.projects.filter { $0.id != current?.id && matchesSaved($0) }
                    switch group.id {
                    case .song(let id):
                        let title = book.songTitle(id)
                        if items.count == 1 { row(items[0]); notesLink(id); recordingLink(id) }
                        else { projectDisclosure(title, items: items, song: id) }
                    case .individual: ForEach(items) { row($0) }
                    case .slot(let slot): projectDisclosure("From LOOM slot \(slot)", items: items)
                    case .session:
                        let title = group.projects.first(where: \.autosaved)?.title ?? group.projects.last?.title ?? "Project session"
                        projectDisclosure(title, items: items)
                    }
                }
            }
        }
    }

    private func notesLink(_ song: Int) -> some View {
        let written = SongNotes.hasText(book.notes(for: song))
        return NavigationLink(value: BrowserRoute.notes(song)) {
            Label(written ? "Notes" : "Add notes", systemImage: "text.alignleft")
                .foregroundStyle(Kind.project.ink)
        }
    }

    @ViewBuilder private func recordingLink(_ song: Int) -> some View {
        let count = book.recordings.filter { $0.song == song }.count
        if count > 0 {
            NavigationLink(value: BrowserRoute.recordings(song)) {
                Label("Recordings (\(count))", systemImage: "waveform").foregroundStyle(Kind.project.ink)
            }
        }
    }

    @ViewBuilder private func songLocation(_ id: Int) -> some View {
        if let location = currentSlots?.songLocation(id) {
            Text(location).font(.subheadline).foregroundStyle(Kind.project.ink)
        }
    }

    @ViewBuilder private func projectDisclosure(_ title: String, items: [Sketch], song: Int? = nil) -> some View {
        if query.isEmpty {
            DisclosureGroup {
                if let song { notesLink(song); recordingLink(song) }
                ForEach(items) { row($0, groupedBySong: song != nil) }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    if let song { songLocation(song) }
                    Text(items.count == 1 ? "1 saved copy" : "\(items.count) saved copies")
                        .foregroundStyle(.secondary).font(.subheadline)
                }
            }
        } else {
            ForEach(items) { row($0) }
            if let song { notesLink(song); recordingLink(song) }
        }
    }

    @ViewBuilder private var soundLibrary: some View {
        Section {
            Picker("Sound collection", selection: $sounds) {
                ForEach(Sounds.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            HoldPreviewPicker()
            Button("Import presets from Files", systemImage: "square.and.arrow.down") { importing = true }
        }
        switch sounds {
        case .mine, .imported:
            Section {
                Toggle("Favorites only", systemImage: "star", isOn: $favorites)
                let entries = book.sketches.filter { $0.kind == .preset &&
                    (sounds == .mine || $0.presetImportSource != nil) && matchesSaved($0) }
                if entries.isEmpty {
                    if !query.isEmpty { ContentUnavailableView.search(text: query) }
                    else if favorites { ContentUnavailableView("No favorite sounds", systemImage: "star") }
                    else { ContentUnavailableView(sounds == .imported ? "No imported presets" : "No saved sounds",
                        systemImage: "slider.horizontal.3", description: Text(sounds == .imported
                            ? "Choose a LOOM format-21 SysEx pack from Files."
                            : "Save a sound from LOOM, Local Packs or Factory to find it here.")) }
                }
                ForEach(entries) { row($0) }
            }
        case .packs, .factory: catalogLibrary
        }
        Section {
            NavigationLink(value: BrowserRoute.history(nil)) { Label("Sound backups", systemImage: "clock.arrow.circlepath") }
        } footer: {
            if !backupSounds { Text("Automatic sound backups are off.") }
        }
    }

    @ViewBuilder private var catalogLibrary: some View {
        let all = Self.soundCatalog.filter { ($0.collection == "Factory") == (sounds == .factory) }
        let entries = all.filter { $0.matches(query) && (sounds != .factory ||
            ((engine == nil || $0.sketch.presetEngine == engine) && (role == nil || $0.role == role))) }
        if sounds == .factory {
            Section {
                Picker("Engine", selection: $engine) {
                    Text("All engines").tag(nil as String?)
                    ForEach(Set(all.compactMap { $0.sketch.presetEngine }).sorted(), id: \.self) { Text($0).tag(Optional($0)) }
                }
                Picker("Role", selection: $role) {
                    Text("All roles").tag(nil as String?)
                    ForEach(Set(all.compactMap(\.role)).sorted(), id: \.self) { Text($0).tag(Optional($0)) }
                }
            }
        }
        if all.isEmpty {
            ContentUnavailableView("Preset catalog unavailable", systemImage: "exclamationmark.triangle")
        } else if entries.isEmpty {
            if !query.isEmpty { ContentUnavailableView.search(text: query) }
            else { ContentUnavailableView("No matching sounds", systemImage: "magnifyingglass") }
        }
        ForEach(Set(entries.map(\.collection)).sorted(), id: \.self) { collection in
            let section = entries.filter { $0.collection == collection }
            Section("\(collection) · \(section.count)") {
                ForEach(section) { catalogRow($0) }
            }
        }
    }

    private var currentSlots: FollowProjectSlots? {
        guard book.connected, case .following(let context) = book.followStatus else { return nil }
        return context.projectSlots
    }
    private var canSend: Bool { book.canSendSound }

    private func sendPresetButton(_ sketch: Sketch, in context: FollowContext) -> some View {
        let sending = book.sendingFollowPreset == sketch.id
        let action = context.supportsInstantPresets ? "Apply" : "Send"
        return Button { book.sendFollowPreset(sketch, in: context) } label: {
            Text(action)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 8).frame(minWidth: 52, minHeight: 44)
                .background(Kind.preset.ink.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                .opacity(sending ? 0 : 1)
                .overlay {
                    if sending { ProgressView().controlSize(.small).tint(Kind.preset.ink) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(FollowSendStyle(stableAppearance: book.sendingFollowPreset != nil))
        .disabled(!canSend)
        .accessibilityLabel(sending ? "Sending \(sketch.title) to LOOM" : "\(action) \(sketch.title) to LOOM")
        .accessibilityHint(context.supportsInstantPresets ? "Replaces the selected track’s sound immediately." :
            "Confirm on LOOM to replace the selected track’s sound.")
    }

    private struct FollowSendStyle: ButtonStyle {
        var stableAppearance: Bool
        @Environment(\.isEnabled) private var enabled

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .foregroundStyle(enabled || stableAppearance ? Kind.preset.ink : .secondary)
                .opacity(configuration.isPressed ? 0.65 : 1)
        }
    }

    private var libraryRowLayout: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 6))
    }

    private func catalogRow(_ entry: CatalogPreset, follow: FollowContext? = nil) -> some View {
        libraryRowLayout {
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.sketch.title).font(.headline)
                Text([follow == nil ? entry.sketch.presetEngine : nil, entry.role, entry.note ?? entry.sketch.presetAssetNote]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.footnote).foregroundStyle(.secondary)
            }.accessibilityElement(children: .combine)
            .modifier(HoldPreview(book: book, item: entry.sketch, context: follow))
            HStack(spacing: 6) {
                if typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                Menu {
                    Button("Save to My Sounds", systemImage: "plus.square") { book.saveCatalogPreset(entry) }
                    if follow == nil {
                        Button("Send to LOOM", systemImage: "arrow.up.circle") { book.recall(entry.sketch) }
                            .disabled(!canSend)
                    }
                } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
                    .accessibilityLabel("Actions for \(entry.sketch.title)")
                if let follow { sendPresetButton(entry.sketch, in: follow) }
                else { ListenButton(book: book, source: .preset(entry.sketch), title: entry.sketch.title) }
            }
        }.buttonStyle(.borderless)
    }

    @ViewBuilder private var otherLibrary: some View {
        Section {
            NavigationLink(value: BrowserRoute.reference) {
                Label("Reference", systemImage: "repeat.circle")
            }
        } footer: {
            Text("Record iPhone audio through the FM-1 or open a file, then loop a passage by bar.")
        }
        Section {
            Picker("Media", selection: $moreKind) {
                Text("Sequences").tag(Kind.sequence)
                Text("Samples").tag(Kind.sample)
            }.pickerStyle(.segmented)
        }
        if moreKind == .sample {
            SampleRecorder(book: book, firmware: firmware)
        }
        Section {
            Toggle("Favorites only", systemImage: "star", isOn: $favorites)
            let items = book.sketches.filter { $0.kind == moreKind && matchesSaved($0) }
            if items.isEmpty {
                if !query.isEmpty { ContentUnavailableView.search(text: query) }
                else if favorites { ContentUnavailableView("No favorites here", systemImage: "star") }
                else { ContentUnavailableView("No \(moreKind.title.lowercased()) yet", systemImage: moreKind.symbol,
                    description: Text(moreKind == .sample ? "Record above or tap + to copy from LOOM." : "Stop playback and tap + to save from LOOM.")) }
            }
            if moreKind == .sequence, !items.isEmpty {
                Label("Stop LOOM and select a matching track. Hold a sequence name to hear it with the current sound or drum kit.", systemImage: "hand.tap")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(items) { row($0) }
        }
    }

    private func samplePlayButton(_ sample: Sketch) -> some View {
        let playing = book.listening.sampleID == sample.id && book.listening.note != nil
        return Button { book.toggleSamplePlayback(sample) } label: {
            Image(systemName: playing ? "stop.circle.fill" : "play.circle.fill")
                .font(.title2).foregroundStyle(Kind.sample.ink)
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel(playing ? "Stop \(sample.title)" : "Play \(sample.title)")
        .disabled(firmware.busy || book.sampler.capturing || book.clipMonitor.capturing != nil)
    }

    private func row(_ sketch: Sketch, follow: FollowContext? = nil, groupedBySong: Bool = false) -> some View {
        let title = book.projectTitle(sketch)
        let followPreset = sketch.kind == .preset ? follow : nil
        return libraryRowLayout {
            if sketch.kind != .preset && sketch.kind != .sample && !typeSize.isAccessibilitySize {
                Image(systemName: sketch.kind.symbol).frame(width: 24).foregroundStyle(sketch.kind.ink)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                if !groupedBySong, let song = sketch.songID {
                    songLocation(song)
                    if book.songName(song) == nil, let code = sketch.songCode {
                        Text("#\(code)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                let date = sketch.name.isEmpty && title == sketch.title ? nil : sketch.captured.formatted(date: .abbreviated, time: .shortened)
                let details = followPreset == nil ? [date, sketch.detail] : [date, sketch.presetImportSource, sketch.presetAssetNote]
                let subtitle = details.compactMap { $0 }.joined(separator: " · ")
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                }
                if sketch.kind == .sample, book.listening.sampleID == sketch.id, let message = book.listening.message {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .modifier(HoldPreview(book: book, item: sketch, context: follow))
            HStack(spacing: 6) {
                if typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                Button { book.update(sketch) { $0.favorite.toggle() } } label: {
                    Image(systemName: sketch.favorite ? "star.fill" : "star").frame(width: 44, height: 44)
                        .foregroundStyle(sketch.favorite ? Color.orange : .secondary)
                }
                .accessibilityLabel(sketch.favorite ? "Unfavorite \(title)" : "Favorite \(title)")
                Menu {
                    if sketch.autosaved {
                        Button("Keep Take", systemImage: "square.on.square") { book.keep(sketch) }
                            .disabled(book.alreadyKept(sketch))
                    }
                    if let session = sketch.projectSession, book.versions.contains(where: { $0.backup?.session == session }) {
                        Button("Sounds from this session", systemImage: "clock.arrow.circlepath") {
                            path.append(.history(session))
                        }
                    }
                    if sketch.kind == .project, book.connected, case .following(let context) = book.followStatus,
                       let slots = context.projectSlots, slots.supportsLibrary {
                        if slots.emptySlots.isEmpty {
                            Text("No empty slots on LOOM")
                        } else {
                            Section("Load on LOOM · Confirm with SEL") {
                                ForEach(slots.emptySlots, id: \.self) { slot in
                                    Button("Load into Project \(slot)", systemImage: "arrow.up.to.line") {
                                        book.install(sketch, in: slot, context: context)
                                    }.disabled(!canSend || !slots.canInstall(in: slot))
                                }
                            }
                        }
                    }
                    if followPreset == nil {
                        Button(sketch.kind == .sample ? "Send to Active Track" : sketch.kind == .project ? "Send Without Saving to a Slot" : "Send to LOOM", systemImage: "arrow.up.circle") {
                            book.recall(sketch)
                        }
                        .disabled(!canSend)
                    }
                    if let song = sketch.songID, book.recordings.contains(where: { $0.song == song }) {
                        Button("Recordings", systemImage: "waveform") { path.append(.recordings(song)) }
                    }
                    if let code = sketch.songCode { Text("Song ID · #\(code)") }
                    Button("Rename", systemImage: "pencil") { draft = sketch.songID.flatMap(book.songName) ?? sketch.name; rename = sketch }
                    Button("Delete", systemImage: "trash", role: .destructive) { deletion = sketch }
                        .disabled(book.busy)
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                }.accessibilityLabel("Actions for \(title)")
                if let followPreset { sendPresetButton(sketch, in: followPreset) }
                else if sketch.kind == .preset {
                    ListenButton(book: book, source: .preset(sketch), title: sketch.title)
                } else if sketch.kind == .sample {
                    samplePlayButton(sketch)
                }
            }
        }.buttonStyle(.borderless)
    }

    private var instructions: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("App version") {
                        let info = Bundle.main.infoDictionary
                        let version = info?["CFBundleShortVersionString"] as? String ?? "—"
                        let build = info?["CFBundleVersion"] as? String ?? "—"
                        Text("\(version) (build \(build))").monospacedDigit()
                    }
                    Toggle("Autosave played projects", isOn: $autosave)
                    Toggle("Back up sound edits", isOn: $backupSounds)
                    Toggle("Keep screen awake while connected", isOn: $stayAwake)
                }
                Section {
                    Toggle("Back up on connection", isOn: $backupOnConnection)
                    Button(book.bluetooth ? "Back up working project" : "Back up now", action: book.backUpNow)
                        .disabled(!book.canBackUp)
                    if let state = book.backupProgress { BackupStatus(state: state, wireless: book.bluetooth) }
                    if let archive = book.archiveURL {
                        ShareLink(item: archive) { Label("Share last saved-slot archive", systemImage: "square.and.arrow.up") }
                    }
                } header: {
                    Text("Library backup")
                } footer: {
                    Text("Stop playback to back up the working project. Use USB for saved slots.")
                }
                FirmwareUpdateSection(updates: firmware, sketchBusy: book.busy || book.sampling != nil)
                SpeakerSection(monitor: book.speaker, available: book.canStartSpeaker, start: book.startSpeaker)
                Section("Connect") {
                    Text("Use a USB data cable or tap Bluetooth MIDI and select FM-1. Wireless transfer requires compatible standard LOOM-8 firmware. Keep Sketchbook open and your screen awake. Firmware updates require USB.")
                    Text("Monitoring, recording clips or samples, and installing firmware keep the screen awake while Sketchbook is active.")
                }
                Section("Backup details") {
                    Text("USB also adds missing projects, user presets, favorite sequences and user samples. The .lm8b archive includes kits and modulation favorites, but not samples or unsaved edits.")
                }
                Section("Autosave") {
                    Text("Play a project to start a rolling copy. Changes update that copy every few seconds. A newly opened project gets its own copy once you play it. Recording and open menus pause transfers. Check the saved time before switching projects.")
                    Text("Keep Take freezes the displayed autosave without reading LOOM again. Find it in Projects or search for “kept”. A star only marks a favorite.")
                }
                Section("Sound backups") {
                    Text("Direct edits are saved as they arrive. Four seconds after the last change to a sound, its latest settings appear as one version. Tap ••• on a take or autosave to see sounds from that session. Stop playback to send a version to the selected melodic track.")
                }
                Section("Capture") {
                    Text("Stop playback and recording and close menus. Tap + to save the working project, a melodic track’s sound, the selected pattern or samples from the bank. HOME + SAVE on LOOM also saves a separate project copy.")
                }
                Section("Recall") {
                    Text("Stop playback before sending. With current FM-1 firmware, Apply in Live Follow replaces the selected track’s sound without pressing SEL. Use Previous Sound and Next Sound to revisit recent settings. Projects, sequences and library presets still ask on LOOM: press SEL to confirm or HOME to cancel. For projects, choose an empty slot or send without saving to a slot. Sequences use a free pattern on a matching melodic or drum track, without instrument locks.")
                }
                Section("Clips") {
                    Text("Connect by USB. On LOOM, open CLIPS and select C1–C\(ClipCommand.laneCount) with the black keys. Hold REC and turn knob 4 to choose a recording mode. Tap REC to start or finish a take. For a verse, set knob 4 on SEQ to Verse and place one start. Press Stop to rearm it. Find the originals in Clips → Recordings on this iPhone.")
                }
                Section("Samples") {
                    Text("Record the iPhone mic in More → Samples or open Live Follow and select a Sample track on EDIT or SEQ. Tap Record Sample, stop, trim and listen. Save Sample keeps it on this iPhone.")
                    Text("Stop LOOM and select a melodic track. Tap Send to Active Track to replace its sound immediately. You can unplug and play or sequence the sample without a slot.")
                    Text("LOOM pauses project autosave. Press SAVE or use SAVE TO before changing projects or powering off to keep the sample and your edits. Keep the phone copy: replacing the sample bank can erase this audio.")
                }
                Section("What’s included") {
                    Text("Sketches live on this iPhone. A sketch uses the samples already on LOOM. Changing the sample bank can change how it sounds.")
                }
            }.navigationTitle("Settings and help").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { help = false } }
        }
    }
}
#endif
