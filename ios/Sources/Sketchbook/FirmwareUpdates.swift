#if os(iOS)
import CryptoKit
import Foundation
import SketchCore
import SwiftUI

/// Feeds are read where they are. Only a GitHub release download may move, to
/// GitHub's own HTTPS asset hosts; its SHA-256 still has to match the release.
private final class NoUpdateRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(FirmwareUpdates.releaseRedirect(from: task.originalRequest?.url, to: request.url) ? request : nil)
    }
}

@MainActor final class FirmwareUpdates: ObservableObject {
    /// The build's default feed (Info.plist `LoomFirmwareFeed`); TestFlight builds ship without one.
    static let bundledFeed = Bundle.main.object(forInfoDictionaryKey: FirmwareFeedLocation.infoKey) as? String
    /// Nil turns checks off. Set in Settings → Firmware feed.
    @Published private(set) var feed: URL? = FirmwareFeedLocation.resolve(
        saved: UserDefaults.standard.string(forKey: FirmwareFeedLocation.defaultsKey), bundled: bundledFeed)
    var feedIsDefault: Bool { UserDefaults.standard.string(forKey: FirmwareFeedLocation.defaultsKey) == nil }
    private let pendingURL = URL.applicationSupportDirectory.appending(path: "FM1PendingUpdate.plist")
    private struct Pending: Codable { let build: FirmwareBuild; let package: Data }
    private var pending: Pending?
    private let session = URLSession(configuration: .ephemeral, delegate: NoUpdateRedirects(), delegateQueue: nil)
    private var ticker: Task<Void, Never>?
    private var checking: Task<Void, Never>?
    private var installation: Task<Void, Never>?
    private var engine: FM1Install?
    private var framer = FM1Framer()
    private var discovery = FM1Discovery()
    private var probeAt: Double = 0
    private var passiveProbes = 0
    private var lastScan = ""
    private var tracedPhase: FM1Install.Phase?
    private let trace = UpdateTrace()
    var rescan: (FM1Discovery.Scan) -> Void = { _ in }
    var connectionChanged: () -> Void = {}
    private var generation = 0
    private var foreground = false
    var send: ([UInt8]) throws -> Void = { _ in }
    var sketchIdle: () -> Bool = { false }
    var pauseSketches: () -> Void = {}

    @Published private(set) var latest: FirmwareBuild?
    /// Builds still on the server, newest first. Falls back to `latest` alone.
    @Published private(set) var builds: [FirmwareBuild] = []
    /// A build the user picked from the list instead of the latest one. Not persisted.
    @Published private(set) var selected: FirmwareBuild?
    @Published private(set) var installed: String?
    @Published private(set) var port: FM1Install.Port?
    @Published private(set) var activity: String?
    @Published private(set) var result: String?
    @Published private(set) var feedStatus: String? = "Waiting to check…"
    @Published private(set) var checkInProgress = false

    var busy: Bool { activity != nil }
    var hasSavedUpdate: Bool { pending != nil }
    var canUseSketches: Bool {
        port == .loom && (pending == nil || installed.map(FM1Wire.standard) == true)
    }
    var candidate: FirmwareBuild? {
        if port == .loader, installed == FM1Wire.loaderIdentity { return pending?.build }
        guard port == .loom, let installed, let target, target.canReplace(installed) else { return nil }
        // Any feed's build can replace a different installed one, including a release over a
        // private build after switching feeds. Confirmation names older or cross-line installs.
        return target
    }
    /// The build the install button acts on: the user's choice, else the feed's latest.
    var target: FirmwareBuild? { port == .loader ? nil : selected ?? latest }
    /// Drives the workspace banner: only a newer latest build or an unfinished update.
    var updateAvailable: Bool {
        if port == .loader { return candidate != nil }
        guard port == .loom, let installed, let latest else { return false }
        return latest.isNewer(than: installed)
    }

    func select(_ build: FirmwareBuild?) {
        guard !busy, port != .loader else { return }
        selected = build == latest ? nil : build
        result = nil
    }

