#if os(iOS)
import SwiftUI
import SketchCore

@MainActor final class Book: ObservableObject {
    private let library = Library(folder: URL.applicationSupportDirectory.appending(path: "Sketches"))
    private let midi = MIDI()
    let songStore = SongRecordings(directory: URL.applicationSupportDirectory.appending(path: "LOOM Recordings"))
    @Published private(set) var recordings = [SongRecording]()
    @Published var recordingSong = false
    var recordingAudio: USBClips? { opened && !firmware.busy ? midi.sampleAudio : nil }
    var loadedSong: Int? {
        guard connected, case .following(let context) = followStatus else { return nil }
        return context.projectSlots?.loadedSong
    }
    func readRecordings() {
        do { recordings = try songStore.read() }
        catch { self.error = "Couldn’t read project recordings. \(error.localizedDescription)" }
    }

    // Notes belong to the song ID, like its name and recordings.
    private let noteStore = SongNotes(file: URL.applicationSupportDirectory.appending(path: "LOOM Notes/Song Notes.json"))
    @Published private(set) var songNotes = [Int: String]()
    func notes(for song: Int) -> String { songNotes[song] ?? "" }
    func readNotes() {
        do { songNotes = try noteStore.read() }
        catch {
            noteStore.quarantine()
            self.error = "Couldn’t read your song notes. The damaged file was kept aside in the app’s LOOM Notes folder."
        }
    }
    func setNotes(_ text: String, for song: Int) {
        var updated = songNotes
        updated[song] = SongNotes.hasText(text) ? text : nil
        guard updated != songNotes else { return }
        do { try noteStore.write(updated); songNotes = updated }
        catch { self.error = "Couldn’t save your song notes. Check iPhone storage." }
    }
    /// Every song's decoded composition and notes, built when shared or copied for an AI assistant.
    func songExportFile() -> SongExportFile {
        let (sketches, recordings, notes) = (sketches, recordings, songNotes)
        var titles = [Int: String]()
        for song in Set(sketches.compactMap(\.embeddedSongID)).union(recordings.map(\.song)).union(notes.keys) {
            titles[song] = songTitle(song)
        }
        return SongExportFile {
            SongExport.markdown(SongExport.entries(sketches: sketches, recordings: recordings, notes: notes,
                                                   title: { titles[$0] ?? String(format: "Song #%07X", $0) }))
        }
    }
    var songExportCount: Int {
        Set(sketches.filter { $0.kind == .project }.compactMap(\.embeddedSongID))
            .union(recordings.map(\.song)).union(songNotes.keys).count
    }
    func songTitle(_ id: Int) -> String { songName(id) ?? String(format: "Song #%07X", id) }
    var clipMonitor: ClipMonitor { midi.clipMonitor }
    func updateVocalMonitor() { midi.updateVocalMonitor() }
    func calibrateClips() {
        guard opened, !firmware.busy, !speaker.playing, !speaker.starting else {
            clipMonitor.calibrationNote = "Finish the update or turn off iPhone speaker mode first."
            return
        }
        midi.sampleAudio.calibrate()
    }
    func cancelCalibration() {
        if clipMonitor.calibrating { midi.sampleAudio.cancelCalibration() }
    }
    func resetCalibration() { midi.sampleAudio.resetCalibration() }
    var sampler: LiveSampler { midi.sampler }
    var speaker: SpeakerMonitor { midi.speaker }
    var reference: ReferenceDeck { midi.reference }
    var canStartSpeaker: Bool {
        opened && connected && !bluetooth && !firmware.busy && !sampler.capturing &&
            clipMonitor.capturing == nil && !clipMonitor.vocalMonitorEnabled && !clipMonitor.calibrating
    }
    func startSpeaker() {
        guard canStartSpeaker else { return }
        reference.stop()
        midi.stopSampleAudio()
        midi.speaker.start()
    }
    var listening: Listening { midi.listening }
    func listen(note: Int, loop: Bool = false, moving: Bool = false, render: @escaping @Sendable () throws -> Data) {
        guard opened, !firmware.busy else { return }
        midi.sampleAudio.listen(note: note, sampleID: nil, loop: loop, moving: moving, render: render)
    }
    func previewPreset(_ preset: Sketch, phrase: PresetPhrase?, owner: UUID, loop: Bool) {
        guard opened, !firmware.busy, !sampler.capturing, clipMonitor.capturing == nil,
              !clipMonitor.calibrating else { return }
        if listening.holdID != nil { stopListening() }
        midi.sampleAudio.listen(note: 60, sampleID: nil, holdID: owner, loop: loop, moving: false) {
            if let phrase { return try ListeningPCM.note(phrase.render(preset, base: 60)) }
            return try ListeningPCM.note(PresetAudition.render(preset, note: 60))
        }
    }
    private var sequenceRead: (sequence: Sketch, owner: UUID, loop: Bool)?
    private var sequenceOwner: UUID?

