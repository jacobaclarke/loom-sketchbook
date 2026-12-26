import Foundation

public struct FirmwareBuild: Codable, Equatable {
    public let schema: Int
    public let edition, version: String
    public let sequence: Int
    public let identity, sha256: String
    public let size: Int
    public let published: String
    /// Server description of what the build contains, and the branch and revision it came from.
    public var notes: String? = nil
    public var source: String? = nil
    /// GitHub releases: the package's own download address (its SHA-256 from the release).
    public var package: String? = nil

    public static let maximumSize = 4 * 1024 * 1024
    public var valid: Bool {
        // A private feed build is FM-1_109 and its sequence; a release, FM-1_10 and
        // its version as XXYYZZ (fm1-base tools/build.py), its sequence that number.
        let release = Self.releaseCode(version)
        guard schema == 1, edition == "standard",
              (1...99_999).contains(sequence) && identity == "FM-1_109" + String(format: "%05d", sequence) ||
              release == sequence && identity == "FM-1_10" + String(format: "%06d", sequence),
              (960...Self.maximumSize).contains(size), !version.isEmpty, version.utf8.count <= 32,
              sha256.utf8.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              (notes?.utf8.count ?? 0) <= 4096, (source?.utf8.count ?? 0) <= 256, (package?.utf8.count ?? 0) <= 512
        else { return false }
        return true
    }

    /// A release version X.Y or X.Y.Z as fm1-base numbers it (XXYYZZ), below the private builds' 9xxxxx.
    public static func releaseCode(_ version: String) -> Int? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count) else { return nil }
        let numbers = parts.compactMap { $0.utf8.count <= 2 && $0.utf8.allSatisfy { (48...57).contains($0) } ? Int($0) : nil }
        guard numbers.count == parts.count, numbers[0] < 90 else { return nil }
        let code = numbers[0] * 10_000 + numbers[1] * 100 + (numbers.count == 3 ? numbers[2] : 0)
        return code > 0 ? code : nil
    }

    /// How a person names it: a release by its version, a private build by its number.
    public var title: String { isPrivate ? "Build \(sequence)" : "LOOM \(version)" }
    public var isPrivate: Bool { identity.hasPrefix("FM-1_109") }

    /// An installed identity's name without a feed entry: Build N or LOOM X.Y[.Z].
    public static func title(identity: String) -> String? {
        guard let code = code(identity) else { return nil }
        if code >= 900_000 { return code > 900_000 ? "Build \(code - 900_000)" : nil }
        guard code > 0 else { return nil }
        let (x, y, z) = (code / 10_000, code / 100 % 100, code % 100)
        return z == 0 ? "LOOM \(x).\(y)" : "LOOM \(x).\(y).\(z)"
    }

    /// Moving between the private builds and public releases.
    public func changesLine(from installed: String) -> Bool {
        guard let other = Self.code(installed), other > 0 else { return false }
        return (other >= 900_000) != isPrivate
    }

    /// The six digits after FM-1_10: releases count up to the private builds (9xxxxx).
    static func code(_ identity: String) -> Int? {
        FM1Wire.standard(identity) ? Int(identity.dropFirst(7)) : nil
    }

    /// Any other standard build may replace the installed one when the user picks it explicitly.
    public func canReplace(_ current: String) -> Bool {
        valid && FM1Wire.standard(current) && current != identity
    }

    /// True for an earlier build of the same numbering; never across private and release builds.
    public func isOlder(than current: String) -> Bool {
        guard canReplace(current), let installed = Self.code(current), let mine = Self.code(identity),
              (installed >= 900_000) == (mine >= 900_000) else { return false }
        return mine < installed
    }

    // Use the publisher's instant, never the time of a check or download.
    public func formattedBuildTime(locale: Locale = .autoupdatingCurrent,
                                   timeZone: TimeZone = .autoupdatingCurrent) -> String {
        guard let date = (try? Date.ISO8601FormatStyle().parse(published)) ??
                (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(published)) else {
            return "Build time unavailable"
        }
        let day = Date.FormatStyle(date: .long, time: .omitted, locale: locale, timeZone: timeZone)
        let clock = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone)
        return "\(day.format(date)) · \(clock.format(date))"
    }

    public func isNewer(than current: String) -> Bool {
        guard valid, FM1Wire.standard(current), current != identity,
              let installed = Self.code(current), let mine = Self.code(identity) else { return false }
        // A release never offers itself over a private build; a private build follows any release.
        return mine > installed
    }
}