    /// Saves a new feed: nil restores the build's default, "" turns checks off.
    /// Returns false for text that isn't an HTTPS folder; nothing changes then.
    @discardableResult func setFeed(_ text: String?) -> Bool {
        let saved: String?
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let url = FirmwareFeedLocation.parse(text) else { return false }
            saved = url.absoluteString
        } else {
            saved = text == nil ? nil : ""
        }
        guard !busy else { return false }
        if let saved { UserDefaults.standard.set(saved, forKey: FirmwareFeedLocation.defaultsKey) }
        else { UserDefaults.standard.removeObject(forKey: FirmwareFeedLocation.defaultsKey) }
        let next = FirmwareFeedLocation.resolve(saved: saved, bundled: Self.bundledFeed)
        checking?.cancel(); checking = nil; checkInProgress = false
        feed = next
        latest = nil; builds = []; selected = nil; result = nil
        feedStatus = next == nil ? Self.noFeed : "Waiting to check…"
        check(manual: true)
        return true
    }

    private static let noFeed = "No firmware feed. Add one under Firmware feed to check for builds."

    func refresh() async {
        check(manual: true)
        await checking?.value
    }

    func open() {
        guard !foreground else { return }
        foreground = true
        pending = (try? Data(contentsOf: pendingURL)).flatMap { try? PropertyListDecoder().decode(Pending.self, from: $0) }
        if let pending { trace.add("opened with saved build \(pending.build.sequence)") }
        lastScan = ""
        passiveProbes = 0
        check()
        ticker = Task { [weak self] in
            var ticks = 0
            while let self, !Task.isCancelled {
                self.tick()
                ticks += 1
                if ticks == 120 { ticks = 0; self.check() }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
    }

    func close() {
        foreground = false
        ticker?.cancel(); ticker = nil
        checking?.cancel(); checking = nil; checkInProgress = false
        installation?.cancel(); installation = nil
        if busy {
            trace.add("interrupted: background")
            result = "Update interrupted. Reopen Sketchbook and reconnect the same FM‑1 to check or resume."
        }
        activity = nil; engine = nil
    }

    func recordScan(_ summary: String) {
        guard summary != lastScan else { return }
        lastScan = summary
        if busy || pending != nil { trace.add(summary) }
    }

    func bind(_ port: FM1Install.Port?) {
        let changed = self.port != nil || port != nil
        generation += 1
        self.port = port
        installed = nil
        framer = FM1Framer()
        discovery.bound(now: now)
        // Give a newly opened CoreMIDI port time to settle, but invalidate the
        // previous endpoint immediately. Never recurse into the scanner here.
        probeAt = now + 0.35
        if changed, busy || pending != nil { trace.add("bind \(port.map { String(describing: $0) } ?? "none")") }
        if engine != nil, port == nil { drive() }
    }

    func check(manual: Bool = false) {
        guard foreground, !busy, checking == nil else { return }
        if manual, sketchIdle() {
            passiveProbes = 0
            if installed == nil { rescan(.reopen) }
        }
        probeAt = 0
        guard let feed else {
            latest = nil; builds = []; selected = nil
            feedStatus = Self.noFeed
            return
        }
        checkInProgress = true
        if manual || latest == nil { feedStatus = "Checking server…" }
        checking = Task { [weak self] in
            guard let self else { return }
            do {
                var list = self.builds
                let latest: FirmwareBuild
                if FirmwareFeedLocation.isReleases(feed) {
                    // One request lists every published release, newest first.
                    var page = URLComponents(url: feed, resolvingAgainstBaseURL: false)!
                    page.queryItems = [URLQueryItem(name: "per_page", value: "30")]
                    list = try GitHubReleases.decode(await self.read(page.url!, max: GitHubReleases.maximumSize))
                    guard let first = list.first else { throw Failure.invalid }
                    latest = first
                } else {
                    let data = try await self.read(feed.appending(path: "latest.json"), max: 4096)
                    latest = try JSONDecoder().decode(FirmwareBuild.self, from: data)
                    guard latest.valid else { throw Failure.invalid }
                    try Task.checkCancellation()
                    // Fetch the list only when it can have changed. A missing or
                    // damaged list never hides the latest build.
                    if manual || list.first != latest {
                        list = (try? FirmwareFeed.decode(await self.read(feed.appending(path: "builds.json"), max: FirmwareFeed.maximumSize))) ?? []
                    }
                }
                try Task.checkCancellation()
                if !list.contains(latest) { list = [latest] + list.filter { $0.sequence != latest.sequence } }
                self.latest = latest
                self.builds = list
                if let selected = self.selected {
                    // Keep a choice only while that exact package is still offered.
                    self.selected = list.first { $0.sequence == selected.sequence && $0.sha256 == selected.sha256 && $0 != latest }
                }
                self.feedStatus = nil
            } catch {
                guard !Task.isCancelled else { return }
                self.latest = nil
                self.feedStatus = "Couldn’t reach \(feed.host() ?? "the firmware feed"). Check the address and your connection, then try again."
            }
            self.checkInProgress = false
            self.checking = nil
        }
    }

    func install(_ build: FirmwareBuild) {
        guard foreground, !busy, candidate == build, sketchIdle() else {
            result = "Finish any sketch transfer and check the connection before updating."
            return
        }
        let resume = port == .loader
        let endpoint = generation
        tracedPhase = nil
        trace.add("\(resume ? "resume" : "install") build \(build.sequence)")
        if !lastScan.isEmpty { trace.add(lastScan) }
        pauseSketches()
        result = nil
        activity = resume ? "Checking saved package…" : "Downloading firmware…"
        installation = Task { [weak self] in
            guard let self else { return }
            do {
                let raw: Data
                if resume, let saved = self.pending, saved.build == build { raw = saved.package }
                else if !resume, let package = build.package.flatMap(URL.init(string:)) {
                    raw = try await self.read(package, max: build.size)
                }
                else if !resume, let feed = self.feed {
                    raw = try await self.read(feed.appending(path: build.sha256 + ".fwsc"), max: build.size)
                }
                else { throw Failure.invalid }
                try Task.checkCancellation()
                guard self.generation == endpoint else { throw Failure.connectionChanged }
                guard build.valid, SHA256.hash(data: raw).map({ String(format: "%02x", $0) }).joined() == build.sha256,
                      let image = FM1Wire.image(raw, for: build) else { throw Failure.invalid }
                if !resume {
                    let saved = Pending(build: build, package: raw)
                    try FileManager.default.createDirectory(at: self.pendingURL.deletingLastPathComponent(),
                                                            withIntermediateDirectories: true)
                    let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
                    try encoder.encode(saved).write(to: self.pendingURL, options: .atomic)
                    self.pending = saved
                }
                self.framer = FM1Framer()
                self.engine = FM1Install(image: image, build: build, resume: resume, now: self.now,
                                         allowOlder: !resume && !(self.installed.map(build.isNewer) ?? false))
                self.probeAt = 0
                self.tick()
            } catch {
                guard !Task.isCancelled else { return }
                self.activity = nil
                self.trace.add("failed before handshake")
                self.result = "Update didn’t start. \(error.localizedDescription)"
            }
            self.installation = nil
        }
    }

    func receive(_ bytes: [UInt8]) {
        for frame in framer.receive(bytes) {
            if engine != nil {
                let before = engine?.writeRequests
                let reply = engine?.receive(frame, now: now)
                transmit(reply)
                if let count = engine?.writeRequests, before != count, count == 1 || count % 256 == 0 {
                    trace.add("loader reads \(count)")
                }
                settle()
            } else if !busy, let port, let id = FM1Wire.identity(frame) {
                let loader = id == FM1Wire.loaderIdentity
                guard loader || FM1Wire.standard(id) else { continue }
                let actual: FM1Install.Port = loader ? .loader : .loom
                guard port == actual || pending != nil else { continue }
                if pending != nil { trace.add(loader ? "loader confirmed" : "standard confirmed") }
                if port != actual { self.port = actual }
                if installed != id { installed = id }
                if pending?.build.identity == id { clearPending() }
                connectionChanged()
            }
        }
    }

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    private func tick() {
        let recover = !busy && pending != nil && installed == nil && sketchIdle()
        if let mode = discovery.scan(phase: engine?.phase, pendingUnidentified: recover, now: now) {
            rescan(mode)
        }
        if engine != nil {
            if port == nil || now >= probeAt { drive() }
        } else if !busy, installed == nil, let port, sketchIdle(), now >= probeAt {
            if port == .probe {
                // Never keep sending discovery queries to an unidentified USB
                // device. A manual check or a new foreground session can retry.
                guard passiveProbes < 4 else { return }
                passiveProbes += 1
            }
            probeAt = now + 2
            let query = discovery.query(port: port, pending: pending != nil)
            do {
                try send(query)
                if pending != nil { trace.add(query == FM1Wire.fullIdentity ? "idle: full query" : "idle: plain query") }
            } catch {
                if pending != nil { trace.add("idle: send error") }
            }
        }
    }

    private func drive() {
        let reply = engine?.tick(port: port, now: now)
        transmit(reply)
        settle()
    }

    private func transmit(_ packet: [UInt8]?) {
        guard let packet else { return }
        do {
            try send(packet)
            if packet == FM1Install.Port.loader.identityQuery { trace.add("plain query") }
            if packet == FM1Wire.fullIdentity { trace.add("full query") }
            if packet == FM1Wire.upgrade { trace.add("upgrade sent") }
        } catch {
            trace.add("USB send error")
            // A disappearing endpoint can reject a probe. Only read-only probes
            // may be retried; never replay an upgrade command or a data reply.
            if packet == FM1Wire.fullIdentity || packet == FM1Install.Port.loader.identityQuery { return }
            engine?.fail("Couldn’t send over USB. Reconnect the same FM‑1 to check or resume.")
        }
    }

    private func settle() {
        guard let engine else { return }
        if tracedPhase != engine.phase {
            trace.add("phase \(engine.phase)")
            tracedPhase = engine.phase
        }
        let status: String?
        switch engine.phase {
        case .identify: status = "Checking connected FM‑1…"
        case .stage: status = "Preparing the FM‑1…"
        case .findLoader: status = port == nil ? "Looking for the FM‑1 over USB…" : "Checking for the loader’s reply…"
        case .write: status = "Writing firmware… Keep USB and power connected."
        case .verify: status = "Verifying the build after reboot…"
        case .done:
            port = .loom
            installed = pending?.build.identity
            if let build = pending?.build {
                result = "Installed and verified on the FM‑1: \(build.formattedBuildTime()) (Build \(build.sequence))."
            }
            clearPending()
            selected = nil
            self.engine = nil
            connectionChanged()
            status = nil
        case .failed:
            result = engine.failure
            installed = nil
            connectionChanged()
            probeAt = 0
            self.engine = nil
            status = nil
        }
        if status != activity { activity = status }
    }

    private func clearPending() {
        pending = nil
        try? FileManager.default.removeItem(at: pendingURL)
    }

    nonisolated static func releaseRedirect(from: URL?, to: URL?) -> Bool {
        guard let from, let to, from.scheme == "https", to.scheme == "https", from.host() == "github.com",
              from.path().contains("/releases/download/"), let host = to.host() else { return false }
        return host.hasSuffix(".githubusercontent.com")
    }

    private func read(_ url: URL, max: Int) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        if url.host() == "api.github.com" { request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept") }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == url || Self.releaseRedirect(from: url, to: http.url),
              http.expectedContentLength <= max else { throw Failure.unavailable }
        var data = Data()
        for try await b in bytes {
            guard data.count < max else { throw Failure.invalid }
            data.append(b)
        }
        return data
    }

    private enum Failure: LocalizedError {
        case unavailable, invalid, connectionChanged
        var errorDescription: String? {
            switch self {
            case .unavailable: "The server didn’t provide the requested file."
            case .invalid: "The package failed verification. Check the firmware feed or build it again."
            case .connectionChanged: "The MIDI connection changed. Reconnect the same FM‑1 and try again."
            }
        }
    }
}

/// A small local flight recorder. No MIDI bytes, names, sketches or credentials.
/// Keep disk I/O off the request/reply path and retain the previous launch.
private final class UpdateTrace: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Sketchbook.FM1Trace", qos: .utility)
    private let url = URL.applicationSupportDirectory.appending(path: "FM1Update.log")
    func add(_ event: String) {
        let line = "\(Int(Date().timeIntervalSince1970)) \(event)\n"
        queue.async { [url] in
            var data = (try? Data(contentsOf: url)) ?? Data()
            if data.count > 16384 { data = data.suffix(8192) }
            data.append(contentsOf: line.utf8)
            try? data.write(to: url, options: .atomic)
        }
    }
}
#endif