    func previewSequence(_ sequence: Sketch, in context: FollowContext?, owner: UUID, loop: Bool) {
        guard sequence.kind == .sequence, opened, !firmware.busy,
              !sampler.capturing, clipMonitor.capturing == nil, !clipMonitor.calibrating else { return }
        stopListening()
        let kit = sequence.isDrumSequence
        listening.beginHold(owner, message: kit ? "Reading current kit…" : "Reading current sound…")
        guard canSendSound else {
            listening.fail(connected ? "Wait for the transfer to finish." :
                           kit ? "Connect LOOM and select a drum track." : "Connect LOOM and select a melodic track.")
            return
        }
        sequenceOwner = owner
        sequenceRead = (sequence, owner, loop)
        transfer.requestPreviewSound(in: context, kit: kit)
        refresh()
    }

    func stopListening() {
        midi.stopListening()
        sequenceOwner = nil
        if sequenceRead != nil {
            sequenceRead = nil
            transfer.cancelPreviewSound()
            refresh()
        }
    }
    func toggleSamplePlayback(_ sample: Sketch) {
        guard opened, !firmware.busy, !sampler.capturing, clipMonitor.capturing == nil else { return }
        let wasPlaying = listening.sampleID == sample.id && listening.note != nil
        midi.sampleAudio.stopAudition()
        if !wasPlaying {
            midi.sampleAudio.listen(note: 60, sampleID: sample.id, loop: false, moving: false) {
                try sample.sampleAudition()
            }
        }
    }
    func recordSample() {
        guard opened, !firmware.busy else { return }
        midi.sampleAudio.recordSample()
    }
    func finishSample() { midi.sampleAudio.stopSample() }
    func auditionSample() { midi.sampleAudio.audition() }
    func stopSampleAudio() { midi.stopSampleAudio() }
    func saveMicSample() {
        midi.stopSampleAudio()
        sampler.save { [self] item in
            try store(item)
            announce("Saved to More → Samples.")
        }
    }
    let firmware = FirmwareUpdates()
    private var opened = false
    private lazy var transfer = Transfer(persist: { [unowned self] item in
        try self.store(item)
    }, send: midi.send)
    private var timeout: Task<Void, Never>?
    private var soundTimer: Task<Void, Never>?
    private var edits = SoundDebounce()
    private var retryAfter: TimeInterval = 0
    @Published private(set) var followStatus: FollowStatus = .connecting
    @Published private(set) var sendingFollowPreset: UUID?
    @Published private var soundHistoryRevision = 0
    @Published private(set) var editingSound = false
    @Published private(set) var backupProgress: BackupProgress?
    var archiveURL: URL? {
        FileManager.default.fileExists(atPath: library.archiveURL.path) ? library.archiveURL : nil
    }
    var canBackUp: Bool {
        // Only confirmed Sketchbook peers get the wireless working-copy pull.
        // A saved-slot archive, sample scan or firmware probe needs an actual USB port.
        guard connected, !firmware.busy, !busy, sampling == nil else { return false }
        return bluetooth ? transfer.bluetooth : firmware.port == .loom && !transfer.bluetooth
    }
    @Published private(set) var sketches: [Sketch] = []
    @Published private(set) var versions: [Sketch] = []
    private var target: Kind = .project
    private var noticeTask: Task<Void, Never>?
    @Published private(set) var notice: String?
    @Published private var rollingID: UUID?
    var lastAutosave: Sketch? {
        guard let rollingID else { return nil }
        return sketches.first { $0.id == rollingID }
    }
    func alreadyKept(_ sketch: Sketch) -> Bool { sketches.contains { $0.keeps(sketch) } }
    var destination: Kind { target }
    @Published private(set) var connected = false
    @Published private(set) var bluetooth = false
    @Published private(set) var unreadable = 0
    @Published private(set) var status: Transfer.Status = .idle
    @Published private(set) var progress: Double = 0
    @Published private(set) var portError: String?
    @Published var error: String?
    @Published var sampling: SampleImport?
    @Published private(set) var busy = false
    @Published private(set) var slotSave: SlotSave?
    @Published private(set) var slotSaveMessage: String?
    private var slotSaveStep: SlotSave.Step?
    private var slotSaveName = ""
    private var slotSaveCopy: UUID?
    private var slotSaveUnloaded = false
    private var slotSaveBaseline = Set<UUID>()
    private var slotSaveReadout = 0
    private var lastNamedSong: Int?