/// builds.json: archived builds still downloadable from the private feed, newest first.
public struct FirmwareFeed: Decodable {
    public let schema: Int
    public let builds: [FirmwareBuild]

    public static let maximumSize = 256 * 1024

    public static func decode(_ data: Data) throws -> [FirmwareBuild] {
        let feed = try JSONDecoder().decode(FirmwareFeed.self, from: data)
        guard feed.schema == 1 else { return [] }
        var seen = Set<Int>()
        return feed.builds.filter { $0.valid && seen.insert($0.sequence).inserted }
            .sorted { $0.sequence > $1.sequence }
    }
}

// Wire format interoperates with fm1-base/tools/fm1_install.py (classic mode).
public enum FM1Wire {
    static let plainIdentity: [UInt8] = [0xf0, 0, 0x32, 0x45, 0, 0, 0, 0x40, 0x7f, 0xf7]
    public static let fullIdentity: [UInt8] = [0xf0, 0, 0x32, 0x45, 8, 0, 0, 0x40, 0, 0x7e, 1, 0xf7]
    public static let upgrade: [UInt8] = [0xf0, 0x22, 0x24, 0x35, 0x7f, 0xf7]
    public static let loaderIdentity = "ota-FM-1_900"
    static let finishStage = 0xe0000000, finishWrite = 0xf0000000

    public static func standard(_ id: String) -> Bool {
        // Full standard release identity only; not a short reply, stock, SD, or a loader.
        id.hasPrefix("FM-1_10") && id.count == 13 &&
        id.dropFirst(5).utf8.allSatisfy { (48...57).contains($0) }
    }

    static func pack(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [], word: UInt16 = 0, bits = 0
        for b in bytes {
            word |= UInt16(b) << bits; bits += 8
            while bits >= 7 { out.append(UInt8(word & 127)); word >>= 7; bits -= 7 }
        }
        if bits > 0 { out.append(UInt8(word)) }
        return out
    }

    static func unpack(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = [], word: UInt16 = 0, bits = 0
        for b in bytes {
            word |= UInt16(b & 127) << bits; bits += 7
            if bits >= 8 { out.append(UInt8(word & 255)); word >>= 8; bits -= 8 }
        }
        return out
    }

    static func checksum(_ data: ArraySlice<UInt8>) -> UInt8 { ~data.reduce(0, &+) }
    static func frame(_ pkt: [UInt8], command: UInt8, body: Int) -> [UInt8]? {
        guard pkt.first == 0xf0, pkt.last == 0xf7 else { return nil }
        let x = unpack(pkt.dropFirst().dropLast())
        guard x.count == body + 7, x.prefix(6).elementsEqual([0, 0x59, command, UInt8(body), 0, 0]),
              checksum(x[6..<(6+body)]) == x.last, pack(x).elementsEqual(pkt.dropFirst().dropLast()) else { return nil }
        return x
    }

    public static func identity(_ packet: [UInt8]) -> String? {
        guard let x = frame(packet, command: 0x11, body: 27) else { return nil }
        return String(bytes: x[6..<30].prefix { $0 != 0 }, encoding: .ascii)
    }

    static func request(_ packet: [UInt8]) -> (flags: UInt8, address: Int, count: Int)? {
        guard let x = frame(packet, command: 0x30, body: 8) else { return nil }
        func number(_ offset: Int, _ n: Int) -> Int {
            (0..<n).reduce(0) { $0 | (Int(x[offset + $1]) << (8 * $1)) }
        }
        return (x[6], number(7, 4), number(11, 3))
    }

