#if os(iOS)
import SwiftUI
import SketchCore

@MainActor struct LoomConnectionStatus {
    let book: Book

    var text: String {
        book.portError ?? (book.connected
            ? (book.bluetooth ? "LOOM-8 · Bluetooth MIDI" : "LOOM-8 · USB MIDI")
            : "LOOM-8 offline")
    }

    var symbol: String {
        if book.portError != nil { return "exclamationmark.triangle" }
        if !book.connected { return "circle.slash" }
        return book.bluetooth ? "antenna.radiowaves.left.and.right" : "cable.connector"
    }
}

/// Automatic sound receipts belong in history. They should never replace the
/// time of the last playable project copy, or obscure a manual transfer.
struct ConnectionBar: View {
    @ObservedObject var book: Book
    var history = false
    var inlinePresetProgress = false
    var activityOnly = false
    @AppStorage("autosavePlayedProjects") private var autosave = true
    @AppStorage("backupSoundEdits") private var backupSounds = true

    var body: some View {
        if !activityOnly || hasActivity {
            VStack(alignment: .leading, spacing: 5) {
                if !activityOnly {
                    if !history || !hasActivity || book.portError != nil { device }
                    if !history {
                        Toggle("Autosave played projects", isOn: $autosave)
                        if let take = book.lastAutosave {
                            ViewThatFits(in: .horizontal) {
                                HStack { saved(take).fixedSize(); Spacer(); keep(take).fixedSize() }
                                VStack(alignment: .leading) { saved(take); keep(take) }
                            }
                        }
                    }
                }
                feedback
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20).padding(.vertical, history ? 6 : 10).background(.bar)
        }
    }

    private var hasActivity: Bool {
        switch book.status {
        case .requesting, .confirming, .receiving, .sending, .failed: true
        default: book.backupProgress?.needsAttention == true || book.notice != nil
        }
    }

    private var device: some View {
        let status = LoomConnectionStatus(book: book)
        return Label(status.text, systemImage: status.symbol)
            .font(history ? .subheadline : .headline)
            .foregroundStyle(book.connected && !history ? Color.accentColor : .secondary)
    }

    private func saved(_ item: Sketch) -> some View {
        Text("Last autosave · \(item.time)").monospacedDigit()
    }

    private func keep(_ item: Sketch) -> some View {
        let kept = book.alreadyKept(item)
        return Button { book.keep(item) } label: {
            Label(kept ? "Kept" : "Keep Take", systemImage: kept ? "checkmark" : "square.on.square")
                .fontWeight(.semibold).frame(minHeight: 44).contentShape(Rectangle())
        }
        .disabled(kept)
        .accessibilityHint("Copy the autosave from \(item.time) to Projects. Does not read LOOM again.")
    }

    private func guidance(_ failure: SketchError) -> String {
        switch (failure, book.destination) {
        case (.full, .sample): "Try a shorter cut or change an unsaved sample to another sound to free up space."
        case (.full, .sequence): "Select a track with a free pattern on LOOM."
        case (.target, .preset): "Select a melodic track on LOOM and try again."
        case (.target, .sequence): "Select a matching drum or melodic track on LOOM and keep it selected."
        case (.target, .sample): "Select a melodic track on LOOM and keep it selected while sending. To import, check the sample bank."
        case (.incompatible, .sample): "Update the FM-1 firmware in Settings and help, then retry with a compatible sample bank."
        case (.declined, _): "Canceled on LOOM."
        default: failure.localizedDescription
        }
    }

    @ViewBuilder private var feedback: some View {
        let showInline = inlinePresetProgress && book.sendingFollowPreset != nil
        switch book.status {
        case .requesting where showInline, .receiving where showInline, .sending where showInline:
            Label("Sending sound…", systemImage: "arrow.up.circle")
        case .requesting: Text("Waiting for LOOM…")
        case .confirming:
            Text("Press SEL on LOOM to \(book.destination.confirmation), or HOME to cancel.")
                .fontWeight(.medium)
        case .receiving: ProgressView("Reading from LOOM…", value: book.progress)
        case .sending: ProgressView("Sending to LOOM…", value: book.progress)
        case .failed(let failure):
            HStack {
                Label(guidance(failure), systemImage: failure == .declined ? "xmark.circle" : "exclamationmark.triangle")
                Spacer(minLength: 0)
                Button(action: book.dismissFailure) {
                    Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                }.accessibilityLabel("Dismiss message")
            }
        default:
            if let state = book.backupProgress, state.needsAttention {
                HStack {
                    BackupStatus(state: state, wireless: book.bluetooth)
                    if state.canRetry {
                        Spacer(minLength: 0)
                        Button(action: book.backUpNow) {
                            Text("Retry").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        }.disabled(!book.canBackUp)
                    }
                }
            } else if let notice = book.notice {
                Label(notice, systemImage: "checkmark.circle")
            } else if !book.connected {
                if !inlinePresetProgress {
                    Text("Use USB or pair in Bluetooth MIDI to save or send items.").foregroundStyle(.secondary)
                }
            } else if book.editingSound && !inlinePresetProgress {
                Label("Edit saved · Grouping changes…", systemImage: "clock.arrow.circlepath")
            } else if history {
                if !backupSounds { Text("Sound backups are off.").foregroundStyle(.secondary) }
            } else if let state = book.backupProgress {
                BackupStatus(state: state, wireless: book.bluetooth)
            } else if book.lastAutosave == nil {
                Text(autosave ? "Play to start autosaving, or stop and tap +." : "Stop playback and tap + to save from LOOM.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private extension BackupProgress {
    var canRetry: Bool {
        switch self {
        case .failed, .samplesIncomplete: true
        default: false
        }
    }
    var needsAttention: Bool {
        if case .complete = self { return false }
        return true
    }
}

struct BackupStatus: View {
    let state: BackupProgress
    let wireless: Bool
    var body: some View {
        switch state {
        case .savedSlots: Text("Checking saved projects and sounds…")
        case .samples(let percent): ProgressView("Checking samples…", value: Double(percent), total: 100)
        case .working: Text("Checking working project…")
        case .waiting: Text("Stop playback and close menus to finish the working project backup.")
        case .samplesIncomplete:
            Label("Working project backed up. Couldn’t finish samples.", systemImage: "exclamationmark.triangle")
        case .failed(let error): Label("Backup incomplete. \(error.localizedDescription)", systemImage: "exclamationmark.triangle")
        case .complete(let added, let unsupported):
            if wireless {
                Label("Working project backed up · USB for saved slots", systemImage: "checkmark.circle")
            } else if unsupported > 0 {
                Label("Added \(added) · \(unsupported) older formats saved only in the archive.", systemImage: "exclamationmark.triangle")
            } else {
                Label(added == 0 ? "Backup checked · Nothing new" : "Backup complete · \(added) added", systemImage: "checkmark.circle")
            }
        }
    }
}
#endif