    // Names belong to songs, not slots or mutable autosave filenames. Keep the
    // phone's preferred name even if a particular take is removed.
    @Published private var songNames = UserDefaults.standard.dictionary(forKey: "songNames") as? [String: String] ?? [:]

    func songName(_ song: Int) -> String? { songNames[String(song)] }

    private func remember(_ name: String, for song: Int) {
        guard !name.isEmpty, songName(song) != name else { return }
        songNames[String(song)] = name
        UserDefaults.standard.set(songNames, forKey: "songNames")
    }

    func projectTitle(_ item: Sketch) -> String {
        item.songID.flatMap(songName) ?? item.title
    }

    func nameCurrent(_ name: String, in context: FollowContext) {
        guard canSendSound, case .following(let current) = followStatus,
              current.projectGeneration == context.projectGeneration,
              let slots = context.projectSlots, slots.supportsLibrary,
              current.projectSlots == slots, !name.isEmpty else {
            error = "Check the current project on LOOM and try again."
            return
        }
        if let song = slots.loadedSong {
            remember(name, for: song)
            return
        }
        target = .project
        transfer.identifyProject(newSongID(slots), name: name, in: context)
        refresh()
    }

    func unloadSlot(_ slot: Int, in context: FollowContext) {
        guard canSendSound else { return }
        target = .project
        transfer.unloadSlot(slot, in: context)
        refresh()
    }

    func install(_ item: Sketch, in slot: Int, context: FollowContext) {
        guard canSendSound, sketches.contains(item), let id = item.songID else {
            error = "This copy changed. Check the latest take before sending."
            return
        }
        if songName(id) == nil { remember(item.name, for: id) }
        target = .project
        transfer.installProject(item, in: slot, context: context)
        refresh()
    }