    static func reply(_ address: Int, _ flags: UInt8, _ data: [UInt8]) -> [UInt8] {
        func bytes(_ n: Int, _ width: Int) -> [UInt8] {
            (0..<width).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) }
        }
        let x: [UInt8] = [0, 0x59, 0x30] + bytes(data.count + 8, 3) + [flags] +
            bytes(address, 4) + bytes(data.count, 3) + data
        return [0xf0] + pack(x + [checksum(x[6...])]) + [0xf7]
    }

    public static func image(_ raw: Data, for build: FirmwareBuild) -> [UInt8]? {
        guard build.valid, raw.count == build.size else { return nil }
        let bytes = Array(raw)
        let markers = (0..<20).compactMap { i -> UInt8? in
            let b = bytes[48 * i + 47]
            return b == 0x7d ? nil : b &- UInt8(i + 1)
        }
        guard markers.elementsEqual(build.identity.utf8) else { return nil }
        return (0..<20).flatMap { bytes[(48*$0)..<(48*$0+47)] } + bytes.dropFirst(960)
    }
}

/// A GitHub repository's releases as a feed, for example upstream LOOM-8's
/// (github.com/charlesvestal/fm1-loom): each release tagged vX.Y[.Z] with one
/// standard `.fwsc` package (not the card edition's) and GitHub's SHA-256 for it.
public enum GitHubReleases {
    public static let maximumSize = 1024 * 1024
    struct Release: Decodable {
        let tag_name: String
        let draft, prerelease: Bool
        let published_at: String?
        let body: String?
        let html_url: String?
        let assets: [Asset]
    }
    struct Asset: Decodable {
        let name: String
        let size: Int
        let browser_download_url: String
        let digest: String?
    }

    public static func decode(_ data: Data) throws -> [FirmwareBuild] {
        var seen = Set<Int>()
        return try JSONDecoder().decode([Release].self, from: data).compactMap(build)
            .filter { seen.insert($0.sequence).inserted }
            .sorted { $0.sequence > $1.sequence }
    }

    static func build(_ r: Release) -> FirmwareBuild? {
        let version = r.tag_name.hasPrefix("v") ? String(r.tag_name.dropFirst()) : r.tag_name
        guard !r.draft, !r.prerelease, let code = FirmwareBuild.releaseCode(version), let published = r.published_at else { return nil }
        let packages = r.assets.filter { $0.name.hasSuffix(".fwsc") && !$0.name.contains("card") }
        guard packages.count == 1, let asset = packages.first, let digest = asset.digest, digest.hasPrefix("sha256:"),
              let url = URL(string: asset.browser_download_url), url.scheme == "https", url.host() == "github.com"
        else { return nil }
        var notes = r.body?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let n = notes, n.utf8.count > 4096 { notes = String(n.utf8.prefix(4000)).map { $0 + "…" } ?? nil }
        let build = FirmwareBuild(schema: 1, edition: "standard", version: version, sequence: code,
                                  identity: "FM-1_10" + String(format: "%06d", code), sha256: String(digest.dropFirst(7)),
                                  size: asset.size, published: published, notes: notes?.isEmpty == false ? notes : nil,
                                  source: r.html_url.flatMap { $0.utf8.count <= 256 ? $0 : nil }, package: url.absoluteString)
        return build.valid ? build : nil
    }
}

/// CoreMIDI can split a SysEx across packets and interleave MIDI real-time bytes.
public struct FM1Framer {
    private var frame: [UInt8] = []
    public init() {}
    public mutating func receive(_ bytes: [UInt8]) -> [[UInt8]] {
        var frames: [[UInt8]] = []
        for b in bytes {
            switch b {
            case 0xf0: frame = [b]
            case 0xf7:
                if !frame.isEmpty { frames.append(frame + [b]); frame.removeAll() }
            case 0xf8...0xff: break
            case 0...127:
                // Bound the complete SysEx, not a single USB packet. Reserve
                // the last byte for F7; the four-slot rack is our largest frame.
                if frame.count >= ClipFX.busFrameSize - 1 { frame.removeAll() }
                else if !frame.isEmpty { frame.append(b) }
            default: frame.removeAll()
            }
        }
        return frames
    }
}

