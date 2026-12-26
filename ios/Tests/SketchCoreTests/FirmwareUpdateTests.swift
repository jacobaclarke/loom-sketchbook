import Foundation
import Testing
@testable import SketchCore

struct FirmwareUpdateTests {
    let build = FirmwareBuild(schema: 1, edition: "standard", version: "0.37-test", sequence: 42,
                              identity: "FM-1_10900042", sha256: String(repeating: "a", count: 64),
                              size: 960, published: "2026-12-20T00:00:00Z")

    // HS_QUERY from fm1_install.py. ota_hs in loader mode ignores the extended query.
    private let loaderQuery: [UInt8] = [0xf0, 0, 0x32, 0x45, 0, 0, 0, 0x40, 0x7f, 0xf7]

    private func identity(_ id: String) -> [UInt8] {
        let bytes = Array(id.utf8)
        let body = bytes + Array(repeating: UInt8(0), count: 24 - bytes.count) + [0xef, 0x40, 0x17]
        let frame: [UInt8] = [0, 0x59, 0x11, 27, 0, 0] + body + [FM1Wire.checksum(body[...])]
        return [0xf0] + FM1Wire.pack(frame) + [0xf7]
    }

    @Test func showsServerTimeInThePhoneTimeZone() throws {
        let manifest = #"{"schema":1,"edition":"standard","version":"0.37-test","sequence":4,"identity":"FM-1_10900004","sha256":"\#(build.sha256)","size":960,"published":"2026-12-20T21:56:05+00:00"}"#
        let latest = try JSONDecoder().decode(FirmwareBuild.self, from: Data(manifest.utf8))
        let pacific = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let us = Locale(identifier: "en_US")
        let title = latest.formattedBuildTime(locale: us, timeZone: pacific)
        #expect(title.split(whereSeparator: \.isWhitespace).joined(separator: " ") == "December 20, 2026 · 1:56 PM")
        // A saved package with a Z suffix can be on the previous local day.
        #expect(build.formattedBuildTime(locale: us, timeZone: pacific).hasPrefix("December 19, 2026 · 4:00"))
        #expect(latest.formattedBuildTime(locale: Locale(identifier: "en_GB"), timeZone: .gmt) == "20 December 2026 · 21:56")
    }

    @Test func invalidTimestampDoesNotInventATimeOrChangeOrdering() {
        let legacy = FirmwareBuild(schema: build.schema, edition: build.edition, version: build.version,
                                   sequence: build.sequence, identity: build.identity, sha256: build.sha256,
                                   size: build.size, published: "unknown")
        #expect(legacy.formattedBuildTime() == "Build time unavailable")
        #expect(legacy.isNewer(than: "FM-1_10900041"))
        #expect(!legacy.isNewer(than: build.identity))
    }

    @Test func acceptsOnlyNewerStandardBuilds() {
        #expect(build.valid)
        #expect(build.isNewer(than: "FM-1_10003700"))
        #expect(build.isNewer(than: "FM-1_10900041"))
        #expect(!build.isNewer(than: "FM-1_10900043"))
        #expect(!build.isNewer(than: build.identity))
        #expect(!build.isNewer(than: "FM-1_16003700"))
        #expect(!build.isNewer(than: "FM-1_100"))
    }

    @Test func packageIdentityAndMidiFraming() {
        var raw = Data(repeating: 0, count: build.size)
        for i in 0..<20 { raw[48 * i + 47] = 0x7d }
        for (i, b) in build.identity.utf8.enumerated() { raw[48 * i + 47] = b &+ UInt8(i + 1) }
        #expect(FM1Wire.image(raw, for: build)?.count == 940)
        raw[47] ^= 1
        #expect(FM1Wire.image(raw, for: build) == nil)
        var framer = FM1Framer()
        let packet = identity(build.identity)
        #expect(framer.receive(Array(packet.prefix(7)) + [0xf8]).isEmpty)
        let frames = framer.receive(Array(packet.dropFirst(7)))
        #expect(frames == [packet])
        #expect(FM1Wire.identity(packet) == build.identity)
        var corrupt = packet
        corrupt[12] ^= 1
        #expect(FM1Wire.identity(corrupt) == nil)
    }

