#if os(iOS)
import SketchCore
import SwiftUI

struct FirmwareUpdateSection: View {
    @ObservedObject var updates: FirmwareUpdates
    let sketchBusy: Bool
    @State private var confirmation: FirmwareBuild?

    var body: some View {
        Section {
            if let activity = updates.activity {
                ProgressView(activity)
            } else {
                // The saved resume package can be older than the latest server build.
                if let build = updates.candidate ?? updates.selected ?? updates.latest {
                    FirmwareBuildSummary(build: build, installed: updates.installed, latest: updates.latest)
                }
                LabeledContent("FM‑1") {
                    Text(deviceStatus).multilineTextAlignment(.trailing)
                }
                NavigationLink {
                    FirmwareFeedEditor(updates: updates)
                } label: {
                    LabeledContent("Firmware feed", value: updates.feed?.host() ?? "Off")
                }
                if let status = updates.feedStatus {
                    Text(status).font(.footnote).foregroundStyle(.secondary)
                }
                if updates.port != .loader, !updates.builds.isEmpty {
                    NavigationLink {
                        FirmwareBuildList(updates: updates)
                    } label: {
                        LabeledContent("Choose a build", value: "\(updates.builds.count)")
                    }
                }
                if updates.selected != nil {
                    Button("Use Latest Build", systemImage: "arrow.uturn.backward") { updates.select(nil) }
                }
                Button("Check for Update", systemImage: "arrow.clockwise") { updates.check(manual: true) }
                    .disabled(updates.checkInProgress || updates.feed == nil)
                if let build = updates.candidate {
                    Button(installAction(build), systemImage: "arrow.down.circle") { confirmation = build }
                        .disabled(sketchBusy)
                } else if let build = updates.target {
                    // Keep the install action visible for every feed; say why it can't run yet.
                    Button("Install \(build.title)", systemImage: "arrow.down.circle") {}
                        .disabled(true)
                    Text(unavailableReason(build)).font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let result = updates.result { Text(result).font(.footnote) }
        } header: {
            Text(resuming ? "Saved update" : updates.selected != nil ? "Chosen firmware" : "Latest firmware")
        } footer: {
            Text("Sketchbook checks the firmware feed for builds while open. Choose a build to install an earlier or specific one. Installation requires a USB data cable to the FM‑1 and your confirmation.")
        }
        .alert(alertTitle, isPresented: presented($confirmation), presenting: confirmation) { build in
            Button(installAction(build)) { updates.install(build) }
            Button("Cancel", role: .cancel) {}
        } message: { build in
            Text(alertMessage(build))
        }
    }

    private var resuming: Bool { updates.port == .loader && updates.candidate != nil }

    private func older(_ build: FirmwareBuild) -> Bool {
        !resuming && updates.installed.map { build.isOlder(than: $0) } == true
    }

    private func installAction(_ build: FirmwareBuild) -> String {
        resuming ? "Resume Update" : older(build) ? "Install Older Build" : "Install \(build.title)"
    }

    private var alertTitle: String {
        confirmation.map(older) == true ? "Install an older FM‑1 build?" : "Update FM‑1 firmware?"
    }

    private func alertMessage(_ build: FirmwareBuild) -> String {
        var text = "\(build.formattedBuildTime())\nFM‑1 Firmware · \(build.title)"
        if let notes = build.notes { text += "\n\n\(notes.prefix(600))" }
        if let installed = updates.installed, build.changesLine(from: installed) {
            text += build.isPrivate
                ? "\n\nThis replaces a public LOOM release with a private build."
                : "\n\nThis replaces your private build with a release from another feed. Features that need the private firmware may stop working, and projects saved by it may not open. Back up first."
        }
        if older(build) {
            text += "\n\nThis is older than the installed build. Back up first: projects saved by newer firmware may not open or may lose settings."
        }
        return text + "\n\nStop playback and save any edits first. Use stable power, leave USB connected, and keep Sketchbook open until the build is verified."
    }

    private func unavailableReason(_ build: FirmwareBuild) -> String {
        guard let installed = updates.installed, updates.port == .loom else {
            return "Connect the FM‑1 with a USB data cable to install."
        }
        return installed == build.identity ? "This build is already installed." : "The FM‑1 didn’t report a standard LOOM‑8 build."
    }

    private var deviceStatus: String {
        if updates.port == .loader {
            return updates.candidate == nil ? "Update mode · no matching saved package" : "Ready to resume on the same FM‑1"
        }
        if let installed = updates.installed {
            if let build = updates.builds.first(where: { $0.identity == installed }) { return build.title }
            return FirmwareBuild.title(identity: installed) ?? installed
        }
        return updates.port == .loom ? "Waiting for standard LOOM‑8 identity" : "Connect one FM‑1 over USB"
    }
}

private struct FirmwareBuildSummary: View {
    let build: FirmwareBuild
    let installed: String?
    let latest: FirmwareBuild?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(build.formattedBuildTime()).font(.headline)
            HStack(spacing: 6) {
                Text("FM‑1 Firmware · \(build.title)")
                FirmwareBuildBadges(build: build, installed: installed, latest: latest)
            }
            .font(.subheadline).foregroundStyle(.secondary)
            if let notes = build.notes {
                Text(notes).font(.footnote).lineLimit(6)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

private struct FirmwareBuildBadges: View {
    let build: FirmwareBuild
    let installed: String?
    let latest: FirmwareBuild?

    var body: some View {
        if installed == build.identity { badge("Installed", .green) }
        if latest?.sequence == build.sequence { badge("Latest", .blue) }
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text).font(.caption2.weight(.semibold)).foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(color.opacity(0.15), in: Capsule())
    }
}

/// Where builds come from: any HTTPS folder with latest.json, builds.json and the packages,
/// such as a GitHub branch, or a GitHub repository's releases (upstream LOOM's, for example).
/// Packages are installed only when their SHA-256 matches the feed.
struct FirmwareFeedEditor: View {
    @ObservedObject var updates: FirmwareUpdates
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var invalid = false

    var body: some View {
        Form {
            Section {
                TextField("https://github.com/OWNER/REPO/tree/master/feed", text: $text, axis: .vertical)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onSubmit(save)
                if invalid {
                    Text("Use a GitHub repository, or an HTTPS folder that contains latest.json.")
                        .font(.footnote).foregroundStyle(.red)
                }
                if let feed = updates.feed {
                    LabeledContent("Checking", value: feed.absoluteString)
                        .font(.footnote).lineLimit(3).truncationMode(.middle)
                }
            } footer: {
                Text("Paste a GitHub repository to follow its releases, such as LOOM CLIPS (with CLIPS and the phone link) or upstream LOOM (without them), or a folder that holds latest.json, builds.json and the .fwsc packages. Sketchbook installs only packages whose SHA‑256 matches the feed, and only after you confirm. Leave it empty to turn checks off.")
            }
            Section {
                Button("Save", action: save).disabled(updates.busy)
                Button("Follow LOOM CLIPS Releases") {
                    text = FirmwareFeedLocation.clipsLOOM
                    save()
                }.disabled(updates.busy)
                Button("Follow Upstream LOOM Releases") {
                    text = FirmwareFeedLocation.upstreamLOOM
                    save()
                }.disabled(updates.busy)
                if FirmwareUpdates.bundledFeed != nil, !updates.feedIsDefault {
                    Button("Use Built‑in Feed") { updates.setFeed(nil); dismiss() }.disabled(updates.busy)
                }
            }
        }
        .navigationTitle("Firmware Feed")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { text = updates.feed?.absoluteString ?? "" }
    }

    private func save() {
        invalid = !updates.setFeed(text)
        if !invalid { dismiss() }
    }
}

/// Every build still on the server, newest first. Tapping one makes it the install target.
struct FirmwareBuildList: View {
    @ObservedObject var updates: FirmwareUpdates
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                ForEach(updates.builds, id: \.sequence) { build in
                    Button {
                        updates.select(build)
                        dismiss()
                    } label: {
                        HStack(alignment: .top) {
                            row(build)
                            Spacer(minLength: 8)
                            if build == (updates.selected ?? updates.latest) {
                                Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityLabel("Chosen")
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                    .disabled(updates.busy)
                }
            } footer: {
                Text("Choosing a build doesn’t install it. Install from Settings with the FM‑1 connected over USB. Older builds may not open projects saved by newer firmware.")
            }
        }
        .navigationTitle("FM‑1 Builds")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await updates.refresh() }
    }

    private func row(_ build: FirmwareBuild) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(build.title).font(.headline)
                FirmwareBuildBadges(build: build, installed: updates.installed, latest: updates.latest)
            }
            Text(build.formattedBuildTime()).font(.subheadline).foregroundStyle(.secondary)
            if let notes = build.notes {
                Text(notes).font(.footnote).lineLimit(4)
            }
            if let source = build.source {
                Text(source).font(.caption.monospaced()).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
#endif