public struct FM1Install {
    public enum Port: Equatable {
        case loom, loader, probe

        // ota_hs in loader mode only answers the empty-body query. LOOM needs
        // the extended query to distinguish builds before and after the update.
        public var identityQuery: [UInt8] {
            switch self {
            case .loom: FM1Wire.fullIdentity
            case .loader, .probe: FM1Wire.plainIdentity
            }
        }
    }
    public enum Phase: Equatable { case identify, stage, findLoader, write, verify, done, failed }
    public private(set) var phase: Phase
    public private(set) var failure: String?
    public private(set) var progress: Int = 0
    private let image: [UInt8]
    private let build: FirmwareBuild
    private let allowOlder: Bool
    private var deadline: Double
    private var nextProbe: Double = 0
    private var writeDeadline: Double = 0
    private var port: Port?
    private var confirmedLoader: Port?
    private var queriedLoader = false
    public private(set) var writeRequests = 0

    /// `allowOlder` permits any other standard build, only for an explicit choice from the build list.
    public init(image: [UInt8], build: FirmwareBuild, resume: Bool, now: Double, allowOlder: Bool = false) {
        self.image = image; self.build = build; self.allowOlder = allowOlder
        phase = resume ? .findLoader : .identify
        deadline = now + (resume ? 30 : 8)
    }

    public mutating func fail(_ reason: String) {
        phase = .failed; failure = reason
    }

    public mutating func tick(port: Port?, now: Double) -> [UInt8]? {
        if port != self.port { queriedLoader = false }
        self.port = port
        guard phase != .done && phase != .failed else { return nil }
        if now >= deadline || (phase == .write && now >= writeDeadline) {
            if phase == .identify { fail("LOOM didn’t report its full standard firmware identity. Nothing flashed.") }
            else if phase == .findLoader {
                fail(queriedLoader ? "No loader reply over USB. Leave the FM‑1 powered, reconnect USB and tap Resume when available."
                     : "The iPhone didn’t find the loader’s USB port. Leave the FM‑1 powered, reconnect USB and tap Resume when available.")
            }
            else if phase == .verify { fail("Couldn’t verify the new build after reboot. Reconnect the same FM‑1 and check again.") }
            else { fail("The FM‑1 stopped responding. Reconnect the same unit over USB and check its update status.") }
            return nil
        }
        if (phase == .stage && port != .loom) || (phase == .write && (port == nil || port != confirmedLoader)) {
            fail("USB disconnected during the update. Reconnect the same FM‑1 to check or resume.")
        }
        guard port != nil, now >= nextProbe else { return nil }
        // The expected phase selects the handshake, not CoreMIDI's cached name.
        switch phase {
        case .findLoader:
            queriedLoader = true
            nextProbe = now + 1
            return Port.loader.identityQuery
        case .identify where port == .loom, .verify:
            nextProbe = now + 1
            return Port.loom.identityQuery
        default: return nil
        }
    }