    @Test func stagesWritesAndVerifiesExactInstalledBuild() {
        let data = Array(repeating: UInt8(0xab), count: 1260)
        var update = FM1Install(image: data, build: build, resume: false, now: 0)
        #expect(update.tick(port: .loom, now: 0) == FM1Wire.fullIdentity)
        #expect(update.receive(identity("FM-1_10003700"), now: 1) == FM1Wire.upgrade)
        let reply = update.receive(request(address: 0, count: 512), now: 2)
        #expect(reply == FM1Wire.reply(0, 0, Array(data.prefix(512))))
        let success = Array("success\0".utf8)
        #expect(update.receive(request(address: FM1Wire.finishStage, count: 8), now: 3) == FM1Wire.reply(FM1Wire.finishStage, 0, success))
        #expect(update.tick(port: nil, now: 3) == nil)
        #expect(update.tick(port: .loader, now: 4) == loaderQuery)
        #expect(update.receive(identity(FM1Wire.loaderIdentity), now: 4) == FM1Wire.upgrade)
        #expect(update.receive(request(address: FM1Wire.finishWrite, count: 8), now: 5) == FM1Wire.reply(FM1Wire.finishWrite, 0, success))
        #expect(update.tick(port: .loom, now: 6) == FM1Wire.fullIdentity)
        _ = update.receive(identity("FM-1_10003700"), now: 6)
        #expect(update.phase == .verify)
        _ = update.receive(identity(build.identity), now: 7)
        #expect(update.phase == .done)
    }

