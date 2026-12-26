#if os(iOS)
import SwiftUI
import SketchCore

struct SoundBackups: View {
    @ObservedObject var book: Book
    let session: UUID?
    var context: FollowContext? = nil
    @AppStorage("backupSoundEdits") private var enabled = true
    @State private var query = ""
    @State private var deletion: Sketch?

    var body: some View {
        let versions = context.map { book.versions.filter($0.matchesBackup) } ?? book.versions
        let groups = BackupGroup.history(versions, session: session)
        let results = groups.compactMap { group -> (id: BackupGroup.ID, sounds: [BackupGroup.Sound])? in
            let sounds = group.matching(query)
            return sounds.isEmpty ? nil : (group.id, sounds)
        }
        List {
            Section {
                Toggle("Back up sound edits", isOn: $enabled)
            } footer: {
                if let context, let track = context.trackName, let engine = context.engineName {
                    Text("\(track) · \(engine) only. The backup switch applies to all sounds.")
                } else if let session {
                    Text("Edits from session \(session.uuidString.prefix(8)) only. The backup switch applies to all sessions.")
                } else {
                    Text("Open a sound to see how its controls changed. Values are stored knob settings, not scaled units.")
                }
            }
            if groups.isEmpty {
                ContentUnavailableView("No versions yet", systemImage: "clock.arrow.circlepath",
                    description: Text(enabled ? "Connect LOOM and change a melodic sound’s cutoff. Step locks don’t create versions." : "Turn backups on to record direct edits to melodic sounds."))
            } else if results.isEmpty {
                ContentUnavailableView.search(text: query)
            }
            ForEach(results, id: \.id) { group in
                Section(group.id.title) {
                    ForEach(group.sounds) { sound in
                        DisclosureGroup {
                            ForEach(Array(sound.versions.enumerated()), id: \.element.id) { index, version in
                                versionRow(version, changes: sound.changes(at: index))
                            }
                        } label: { soundLabel(sound) }
                    }
                }
            }
        }
        .navigationTitle(session == nil ? "Sound backups" : "Session sounds")
        .searchable(text: $query, prompt: "Sound, engine, track or project")
        .safeAreaInset(edge: .bottom, spacing: 0) { ConnectionBar(book: book, history: true) }
        .alert("Delete this version?", isPresented: presented($deletion), presenting: deletion) { version in
            Button("Delete", role: .destructive) { book.delete(version) }
            Button("Cancel", role: .cancel) { }
        } message: { version in
            Text("Remove “\(version.title)” from \(version.captured.formatted(date: .abbreviated, time: .standard))? Other versions and saved presets won’t change.")
        }
    }

    private func soundLabel(_ sound: BackupGroup.Sound) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(sound.id.name).font(.headline)
            Text("Track \(sound.id.track) · \(sound.engineName) · \(sound.versions.count) \(sound.versions.count == 1 ? "version" : "versions")")
                .font(.subheadline).foregroundStyle(.secondary)
            if let latest = sound.versions.first {
                Text(latest.captured, style: .relative).font(.caption).foregroundStyle(.secondary)
                    .accessibilityLabel("Last backup \(latest.captured.formatted(date: .abbreviated, time: .standard))")
            }
        }
        .accessibilityElement(children: .combine)
        .padding(.vertical, 3)
    }

    private func versionRow(_ item: Sketch, changes: [SoundChange]?) -> some View {
        HStack(alignment: .top, spacing: 4) {
            VStack(alignment: .leading, spacing: 5) {
                Text(item.captured.formatted(date: .abbreviated, time: .standard))
                    .font(.subheadline.weight(.medium)).monospacedDigit()
                if let changes, let first = changes.first {
                    if changes.count == 1 {
                        change(first)
                    } else {
                        DisclosureGroup {
                            ForEach(changes.indices, id: \.self) { index in change(changes[index]) }
                        } label: {
                            Text("\(first.parameter) + \(changes.count - 1) more").font(.subheadline)
                        }
                    }
                } else {
                    Text(changes == nil ? "First backup this session" : "Same settings as previous backup")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
            Menu {
                Button("Send to LOOM", systemImage: "arrow.up.circle") { book.recall(item) }
                    .disabled(!book.connected || book.busy)
                Button("Save to Presets", systemImage: "square.and.arrow.down") { book.keep(item) }
                Button("Delete version", systemImage: "trash", role: .destructive) { deletion = item }
                    .disabled(book.busy)
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
            }.accessibilityLabel("Actions for \(item.title) at \(item.captured.formatted(date: .abbreviated, time: .standard))")
        }
    }

    private func change(_ value: SoundChange) -> some View {
        Text("\(value.parameter)  \(value.before) → \(value.after)")
            .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
            .accessibilityLabel("\(value.parameter) from \(value.before) to \(value.after)")
    }
}
#endif