    public mutating func receive(_ packet: [UInt8], now: Double) -> [UInt8]? {
        if let id = FM1Wire.identity(packet) {
            switch (phase, port) {
            case (.identify, .loom):
                if id == build.identity { phase = .done; return nil }
                guard allowOlder ? build.canReplace(id) : build.isNewer(than: id) else { fail(allowOlder ? "This FM‑1 did not report a standard LOOM‑8 build." : "This FM‑1 did not report an eligible older standard LOOM‑8 build."); return nil }
                phase = .stage; deadline = now + 8
                return FM1Wire.upgrade
            case (.findLoader, .some) where queriedLoader:
                // The retiring app can answer the plain query before it resets.
                if FM1Wire.standard(id) || (id.hasPrefix("FM-1_10") && id.count == 8 && id.last?.isNumber == true) { return nil }
                guard id == FM1Wire.loaderIdentity else { fail("This is not the expected FM‑1 update loader."); return nil }
                confirmedLoader = port
                phase = .write; deadline = now + 180; writeDeadline = now + 600
                return FM1Wire.upgrade
            case (.verify, .some):
                if id == build.identity { phase = .done }
                return nil
            default: return nil
            }
        }
        guard (phase == .stage && port == .loom || phase == .write && port != nil && port == confirmedLoader),
              let r = FM1Wire.request(packet) else { return nil }
        let stage = phase == .stage
        if r.address == (stage ? FM1Wire.finishStage : FM1Wire.finishWrite), r.count == 8 {
            phase = stage ? .findLoader : .verify
            deadline = now + (stage ? 30 : 45); nextProbe = now + 1
            return FM1Wire.reply(r.address, 0, Array("success\0".utf8))
        }
        guard (1...512).contains(r.count), r.address + r.count <= image.count else {
            fail("The FM‑1 asked for data outside the verified update package.")
            return nil
        }
        deadline = now + (stage ? 8 : 180)
        if !stage {
            writeRequests += 1
            progress = min(99, (r.address + r.count) * 100 / image.count)
        }
        return FM1Wire.reply(r.address, r.flags, Array(image[r.address..<(r.address+r.count)]))
    }
}

/// Where Sketchbook looks for `latest.json`, `builds.json` and `<sha256>.fwsc`.
/// Anyone can point it at their own HTTPS folder, for example a branch of a
/// GitHub repository that publishes FM-1 builds.
public enum FirmwareFeedLocation {
    public static let defaultsKey = "firmwareFeedURL"
    public static let infoKey = "LoomFirmwareFeed"

    /// A normalized folder URL, or nil for text that can't be a feed.
    /// Accepts `https://github.com/OWNER/REPO/tree/BRANCH/PATH` and
    /// `.../blob/BRANCH/PATH/latest.json` and rewrites them to the raw file host,
    /// because GitHub's pages redirect and the updater never follows redirects.
    public static func parse(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 512,
              var parts = URLComponents(string: trimmed.contains("://") ? trimmed : "https://" + trimmed),
              parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else { return nil }
        parts.scheme = "https"
        parts.host = host
        var path = parts.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if path.last == "latest.json" || path.last == "builds.json" { path.removeLast() }
        if host == "api.github.com", path.count == 4, path[0] == "repos", path[3] == "releases" { path = Array(path[1...2]) }
        if host == "github.com" || host == "www.github.com" || host == "api.github.com" {
            // A repository (or its releases page): follow its published releases.
            if path.count == 2 || path.count == 3 && path[2] == "releases" || path.count == 4 && path[2...3] == ["releases", "latest"] {
                guard path[0...1].allSatisfy(Self.gitHubName) else { return nil }
                return URL(string: "https://api.github.com/repos/\(path[0])/\(path[1])/releases")
            }
            guard host != "api.github.com", path.count >= 4, ["tree", "blob", "raw"].contains(path[2]) else { return nil }
            parts.host = "raw.githubusercontent.com"
            path.remove(at: 2)
        }
        guard !path.contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        parts.path = "/" + path.map { $0 + "/" }.joined()
        return parts.url
    }

    /// A feed of GitHub releases rather than a folder of latest.json and builds.json.
    public static func isReleases(_ url: URL) -> Bool { url.host() == "api.github.com" }

    /// Upstream LOOM-8's releases, offered as a one-tap choice.
    public static let upstreamLOOM = "https://github.com/charlesvestal/fm1-loom/releases"
    /// LOOM-8 CLIPS (jacobaclarke/fm1-loom, branch clips): upstream plus CLIPS and the Sketchbook link.
    public static let clipsLOOM = "https://github.com/jacobaclarke/fm1-loom/releases"

    static func gitHubName(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.count <= 100 && s != "." && s != ".." &&
            s.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    /// The saved choice wins; an explicitly empty choice turns checks off.
    /// Without a saved choice, the build's own default applies (none in TestFlight builds).
    public static func resolve(saved: String?, bundled: String?) -> URL? {
        if let saved { return parse(saved) }
        return bundled.flatMap(parse)
    }
}