    @Test func buildListKeepsDescriptionsAndDropsInvalidOrDuplicateEntries() throws {
        let sha = build.sha256
        let list = #"""
        {"schema":1,"builds":[
         {"schema":1,"edition":"standard","version":"0.37-test","sequence":41,"identity":"FM-1_10900041","sha256":"\#(sha)","size":960,"published":"2026-12-19T00:00:00Z"},
         {"schema":1,"edition":"standard","version":"0.37-test","sequence":42,"identity":"FM-1_10900042","sha256":"\#(sha)","size":960,"published":"2026-12-20T00:00:00Z","notes":"Steps follows the playhead","source":"feature/example @ 0000000","future":true},
         {"schema":1,"edition":"standard","version":"0.37-test","sequence":42,"identity":"FM-1_10900042","sha256":"\#(sha)","size":960,"published":"2026-12-20T00:00:00Z"},
         {"schema":1,"edition":"standard","version":"0.37-test","sequence":43,"identity":"FM-1_10900099","sha256":"\#(sha)","size":960,"published":"2026-12-21T00:00:00Z"}
        ]}
        """#
        let builds = try FirmwareFeed.decode(Data(list.utf8))
        #expect(builds.map(\.sequence) == [42, 41])
        #expect(builds[0].notes == "Steps follows the playhead")
        #expect(builds[0].source == "feature/example @ 0000000")
        #expect(builds[1].notes == nil)
        // Older Pending plists and latest.json without notes still decode.
        let saved = try PropertyListDecoder().decode(FirmwareBuild.self, from: PropertyListEncoder().encode(builds[1]))
        #expect(saved == builds[1])
        var long = build
        long.notes = String(repeating: "x", count: 4097)
        #expect(!long.valid)
    }

    @Test func explicitChoiceCanReplaceANewerBuild() {
        #expect(build.isOlder(than: "FM-1_10900043"))
        #expect(!build.isOlder(than: "FM-1_10900041"))
        #expect(!build.isOlder(than: "FM-1_10003700"))
        #expect(build.canReplace("FM-1_10900043"))
        #expect(!build.canReplace(build.identity))
        #expect(!build.canReplace("FM-1_16003700"))
        let data = Array(repeating: UInt8(0xab), count: 1260)
        var refused = FM1Install(image: data, build: build, resume: false, now: 0)
        _ = refused.tick(port: .loom, now: 0)
        #expect(refused.receive(identity("FM-1_10900043"), now: 1) == nil)
        #expect(refused.phase == .failed)
        var chosen = FM1Install(image: data, build: build, resume: false, now: 0, allowOlder: true)
        _ = chosen.tick(port: .loom, now: 0)
        #expect(chosen.receive(identity("FM-1_10900043"), now: 1) == FM1Wire.upgrade)
        #expect(chosen.phase == .stage)
        var card = FM1Install(image: data, build: build, resume: false, now: 0, allowOlder: true)
        _ = card.tick(port: .loom, now: 0)
        #expect(card.receive(identity("FM-1_16003700"), now: 1) == nil)
        #expect(card.phase == .failed)
    }

    @Test func onlyThePlainQueryCanDiscoverAndResumeTheLoader() {
        // Reopening the app must identify the loader before Resume is available.
        #expect(FM1Install.Port.loader.identityQuery == loaderQuery)
        #expect(FM1Install.Port.loom.identityQuery == FM1Wire.fullIdentity)
        var update = FM1Install(image: [1, 2, 3], build: build, resume: true, now: 0)
        #expect(update.tick(port: .loader, now: 0) == loaderQuery)
        #expect(update.tick(port: .loader, now: 0.5) == nil)
        #expect(update.tick(port: nil, now: 1) == nil)
        #expect(update.tick(port: .loader, now: 2) == loaderQuery)
        #expect(update.phase == .findLoader)
        #expect(update.receive(identity("ota-FM-1_900"), now: 2) == FM1Wire.upgrade)
        #expect(update.phase == .write)
        #expect(update.receive(request(address: 0, count: 3), now: 3) == FM1Wire.reply(0, 0, [1, 2, 3]))
    }

    @Test func resumeRejectsUnexpectedLoaderAndOutOfBoundsReads() {
        var update = FM1Install(image: Array(repeating: 0, count: 1260), build: build, resume: true, now: 0)
        #expect(update.tick(port: .loader, now: 0) == loaderQuery)
        #expect(update.receive(identity("ota-FM-1_901"), now: 1) == nil)
        #expect(update.phase == .failed)
        update = FM1Install(image: Array(repeating: 0, count: 1260), build: build, resume: true, now: 0)
        _ = update.tick(port: .loader, now: 0)
        _ = update.receive(identity(FM1Wire.loaderIdentity), now: 1)
        #expect(update.receive(request(address: 1259, count: 2), now: 2) == nil)
        #expect(update.phase == .failed)
    }

    @Test func rediscoveryRetriesAMissedNotificationWithoutInterruptingAWrite() {
        var discovery = FM1Discovery()
        discovery.bound(now: 0)
        #expect(discovery.scan(phase: .stage, pendingUnidentified: false, now: 0) == nil)
        #expect(discovery.scan(phase: .findLoader, pendingUnidentified: false, now: 1) == .refresh)
        #expect(discovery.scan(phase: .findLoader, pendingUnidentified: false, now: 1.5) == nil)
        #expect(discovery.scan(phase: .findLoader, pendingUnidentified: false, now: 2) == .refresh)
        discovery.bound(now: 2)
        #expect(discovery.scan(phase: .findLoader, pendingUnidentified: false, now: 5) == .refresh)
        #expect(discovery.scan(phase: .findLoader, pendingUnidentified: false, now: 6) == .reopen)
        #expect(discovery.scan(phase: .write, pendingUnidentified: true, now: 11) == nil)
        #expect(discovery.scan(phase: .verify, pendingUnidentified: false, now: 12) == .refresh)
        #expect(discovery.scan(phase: nil, pendingUnidentified: false, now: 20) == nil)
        #expect(discovery.scan(phase: nil, pendingUnidentified: true, now: 21) != nil)
    }

    @Test func cachedUSBNameNeedsExactReplyAndLiveEndpoint() {
        var update = FM1Install(image: [1, 2, 3], build: build, resume: false, now: 0)
        _ = update.tick(port: .loom, now: 0)
        _ = update.receive(identity("FM-1_10003700"), now: 0)
        _ = update.receive(request(address: FM1Wire.finishStage, count: 8), now: 1)
        #expect(update.tick(port: .loom, now: 2) == loaderQuery)
        #expect(update.receive(identity("FM-1_100"), now: 2) == nil)
        #expect(update.receive(identity("FM-1_10003700"), now: 2) == nil)
        #expect(update.receive(request(address: 0, count: 3), now: 2) == nil)
        #expect(update.phase == .findLoader)
        #expect(update.tick(port: nil, now: 2.1) == nil)
        #expect(update.receive(identity(FM1Wire.loaderIdentity), now: 2.1) == nil)
        #expect(update.tick(port: .loom, now: 3) == loaderQuery)
        #expect(update.receive(identity(FM1Wire.loaderIdentity), now: 3) == FM1Wire.upgrade)
        #expect(update.receive(identity(FM1Wire.loaderIdentity), now: 3) == nil)
        #expect(update.receive(request(address: 0, count: 3), now: 4) == FM1Wire.reply(0, 0, [1, 2, 3]))
        #expect(update.writeRequests == 1)
        #expect(update.tick(port: nil, now: 4) == nil)
        #expect(update.phase == .failed)
        #expect(update.receive(request(address: 0, count: 2), now: 5) == nil)
    }

    @Test func savedPackageRecoversWithEitherNameButNeverTrustsTheName() {
        var discovery = FM1Discovery()
        #expect(discovery.query(port: .loom, pending: false) == FM1Wire.fullIdentity)
        #expect(discovery.query(port: .loom, pending: true) == FM1Wire.fullIdentity)
        #expect(discovery.query(port: .loom, pending: true) == loaderQuery)
        discovery.bound(now: 10)
        #expect(discovery.query(port: .loader, pending: true) == loaderQuery)
        #expect(discovery.query(port: .loader, pending: true) == FM1Wire.fullIdentity)
        var update = FM1Install(image: [1, 2, 3], build: build, resume: true, now: 0)
        #expect(update.tick(port: .loom, now: 0) == loaderQuery)
        #expect(update.receive(identity(FM1Wire.loaderIdentity), now: 1) == FM1Wire.upgrade)
        _ = update.receive(request(address: FM1Wire.finishWrite, count: 8), now: 2)
        #expect(update.tick(port: .loader, now: 3) == FM1Wire.fullIdentity)
        #expect(update.receive(identity(FM1Wire.loaderIdentity), now: 3) == nil)
        #expect(update.phase == .verify)
        _ = update.receive(identity(build.identity), now: 4)
        #expect(update.phase == .done)
    }

    @Test func distinguishesMissingPortFromUnansweredProbe() {
        var missing = FM1Install(image: [1], build: build, resume: true, now: 0)
        var silent = missing
        _ = silent.tick(port: .loader, now: 1)
        _ = silent.tick(port: .loader, now: 30)
        _ = missing.tick(port: nil, now: 30)
        #expect(silent.phase == .failed && missing.phase == .failed)
        #expect(silent.failure != missing.failure)
    }

    @Test func restrictsDiscoveryToSupportedUSBDevices() {
        let vendor = "Hügelton Instruments"
        let usb = "com.apple.AppleMIDISystem.USBMIDIDriver"
        #expect(FM1Discovery.route(names: "Felucca Update Port 1", driver: usb, manufacturer: "") == .usb(.loader))
        #expect(FM1Discovery.route(names: "Felucca", driver: usb, manufacturer: vendor) == .usb(.loader))
        #expect(FM1Discovery.route(names: "USB MIDI", driver: usb, manufacturer: "other") == nil)
        #expect(FM1Discovery.route(names: "Felucca Update", driver: "Bluetooth", manufacturer: vendor) == nil)
        #expect(FM1Discovery.route(names: "LOOM-8", driver: "Network", manufacturer: vendor) == nil)
        #expect(FM1Discovery.route(names: "LOOM-8 SD", driver: usb, manufacturer: vendor) == nil)
        #expect(FM1Discovery.route(names: "LOOM-8", driver: usb, manufacturer: vendor) == .usb(.loom))
        #expect(FM1Discovery.route(names: "FM-1 03aF", driver: "Bluetooth", manufacturer: "") == .bluetooth)
        #expect(FM1Discovery.route(names: "SMC-PAD", driver: "AppleBLEMIDI", manufacturer: "") == nil)
    }

    @Test func discoversOnlyAnUnambiguousFM1BluetoothAdvertiser() {
        let fm1 = UUID(), otherFM1 = UUID(), pad = UUID(), unrelated = UUID()
        let single = [fm1: "FM-1 03aF", pad: "SMC-PAD", unrelated: "Generic MIDI"]
        let both = single.merging([otherFM1: "FM-1 abcd"]) { _, new in new }
        #expect(FM1Discovery.bluetoothTarget(advertisements: single, remembered: nil) == fm1)
        #expect(FM1Discovery.bluetoothTarget(advertisements: both, remembered: nil) == nil)
        #expect(FM1Discovery.bluetoothTarget(advertisements: both, remembered: "fm-1 abcd") == otherFM1)
        #expect(FM1Discovery.bluetoothTarget(advertisements: single, remembered: "fm-1 abcd") == nil)
        #expect(FM1Discovery.bluetoothTarget(advertisements: [fm1: "FM-1 03af", otherFM1: "FM-1 03af"],
                                              remembered: "fm-1 03af") == nil)
        #expect(FM1Discovery.bluetoothTarget(advertisements: [pad: "SMC-PAD", unrelated: "Fake FM-1 03af"],
                                              remembered: nil) == nil)
        #expect(FM1Discovery.bluetoothName("Bluetooth FM‑1 03AF Port 1") == "fm-1 03af")
        #expect(FM1Discovery.bluetoothTarget(advertisements: [fm1: "FM1-03AF"], remembered: "fm-1 03af") == fm1)
        #expect(FM1Discovery.route(names: "FM1-03AF", driver: "", manufacturer: "") == .bluetooth)
    }

    @Test func prefersWiredAndDefersHandoffDuringBluetoothTransfer() {
        func select(wired: Bool = false, probe: Bool = false, bluetooth: Bool = false,
                    busy: Bool = false, updating: Bool = false) -> FM1Discovery.Selection {
            FM1Discovery.select(hasWired: wired, hasProbe: probe, confirmedBluetooth: bluetooth,
                                transferring: busy, updating: updating)
        }

        #expect(select(wired: true) == .wired) // Both present at startup, before Bluetooth confirms.
        #expect(select(wired: true, bluetooth: true) == .wired)
        #expect(select(wired: true, bluetooth: true, busy: true) == .keepBluetooth(recheckWhenIdle: true))
        #expect(select() == .wireless) // USB unplugged; scan for a wireless peer.
        #expect(select(bluetooth: true) == .keepBluetooth(recheckWhenIdle: false))
        #expect(select(probe: true, bluetooth: true) == .keepBluetooth(recheckWhenIdle: false))
        #expect(select(wired: true, probe: true, bluetooth: true) == .wired)
        #expect(select(probe: true, bluetooth: true, updating: true) == .probe)
        #expect(select(bluetooth: true, updating: true) == .none)
    }

    @Test func repeatedEmptyScansDoNotPostponeHardwareRescan() {
        var discovery = FM1Discovery()
        for phase in [FM1Install.Phase.findLoader, .verify] {
            var restarts = 0
            for i in 0..<30 {
                let now = Double(i) + (phase == .verify ? 60 : 0)
                let mode = discovery.scan(phase: phase, pendingUnidentified: false, now: now)
                // Even an empty CoreMIDI setup change previously reset every retry clock.
                discovery.bound(now: now)
                if mode == .restartDrivers {
                    #expect(i == 8)
                    restarts += 1
                }
            }
            #expect(restarts == 1)
        }
    }

    @Test func noDriverRestartsDuringTransferOrPassiveRecovery() {
        var discovery = FM1Discovery()
        for i in 0..<120 {
            let phase: FM1Install.Phase? = i < 30 ? .stage : i < 60 ? .write : nil
            let mode = discovery.scan(phase: phase, pendingUnidentified: true, now: Double(i))
            #expect(mode != .restartDrivers)
            if phase != nil { #expect(mode == nil) }
        }
    }

    @Test func onlyUSBRecoveryCanProbeAnUnlabelledPort() {
        func route(_ driver: String, _ name: String, _ vendor: String = "") -> FM1Discovery.Route? {
            FM1Discovery.route(names: name, driver: driver, manufacturer: vendor, recovery: true)
        }
        #expect(route("USBMIDIDriver", "Port 1") == .usb(.probe))
        #expect(route("USBMIDIDriver", "USB MIDI Device", "Unknown") == .usb(.probe))
        #expect(route("", "Felucca", "Hugelton Instruments") == .usb(.probe))
        #expect(route("USBMIDIDriver", "Another synth", "another vendor") == nil)
        #expect(route("USBMIDIDriver", "LOOM‑8 SD") == nil)
        #expect(route("USBMIDIDriver", "LOOM‑8 FM‑1") == .usb(.loom))
        #expect(route("BluetoothMIDIDriver", "Port 1") == nil)
        #expect(route("NetworkMIDIDriver", "Felucca Update") == nil)
        #expect(route("", "USB MIDI Device") == nil)
        #expect(FM1Discovery.route(names: "Port 1", driver: "USBMIDIDriver", manufacturer: "") == nil)
    }

    @Test func unplugAndReenumerateAtBothReboots() {
        var update = FM1Install(image: [1, 2, 3], build: build, resume: false, now: 0)
        _ = update.tick(port: .loom, now: 0)
        _ = update.receive(identity("FM-1_10003700"), now: 0)
        _ = update.receive(request(address: FM1Wire.finishStage, count: 8), now: 1)
        #expect(update.tick(port: nil, now: 2) == nil)
        #expect(update.tick(port: .probe, now: 12) == loaderQuery)
        #expect(update.receive(request(address: 0, count: 3), now: 12) == nil)
        #expect(update.receive(identity("FM-1_100"), now: 12) == nil)
        #expect(update.phase == .findLoader)
        #expect(update.receive(identity(FM1Wire.loaderIdentity), now: 13) == FM1Wire.upgrade)
        #expect(update.receive(request(address: 0, count: 3), now: 13) == FM1Wire.reply(0, 0, [1, 2, 3]))
        _ = update.receive(request(address: FM1Wire.finishWrite, count: 8), now: 15)
        #expect(update.tick(port: nil, now: 16) == nil)
        #expect(update.tick(port: .probe, now: 25) == FM1Wire.fullIdentity)
        _ = update.receive(identity(build.identity), now: 26)
        #expect(update.phase == .done)
    }

    private func request(address: Int, count: Int) -> [UInt8] {
        let integers = (0..<4).map { UInt8(truncatingIfNeeded: address >> ($0 * 8)) }
        let body: [UInt8] = [0] + integers + [UInt8(truncatingIfNeeded: count), UInt8(count >> 8), 0]
        let frame: [UInt8] = [0, 0x59, 0x30, 8, 0, 0] + body + [FM1Wire.checksum(body[...])]
        return [0xf0] + FM1Wire.pack(frame) + [0xf7]
    }
}