    func open() {
        guard !opened else { return }
        opened = true
        firmware.send = midi.sendUSB
        firmware.rescan = midi.scan
        midi.report = { [weak self] in self?.firmware.recordScan($0) }
        midi.clipError = { [weak self] in self?.error = $0 }
        midi.updating = { [weak self] in self?.firmware.busy == true }
        midi.transferring = { [weak self] in self?.transfer.busy == true }
        midi.hasSavedUpdate = { [weak self] in self?.firmware.hasSavedUpdate == true }
        firmware.connectionChanged = { [weak self] in
            guard let self, !bluetooth else { return }
            connected = firmware.canUseSketches
        }
        firmware.sketchIdle = { [weak self] in
            guard let self else { return false }
            return !transfer.busy && sampling == nil && !sampler.capturing && !recordingSong
        }
        firmware.pauseSketches = { [weak self] in
            self?.cancelCalibration()
            self?.reference.unload()
            self?.speaker.stop()
            self?.transfer.stopPolling()
        }
        midi.changed = { [weak self] message, port, bluetooth in
            guard let self else { return }
            firmware.bind(port)
            self.bluetooth = bluetooth
            transfer.bluetooth = bluetooth
            connected = firmware.canUseSketches || bluetooth
            portError = message
            if !connected {
                if let sequenceOwner, listening.holdID == sequenceOwner { stopListening() }
                publishSounds(flush: true)
                rollingID = nil
                transfer.disconnect()
                if slotSave != nil { finishSlotSave(stoppedMessage("LOOM disconnected."), failed: true) }
                refresh()
            }
        }
        midi.received = { [weak self] bytes in
            guard let self else { return }
            let flashing = firmware.busy
            if !bluetooth { firmware.receive(bytes) }
            if !flashing, connected, transfer.receive(bytes) { refresh() }
        }
        do {
            let contents = try library.read()
            sketches = contents.sketches.filter { $0.backup == nil }
            versions = contents.sketches.filter { $0.backup != nil }
            unreadable = contents.unreadable
        }
        catch { self.error = "Couldn’t open the library. \(error.localizedDescription)" }
        readRecordings()
        readNotes()
        // Load any saved update before MIDI can initiate a connection backup.
        firmware.open()
        midi.start()
    }

    func setBluetoothPickerOpen(_ open: Bool) { midi.setBluetoothPickerOpen(open) }

    func close() {
        opened = false
        firmware.close()
        midi.stop()
    }

    // Own the cable for one operation at a time. A busy working project
    // defers only that last read; don't starve live polls during playback.
    func checkConnection(automatic: Bool) -> Bool {
        // Complete a deferred USB handoff before starting another background transfer.
        if midi.recheckPreferredLink() { return true }
        guard canBackUp else { return false }
        if automatic && backupProgress == nil {
            backUpNow()
        } else if backupProgress == .waiting && ProcessInfo.processInfo.systemUptime >= retryAfter {
            retryAfter = ProcessInfo.processInfo.systemUptime + 2
            transfer.retryWorkingProject()
            refresh()
        } else { return false }
        return true
    }

    func backUpNow() {
        guard canBackUp else { return }
        notice = nil
        status = .idle
        transfer.backUpConnection(in: library, current: { [unowned self] in sketches })
        refresh()
    }

    func poll(sounds: Bool) {
        guard connected, !busy, !firmware.busy, sampling == nil else { return }
        if sounds { transfer.pollSounds() } else { transfer.poll() }
        if case .failed = transfer.status { refresh() }
    }
    func stopPolling() { transfer.stopPolling() }

    func pollFollow() {
        guard connected else { return }
        transfer.pollFollow(canSend: !firmware.busy && sampling == nil)
        refreshFollow()
        advanceSlotSave()
    }

    func stopFollowing() {
        transfer.stopFollowing()
        refreshFollow()
    }

    private func refreshFollow() {
        if followStatus != transfer.followStatus { followStatus = transfer.followStatus }
        if soundHistoryRevision != transfer.soundHistoryRevision { soundHistoryRevision = transfer.soundHistoryRevision }
    }

    var canSendSound: Bool { connected && !busy && !firmware.busy && sampling == nil }

    func recentSound(_ step: SoundStep, in context: FollowContext) -> String? {
        transfer.recentSound(step, in: context)
    }

    func sendFollowPreset(_ preset: Sketch, in context: FollowContext) {
        guard canSendSound else { return }
        sendingFollowPreset = preset.id
        if context.supportsInstantPresets {
            target = .preset
            transfer.auditionPreset(preset, in: context)
            refresh()
        } else {
            recall(preset)
        }
    }

    func stepSound(_ step: SoundStep, in context: FollowContext) {
        guard canSendSound else { return }
        target = .preset
        transfer.stepSound(step, in: context)
        refresh()
    }

    func openSlot(_ slot: Int, in context: FollowContext) {
        guard canSendSound else { return }
        target = .project
        transfer.openSlot(slot, in: context)
        refresh()
    }

    func openNewProject(in context: FollowContext) {
        guard canSendSound else { return }
        target = .project
        transfer.openNewProject(in: context)
        refresh()
    }

    func capture(_ kind: Kind) {
        guard connected, !busy, !firmware.busy else { return }
        target = kind
        transfer.capture(kind)
        refresh()
    }

    func recall(_ sketch: Sketch) {
        guard connected, !busy, !firmware.busy else { return }
        target = sketch.kind
        transfer.recall(sketch)
        refresh()
    }

    func dismissFailure() {
        if case .failed = status { status = .idle }
    }

    private func refresh() {
        refreshFollow()
        timeout?.cancel()
        timeout = nil
        // Keep the last project receipt visible while the two automatic feeds
        // run. Don't make every MIDI chunk invalidate the entire library.
        if busy != transfer.busy { busy = transfer.busy }
        if !busy, sendingFollowPreset != nil { sendingFollowPreset = nil }
        if backupProgress != transfer.backupProgress && !(backupProgress == .waiting && transfer.backupProgress == .working) {
            backupProgress = transfer.backupProgress
            if backupProgress == .waiting { retryAfter = ProcessInfo.processInfo.systemUptime + 2 }
        }
        let state = transfer.consumeStatus()
        if let pending = sequenceRead {
            if !busy { sequenceRead = nil }
            if listening.holdID == pending.owner {
                switch state {
                case .previewSound(let sound):
                    midi.sampleAudio.listen(note: 60, sampleID: nil, holdID: pending.owner,
                                            loop: pending.loop, moving: false) {
                        try ListeningPCM.note(PresetAudition.render(sound, sequence: pending.sequence))
                    }
                case .failed(.incompatible) where pending.sequence.isDrumSequence:
                    listening.fail("Update LOOM firmware to preview drum sequences.")
                case .failed(.target):
                    listening.fail(pending.sequence.isDrumSequence ? "Select a drum track on LOOM." : "Select a melodic track on LOOM.")
                case .failed(let failure): listening.fail(failure.localizedDescription)
                default: break
                }
            }
        } else if !slotSaveFinished(state) { updateStatus(state) }
        if let end = transfer.deadline {
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, end - ProcessInfo.processInfo.systemUptime))) }
                catch { return }
                self?.transfer.checkTimeout()
                self?.refresh()
            }
        }
    }

    private func updateStatus(_ state: Transfer.Status) {
        switch state {
        case .selectSamples(let items):
            transfer.stopPolling()
            sampling = SampleImport(bank: items, library: sketches)
            status = .idle
        case .saved(let sketch):
            if !sketch.autosaved && sketch.backup == nil {
                let label = sketch.kind == .project ? "Project saved" : "Saved to \(sketch.kind.title)"
                announce("\(label) at \(sketch.time).")
            }
            status = .idle
        case .openedSlot(let slot):
            rollingID = nil
            status = .idle
            announce("Project \(slot) opened on LOOM.")
        case .openedNewProject:
            rollingID = nil
            status = .idle
            announce("New project opened on LOOM.")
        case .namedProject:
            status = .idle
            announce("Project named. A copy is saved in Projects.")
        case .unloadedSlot(let slot):
            rollingID = nil
            status = .idle
            announce("Backed up on this iPhone. Project \(slot) is now empty.")
        case .installedSlot(let slot):
            rollingID = nil
            status = .idle
            announce("Saved and opened in Project \(slot) on LOOM.")
        case .loaded:
            if target == .project { rollingID = nil }
            status = .idle
            switch target {
            case .project: announce("Project loaded. Use SAVE TO on LOOM to keep it.")
            case .preset: announce("Sound loaded on the selected track.")
            case .sequence: announce("Sequence loaded into a free pattern.")
            case .sample: announce("Sample loaded. Press SAVE on LOOM to keep this project.")
            }
        case .failed(let failure):
            notice = nil
            if failure == .unknownResult { error = failure.localizedDescription }
            status = state
        case .idle:
            break
        default:
            if !transfer.automatic {
                // A full bank is over a thousand packets. Show each phase,
                // but only invalidate the browser once per percentage point.
                let value = transfer.progress
                switch (status, state) {
                case (.receiving, .receiving), (.sending, .sending):
                    if Int(progress * 100) != Int(value * 100) { progress = value }
                default:
                    progress = value
                    status = state
                }
            }
        }
    }

    private func publishSounds(flush: Bool = false) {
        soundTimer?.cancel()
        soundTimer = nil
        let now = ProcessInfo.processInfo.systemUptime
        let ready = edits.ready(at: flush ? .infinity : now)
        if !ready.isEmpty { versions.insert(contentsOf: ready.reversed(), at: 0) }
        editingSound = edits.nextDeadline != nil
        guard let end = edits.nextDeadline else { return }
        soundTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, end - now))) } catch { return }
            self?.publishSounds()
        }
    }

    private func store(_ sketch: Sketch) throws {
        if let backup = sketch.backup {
            try edits.stage(sketch, in: library)
            if backup.session != rollingID { rollingID = nil }
            publishSounds()
            return
        }
        var item = sketches.first(where: { $0.id == sketch.id }).map { sketch.retainingEdits(from: $0) } ?? sketch
        if let song = item.songID {
            if let name = songName(song) { item.name = name }
            try library.saveVerified(item)
            if item.embeddedSongID != nil && songName(song) == nil && item.name != "Working project" {
                remember(item.name, for: song)
            }
        } else { try library.save(item) }
        sketches.removeAll { $0.id == item.id }
        sketches.insert(item, at: 0)
        if item.autosaved { rollingID = item.id }
    }

    private func announce(_ message: String) {
        noticeTask?.cancel()
        notice = message
        UIAccessibility.post(notification: .announcement, argument: message)
        noticeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            self?.notice = nil
        }
    }

    func keep(_ source: Sketch) {
        do {
            if source.autosaved {
                guard !alreadyKept(source) else { return }
                try store(source.keepTake())
                announce("Kept the \(source.time) take in Projects.")
            } else {
                let copy = try source.copyPreset()
                try store(copy)
                announce("Saved \(copy.title) to My Sounds.")
            }
        } catch { self.error = "Couldn’t keep this copy. Check iPhone storage." }
    }

    func importPresets(_ urls: [URL]) {
        var saved = 0, duplicate = 0, failures: [String] = []
        for url in urls {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                let data = try file.read(upToCount: PresetPack.byteLimit) ?? Data()
                let imported = try PresetPack.decode(data, source: url.deletingPathExtension().lastPathComponent)
                let unique = PresetPack.newPresets(imported, comparedTo: sketches)
                duplicate += imported.count - unique.count
                for preset in unique { try store(preset); saved += 1 }
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        let result = "Imported \(saved) · \(duplicate) already on this iPhone."
        announce(result)
        if !failures.isEmpty { error = ([result] + failures).joined(separator: "\n") }
    }

    func saveCatalogPreset(_ preset: CatalogPreset) {
        guard !PresetPack.newPresets([preset.sketch], comparedTo: sketches).isEmpty else {
            announce("Already in My Sounds.")
            return
        }
        do {
            try store(preset.personalCopy())
            announce("Saved \(preset.sketch.title) to My Sounds.")
        } catch { self.error = "Couldn’t save this preset. Check iPhone storage." }
    }

    func saveSamples(_ items: [Sketch]) -> String? {
        var count = 0
        do {
            for item in items { try store(item); count += 1 }
            announce(count == 1 ? "Saved one sample." : "Saved \(count) samples.")
            sampling = nil
            return nil
        } catch {
            // Leave the remaining selections available for a retry.
            sampling = SampleImport(bank: sampling?.entries.map(\.sample) ?? items, library: sketches)
            return "Saved \(count) of \(items.count). Check iPhone storage."
        }
    }

    func rename(_ sketch: Sketch, to name: String) {
        update(sketch, renaming: true) { $0.name = name }
    }

    func update(_ sketch: Sketch, renaming: Bool = false, _ edit: (inout Sketch) -> Void) {
        guard let index = sketches.firstIndex(where: { $0.id == sketch.id }) else { return }
        var revised = sketches[index]
        edit(&revised)
        do {
            try library.save(revised)
            if renaming, let song = revised.songID {
                remember(revised.name, for: song)
            }
            sketches[index] = revised
        } catch { self.error = "Couldn’t save the change. \(error.localizedDescription)" }
    }

    func delete(_ sketch: Sketch) {
        if sketch.autosaved, sketches.first(where: { $0.id == sketch.id })?.captured != sketch.captured {
            error = "This autosave changed. Check the latest copy before deleting it."
            return
        }
        do {
            try library.delete(sketch)
            if sampler.savedID == sketch.id { sampler.reset() }
            if rollingID == sketch.id { rollingID = nil }
            versions.removeAll { $0.id == sketch.id }
            sketches.removeAll { $0.id == sketch.id }
        } catch { self.error = "Couldn’t delete this sketch. \(error.localizedDescription)" }
    }

    // MARK: Save the working project to a slot

    func saveWorkingProject(to slot: Int, name: String, in context: FollowContext) {
        guard canSendSound, slotSave == nil, case .following(let live) = followStatus, live == context,
              let slots = context.projectSlots, let plan = SlotSave(slot: slot, slots: slots) else {
            error = "Check the current project on LOOM and try again."
            return
        }
        if slots.loadedSong == nil && name.isEmpty { error = "Name the project first."; return }
        slotSave = plan
        slotSaveName = name
        slotSaveUnloaded = false
        slotSaveCopy = nil
        slotSaveStep = nil
        slotSaveMessage = "Saving a copy on this iPhone…"
        // The caller's readout is fresh; use it for the first step.
        slotSaveReadout = transfer.followReadouts - 1
        advanceSlotSave()
    }

    func cancelSlotSave() {
        guard slotSave != nil, slotSaveStep == nil else { return }
        finishSlotSave(nil)
    }

    private func finishSlotSave(_ result: String?, failed: Bool = false) {
        slotSave = nil
        slotSaveStep = nil
        slotSaveMessage = nil
        if let result { if failed { error = result } else { announce(result) } }
    }

    /// Start the next step only from a readout that arrived after the last step.
    private func advanceSlotSave() {
        guard let plan = slotSave, slotSaveStep == nil else { return }
        guard connected else { finishSlotSave(stoppedMessage("LOOM disconnected."), failed: true); return }
        guard canSendSound, transfer.followReadouts > slotSaveReadout,
              case .following(let context) = followStatus, let slots = context.projectSlots else { return }
        slotSaveReadout = transfer.followReadouts
        let step = plan.next(slots)
        switch step {
        case .wait:
            slotSaveMessage = "Stop playback and recording on LOOM to continue."
            return
        case .done:
            let title = plan.song.map(songTitle) ?? "The working project"
            finishSlotSave("\(title) is saved in Project \(plan.slot) on LOOM.")
            return
        case .stopped(let reason):
            finishSlotSave(reason, failed: true)
            return
        default: break
        }
        slotSaveStep = step
        target = .project
        switch step {
        case .name:
            slotSaveMessage = "Saving a copy on this iPhone…"
            transfer.identifyProject(newSongID(slots), name: slotSaveName, in: context)
        case .copy:
            slotSaveMessage = "Saving a copy on this iPhone…"
            transfer.capture(.project)
        case .open(let slot):
            slotSaveMessage = "Opening Project \(slot) to back it up…"
            transfer.openSlot(slot, in: context)
        case .unload(let slot):
            slotSaveMessage = "Backing up and emptying Project \(slot)…"
            transfer.unloadSlot(slot, in: context)
        case .install(let slot):
            guard let id = slotSaveCopy, let copy = sketches.first(where: { $0.id == id }) else {
                finishSlotSave(stoppedMessage("The iPhone copy is missing."), failed: true)
                return
            }
            slotSaveBaseline = Set(sketches.map(\.id))
            slotSaveMessage = "Press SEL on LOOM to save into Project \(slot)."
            transfer.installProject(copy, in: slot, context: context)
        default: break
        }
        slotSave = plan
        refresh()
    }

    private func stoppedMessage(_ reason: String) -> String {
        let saved = slotSaveCopy != nil ? " The working project is saved on this iPhone." : ""
        return "Save to Project \(slotSave?.slot ?? 0) stopped. \(reason)\(saved)"
    }

    /// Handle a finished transaction that belongs to the slot move.
    private func slotSaveFinished(_ state: Transfer.Status) -> Bool {
        guard var plan = slotSave, let step = slotSaveStep else { return false }
        guard case .following(let context) = followStatus, let slots = context.projectSlots else {
            if case .failed = state { } else { return false }
            finishSlotSave(stoppedMessage("LOOM stopped responding."), failed: true)
            status = .idle
            return true
        }
        switch (step, state) {
        case (.name, .namedProject):
            guard let copy = sketches.first(where: { !$0.autosaved && $0.embeddedSongID != nil &&
                                                       $0.embeddedSongID == lastNamedSong }) else {
                finishSlotSave(stoppedMessage("The named copy wasn’t found."), failed: true); break
            }
            slotSaveCopy = copy.id
            plan.copied(song: lastNamedSong ?? 0, slots: slots)
        case (.copy, .saved(let copy)) where copy.kind == .project && !copy.autosaved:
            guard let song = copy.embeddedSongID else {
                finishSlotSave(stoppedMessage("The copy has no song ID."), failed: true); break
            }
            slotSaveCopy = copy.id
            plan.copied(song: song, slots: slots)
        case (.open, .openedSlot):
            rollingID = nil
            plan.opened()
        case (.unload, .unloadedSlot):
            rollingID = nil
            slotSaveUnloaded = true
            plan.unloaded()
        case (.install, .installedSlot):
            rollingID = nil
            plan.installed()
            removeInstallReceipts()
        case (_, .failed(let failure)):
            notice = nil
            // LOOM refuses to leave an unslotted project that uses unsaved phone samples.
            let reason = if case .install = step, failure == .busy {
                "The working project uses samples sent from this iPhone that aren’t saved on LOOM. Use SAVE TO on LOOM instead."
            } else { failure.localizedDescription }
            finishSlotSave(stoppedMessage(reason), failed: true)
            status = .idle
            return true
        default:
            return false
        }
        status = .idle
        slotSaveStep = nil
        if slotSave != nil {
            slotSave = plan
            slotSaveMessage = "Checking LOOM…"
            slotSaveReadout = transfer.followReadouts
        }
        return true
    }

    /// Loading backs up the outgoing working project first. That receipt is a
    /// duplicate of the copy being loaded, or the blank project left by
    /// unloading. Remove only those; keep anything else.
    private func removeInstallReceipts() {
        guard let id = slotSaveCopy, let copy = sketches.first(where: { $0.id == id }) else { return }
        for item in sketches where !slotSaveBaseline.contains(item.id) && item.kind == .project && !item.autosaved {
            let duplicate = item.sameProject(as: copy)
            let blank = slotSaveUnloaded && item.embeddedSongID == nil
            if duplicate || blank { delete(item) }
        }
    }

    private func newSongID(_ slots: FollowProjectSlots) -> Int {
        var known = Set(sketches.compactMap(\.songID))
        known.formUnion(recordings.map(\.song))
        known.formUnion(FollowProjectSlots.numbers.compactMap { slots.savedSong(in: $0) })
        var id: Int
        repeat { id = Int.random(in: 1...0x0fffffff) } while known.contains(id) || songName(id) != nil
        lastNamedSong = id
        return id
    }
}
#endif
