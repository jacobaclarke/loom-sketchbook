#if os(Linux)
import CLoomDSP
import Foundation
import XCTest
@testable import SketchCore

/// Exercise real C firmware, including its UI, USB handlers, compression and sequencer.
private final class Instrument {
    let process = Process(), request = Pipe(), reply = Pipe()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var pending = Data()

    init() throws {
        guard let host = ProcessInfo.processInfo.environment["LOOM_HOST"] else {
            throw XCTSkip("Set LOOM_HOST to the standard loom_host executable for firmware integration")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        process.currentDirectoryURL = directory
        process.executableURL = URL(fileURLWithPath: "/usr/bin/stdbuf")
        process.arguments = ["-oL", host, "/dev/stdin"]
        process.standardInput = request
        process.standardOutput = reply
        try process.run()
    }
    func stop() {
        try? request.fileHandleForWriting.close()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        try? FileManager.default.removeItem(at: directory)
    }
    @discardableResult func run(_ script: String, file: StaticString = #filePath, line: UInt = #line) throws -> [[UInt8]] {
        let mark = Data("END-SKETCH\n".utf8)
        try request.fileHandleForWriting.write(contentsOf: Data((script + "\nsysex_out\necho END-SKETCH\n").utf8))
        while pending.range(of: mark) == nil {
            let chunk = reply.fileHandleForReading.availableData
            guard !chunk.isEmpty else { throw SketchError.interrupted }
            pending.append(chunk)
        }
        let result = String(decoding: pending, as: UTF8.self)
        pending.removeAll()
        var messages = [[UInt8]]()
        for row in result.split(separator: "\n") {
            if row.contains("FAIL") || row.contains("unknown") { XCTFail(String(row), file: file, line: line) }
            if row.contains("sysex<") { messages.append(row.split(separator: " ").dropFirst().compactMap { UInt8($0, radix: 16) }) }
        }
        return messages
    }
    @discardableResult func exchange(_ bytes: [UInt8], script: String = "", bluetooth: Bool = false) throws -> [[UInt8]] {
        try run((bluetooth ? "ble_sysex " : "sysex ") + bytes.map { String(format: "%02X", $0) }.joined() + "\n" + script)
    }
}

final class FirmwareTests: XCTestCase {
    private let capture = "press HOME\ntap SAVE\nrelease HOME\nwait 60"

    func testReferenceClockRelocatesTheActualSongTenTimes() throws {
        let device = try Instrument()
        defer { device.stop() }
        // Bars 17–18 and 19–20 must select different scenes. Bar 21 is a trap:
        // a missing locate would play scene 1 rather than returning to scene 2.
        try device.run("""
        wait 500
        scenedef 1 1 1 1 1 1 1 1 1 1
        scenedef 2 2 1 1 1 1 1 1 1 1
        scenedef 3 3 1 1 1 1 1 1 1 1
        song 1:16 2:2 3:2 1:3
        songloop 1
        tap HOME
        tap SEL
        row PLAY SONG
        tap SEL
        expect playing 1
        tap PLAY
        wait 200
        expect playing 0
        """)
        var beats = [0.2]
        for i in 0..<96 { beats.append(beats.last! + 0.7 - Double(i) * 0.0015) }
        let grid = try XCTUnwrap(ReferenceGrid(rate: 44100, length: 44100 * 65, detected: beats))
        var region = ReferenceRegion(total: grid.bars)
        region.start(17); region.end(20); region.setLoop(true)
        let ack = try device.exchange(ReferenceRemote.status(region, playing: false, sixteenth: 0), script: "wait 40")
        XCTAssertTrue(ack.compactMap(ReferenceRemote.init).contains(.ready))
        var clock = ReferenceRun(grid: grid, region: region)
        var now = 0
        for _ in 0..<10 {
            var script = ""
            for tick in 0..<384 {
                let event = try XCTUnwrap(clock.nextClock())
                let ms = Int((Double(event.frame) * 1000 / grid.rate).rounded())
                // The host advances 2 ms per MIDI command and 1 ms per SysEx.
                XCTAssertGreaterThanOrEqual(ms, now)
                script += "wait \(max(0, ms - now))\n"
                now = ms
                for bytes in event.messages {
                    script += "midi " + bytes.map { String(format: "%02X", $0) }.joined(separator: " ") + "\n"
                    now += 2
                }
                if tick % 6 == 0 {
                    region.seek(17 + tick / 96)
                    let status = ReferenceRemote.status(region, playing: true, sixteenth: tick / 6 % 16)
                    script += "sysex " + status.map { String(format: "%02X", $0) }.joined() + "\n"
                    now += 1
                }
                if tick % 96 == 0 {
                    // Allow the USB timestamp queue to drain before the next pulse.
                    let slot = 2 + tick / 192
                    script += "wait 14\nexpect playing 1\nexpect songpos \(slot)\nexpect scene \(slot)\n"
                    now += 14
                }
            }
            try device.run(script)
        }
        try device.run("midi FC\nwait 50\nexpect playing 0")
    }

    func testClipsSharePrefixWithPanelRemote() throws {
        let device = try Instrument()
        defer { device.stop() }
        // Both start F0 7D 4C 43 01. Only a two-byte button mask may drive the panel.
        let prefix: [UInt8] = [0xF0, 0x7D, 0x4C, 0x43, 1]
        let ack = prefix + [0xF7]
        func remoteRec() throws -> [ClipCommand] {
            let down = try device.exchange(prefix + [0, 16, 0xF7], script: "wait 80")
            let up = try device.exchange(prefix + [0, 0, 0xF7], script: "wait 80")
            XCTAssertTrue(down.contains(ack))
            XCTAssertTrue(up.contains(ack))
            return (down + up).compactMap(ClipCommand.init)
        }
        let setup = try device.run("wait 1200\ntrack 1\ntap SEQ\nspin ALGO 9")
        try device.run("press REC\nturn K2 -1\nturn K4 -1\nrelease REC") // Count off, explicit Auto for standalone recordings.
        for lane in 0..<ClipCommand.laneCount {
            let frames = lane == 0 ? setup : try device.run("tapkey b\(lane)")
            let info = try XCTUnwrap(frames.compactMap(ClipCommand.init).first { $0.op == .info })
            let ready = try XCTUnwrap(info.reply(.ready))
            XCTAssertEqual(ready.count, 112)
            XCTAssertFalse(try device.exchange(ready, script: "wait 40\nexpect page Clips").contains(ack))
            let start = try XCTUnwrap(remoteRec().first { $0.op == .record })
            XCTAssertEqual(start.lane, lane)
            XCTAssertFalse(try device.exchange(XCTUnwrap(start.reply(.recording)), script: "wait 40").contains(ack))
            let end = try XCTUnwrap(remoteRec().first { $0.op == .finish })
            XCTAssertTrue(end.matchesCapture(start))
            XCTAssertFalse(try device.exchange(XCTUnwrap(end.reply(.ready, id: lane + 1)), script: "wait 150").contains(ack))
        }
    }

    func testClipPermissionCancelTimeoutAndRetry() throws {
        let device = try Instrument()
        defer { device.stop() }
        func read(_ script: String, _ op: ClipCommand.Op) throws -> ClipCommand {
            try XCTUnwrap(device.run(script).compactMap(ClipCommand.init).first { $0.op == op })
        }
        let start = try device.run("wait 1200\ntrack 1\ntap SEQ\nspin ALGO 9").compactMap(ClipCommand.init)
        let info = try XCTUnwrap(start.first { $0.op == .info })
        try device.exchange(XCTUnwrap(start.compactMap(\.helloAcknowledgement).first))
        let kit = try device.exchange(XCTUnwrap(info.reply(.ready)), script: "wait 300")
            .compactMap(ClipCommand.init).filter { $0.op == .prepare }
        XCTAssertEqual(kit.map(\.lane), Array(0..<ClipCommand.laneCount))
        XCTAssertTrue(kit.allSatisfy { $0.takeID == 0 })
        let first = try read("press REC\nturn K2 -1\nturn K4 -1\nrelease REC\ntap REC", .record)
        XCTAssertTrue(try read("tap REC", .cancel).matchesCapture(first))
        let pending = try read("tap REC", .record)
        XCTAssertTrue(try read("wait 31000", .cancel).matchesCapture(pending))
        // An approval after timeout must not arm the lane or finish the next take.
        try device.exchange(XCTUnwrap(pending.reply(.recording)))
        let retry = try read("tap REC", .record)
        XCTAssertNotEqual(retry.tag, pending.tag)
        try device.exchange(XCTUnwrap(retry.reply(.recording)))
        XCTAssertTrue(try read("tap REC", .finish).matchesCapture(retry))
    }

    func testClipFXArePerLaneAndSurviveSaveReconnectAndTempoChanges() throws {
        let device = try Instrument()
        defer { device.stop() }
        let start = try device.run("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9\ntap EDIT\ntap FX\nexpect page Clip_FX")
        let ack = try XCTUnwrap(start.compactMap(ClipCommand.init).compactMap(\.helloAcknowledgement).first)
        let edits = try device.run("turn SELECT -1\nspin K2 28\nspin K1 15\ntap SEL\nrow SPACE\nturn ALGO 1\nrow TIME\nturn ALGO 1\ntap HOME\nwait 80")
        XCTAssertTrue(edits.compactMap(ClipFX.init).isEmpty) // older phones stay dry
        let mix = try XCTUnwrap(device.exchange(ack, script: "wait 60").compactMap(ClipFX.init).last)
        XCTAssertEqual(mix.lanes[0].reverb, 28)
        XCTAssertEqual(mix.lanes[0].space, .hall)
        XCTAssertEqual(mix.lanes[0].delay, 15)
        XCTAssertEqual(mix.lanes[0].seconds, 0.375)
        XCTAssertTrue(mix.lanes.dropFirst().allSatisfy { $0.reverb == 0 && $0.delay == 0 })
        let second = try device.run("tapkey b1\nexpect knobnum2 0\nspin K2 9\ntap SEL\nrow SPACE\nturn ALGO 1\nturn ALGO 1\ntap HOME\nbpm 90\nwait 100")
        let changed = try XCTUnwrap(second.compactMap(ClipFX.init).last)
        XCTAssertEqual(changed.lanes[0].seconds, 0.5)
        XCTAssertEqual(changed.lanes[0].reverb, 28)
        XCTAssertEqual(changed.lanes[1].reverb, 9)
        XCTAssertEqual(changed.lanes[1].space, .plate)
        try device.run("tapkey b0\nexpect knobnum2 28\ntap SEQ\nexpect page Clips\nprojsave 1 fx\nusb unplug\nwait 100\nreboot\nwait 300\nprojload 1\nwait 300")
        let reconnect = try device.run("usb plug\nwait 150")
        XCTAssertTrue(reconnect.compactMap(ClipFX.init).isEmpty)
        XCTAssertTrue(reconnect.compactMap(ClipCommand.init).contains { $0.helloAcknowledgement == ack })
        let loaded = try device.exchange(ack, script: "wait 100")
        XCTAssertEqual(loaded.compactMap(ClipFX.init).last, changed)
        let dry = try device.run("track 1\ntap SEQ\nspin ALGO 9\ntap FX\nturn SELECT -1\nspin K2 -100\nspin K1 -100\nwait 60")
        let off = try XCTUnwrap(dry.compactMap(ClipFX.init).last)
        XCTAssertEqual(off.lanes[0].reverb, 0)
        XCTAssertEqual(off.lanes[0].delay, 0)
        XCTAssertEqual(off.lanes[1].reverb, 9)
    }

    func testClipTrimDenoiseSavedPerLaneAndNegotiated() throws {
        let device = try Instrument()
        defer { device.stop() }
        let start = try device.run("wait 1200\ntrack 1\ntap SEQ\nspin ALGO 9\ntap EDIT\nwait 120")
        let ack = try XCTUnwrap(start.compactMap(ClipCommand.init).compactMap(\.helloAcknowledgement).first)
        let full = try device.exchange(ack, script: "expect title Trim\ntap SEL\nrow DENOISE\nspin ALGO 100\ntap HOME\nwait 80")
        var expected = [UInt8](repeating: 35, count: ClipCommand.laneCount)
        expected[0] = 100
        XCTAssertEqual(full.compactMap(ClipFX.init).last?.lanes.map(\.denoise), expected)
        let off = try device.run("tapkey b1\ntap SEL\nrow DENOISE\nspin ALGO -100\ntap HOME\nwait 80")
        expected[1] = 0
        XCTAssertEqual(off.compactMap(ClipFX.init).last?.lanes.map(\.denoise), expected)
        try device.run("tap SEQ\nprojsave 1 noise\nusb unplug\nwait 100\nreboot\nwait 300\nprojload 1\nwait 300\nusb plug\nwait 150")
        let restored = try device.exchange(ack, script: "wait 100")
        XCTAssertEqual(restored.compactMap(ClipFX.init).last, off.compactMap(ClipFX.init).last)
    }

    func testNativeClipSlotsAndMoreKnobsRoundTrip() throws {
        let device = try Instrument()
        defer { device.stop() }
        let start = try device.run("wait 1200\ntrack 1\ntap SEQ\nspin ALGO 9\ntap FX")
        let probe = try XCTUnwrap(start.compactMap(ClipCommand.init).first { $0.helloAcknowledgement != nil })
        let ack = try XCTUnwrap(probe.helloAcknowledgement)
        let updates = try device.exchange(ack, script: """
            tap SEL
            row reverb
            tap SEL
            tap SEL
            row TYPE
            turn ALGO 1
            tap HOME
            spin K4 -32
            press SEL
            turn SELECT 1
            release SEL
            tap FX
            tap SEL
            row delay
            tap SEL
            tap SEL
            row SMEAR
            turn ALGO 1
            tap HOME
            wait 120
            """)
        let frame = try XCTUnwrap(updates.last { [ClipFX.fullFrameSize, ClipFX.busFrameSize].contains($0.count) })
        var framer = FM1Framer()
        var decoded: [[UInt8]] = []
        for byte in frame { decoded += framer.receive([byte]) }
        let rack = try XCTUnwrap(decoded.first.flatMap(ClipFX.init))
        let lane = rack.lanes[0]
        XCTAssertTrue(lane.hasTail)
        XCTAssertEqual(lane.slots.map { $0?.id }, [16, 18, nil, nil])
        XCTAssertEqual(lane.slots[0]?.changes.last, 1)
        XCTAssertEqual(lane.slots[1]?.changes[0], 12 ^ 1) // lush S → room
        XCTAssertEqual(lane.slots[1]?.mix, 95)
        XCTAssertTrue(rack.lanes.dropFirst().allSatisfy { !$0.hasTail })
        try device.run("projsave 1 fx\nusb unplug\nwait 100\nreboot\nwait 300\nprojload 1\nwait 300\nusb plug\nwait 150")
        let recall = try device.exchange(ack, script: "wait 100")
        XCTAssertEqual(recall.compactMap(ClipFX.init).last, rack)
    }

    func testClipFXRackWireOrderRecallAndFallback() throws {
        let device = try Instrument()
        defer { device.stop() }
        let start = try device.run("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9\ntap FX\nturn SELECT -1\nspin K2 21\ntap FX")
        let probe = try XCTUnwrap(start.compactMap(ClipCommand.init).first { $0.helloAcknowledgement != nil })
        let ack = try XCTUnwrap(probe.helloAcknowledgement)
        let chosen = try device.exchange(ack, script: """
            tap SEL
            row Pitch correct
            tap SEL
            turn SELECT 1
            tap SEL
            row Compressor
            tap SEL
            spin K2 5
            turn SELECT 1
            tap SEL
            row Bell EQ
            tap SEL
            turn SELECT 1
            tap SEL
            row Doubler
            tap SEL
            wait 120
            """)
        // Match USBClips.receive: pass the firmware's bytes through the MIDI
        // framer before decoding. Direct ClipFX.init misses dropped snapshots.
        var framer = FM1Framer()
        let frames = chosen.flatMap { framer.receive($0) }
        let rack = try XCTUnwrap(frames.compactMap(ClipFX.init).last)
        XCTAssertEqual(rack.lanes[0].slots.map { $0?.id }, [28, 20, 24, 30])
        XCTAssertEqual(rack.lanes[0].slots[1]?.second, 69)
        XCTAssertEqual(rack.lanes[0].reverb, 21)

        // Feed the same settings as the phone's audio graph to the stereo renderer.
        let state = try XCTUnwrap(loom_insert_create())
        defer { loom_insert_free(state) }
        let dry = (0..<4096).map { 0.4 * sin(Float($0) * 0.071) }
        // An empty rack still runs the default take filter. Compare with
        // that exact signal, not the unprocessed recording.
        var baseline = dry, other = dry
        ClipFX.playbackDefaults.lanes[0].applyInserts(to: state)
        loom_insert_run(state, &baseline, &other, UInt32(dry.count))
        for index in [1, 0] {
            loom_insert_reset(state)
            rack.lanes[index].applyInserts(to: state)
            var left = dry, right = dry
            _ = loom_insert_run(state, &left, &right, UInt32(dry.count))
            let difference = zip(left, baseline).map { abs($0 - $1) }.max() ?? 0
            if index == 0 { XCTAssertGreaterThan(difference, 0.05) }
            else { XCTAssertEqual(difference, 0) }
        }
        let moved = try device.run("press SEL\nturn SELECT -1\nrelease SEL\ntapkey b3\ntap SEL\nrow Amp cab\ntap SEL\nwait 100")
        let reordered = try XCTUnwrap(moved.compactMap(ClipFX.init).last)
        XCTAssertEqual(reordered.lanes[0].slots, [0, 1, 3, 2].map { rack.lanes[0].slots[$0] })
        XCTAssertEqual(reordered.lanes[3].slots.compactMap { $0?.id }, [45])
        XCTAssertEqual(reordered.lanes[2], rack.lanes[2])
        try device.run("projsave 1 rack\nusb unplug\nwait 100\nreboot\nwait 300\nprojload 1\nwait 300\nusb plug\nwait 150")
        let loaded = try device.exchange(ack, script: "wait 100")
        XCTAssertEqual(loaded.compactMap(ClipFX.init).last, reordered)
    }

    func testClipBusAndPlaybackMeters() throws {
        let device = try Instrument()
        defer { device.stop() }
        let start = try device.run("wait 1200\ntrack 1\ntap SEQ\nspin ALGO 9\ntapkey b10\ntap FX\nturn PRESET 1\ntap GLO")
        let probe = try XCTUnwrap(start.compactMap(ClipCommand.init).first { $0.helloAcknowledgement != nil })
        let ack = try XCTUnwrap(probe.helloAcknowledgement)
        let edits = try device.exchange(ack, script: """
            expect page Clip_mix
            turn SELECT 1
            expect page Clip_FX_I
            turn PRESET 1
            spin K4 -30
            turn SELECT 1
            expect page Clip_FX_II
            tap SEL
            row Compressor
            tap SEL
            spin K2 5
            wait 100
            """)
        var framer = FM1Framer()
        let rack = try XCTUnwrap(edits.flatMap { framer.receive($0) }.compactMap(ClipFX.init).last)
        let bus = try XCTUnwrap(rack.bus)
        XCTAssertEqual(bus.slots.map { $0?.id }, [1, 20, nil, nil])
        XCTAssertEqual(bus.insert?.mix, 97)
        XCTAssertEqual(bus.slots[1]?.second, 69)
        XCTAssertEqual(rack.lanes.count, 11)
        XCTAssertEqual(rack.lanes[10].insert?.mix, 127)
        XCTAssertTrue(rack.lanes.prefix(10).allSatisfy { $0.insert == nil })
        let dsp = try XCTUnwrap(loom_insert_create())
        defer { loom_insert_free(dsp) }
        var left = [Float](repeating: 0, count: 1024), right = left
        right[5] = -0.5
        loom_insert_run(dsp, &left, &right, 1024)
        right[5] = 0
        loom_insert_run(dsp, &left, &right, 1024)
        XCTAssertEqual(loom_insert_peak(dsp), 0.5, accuracy: 0.001)
        XCTAssertEqual(loom_insert_peak(dsp), 0)
        bus.applyInserts(to: dsp)
        left = (0..<1024).map { 0.5 * sin(Float($0) * 0.15) }
        let dry = left
        loom_insert_run(dsp, &left, &right, 1024)
        XCTAssertNotEqual(left, dry)
        try device.run("projsave 1 bus\nusb unplug\nwait 100\nreboot\nwait 300\nprojload 1\nwait 300\nusb plug\nwait 150")
        XCTAssertEqual(try device.exchange(ack, script: "wait 100").compactMap(ClipFX.init).last, rack)
    }

    func testClipFXInsertCatalogueMixSave() throws {
        let device = try Instrument()
        defer { device.stop() }
        let start = try device.run("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9\ntap FX\nexpect page Clip_FX")
        let probe = try XCTUnwrap(start.compactMap(ClipCommand.init).first { $0.helloAcknowledgement != nil })
        let frames = try device.exchange(XCTUnwrap(probe.helloAcknowledgement), script: "turn SELECT -1\nspin K2 25\ntap FX\nturn PRESET 1\nwait 100")
        let first = try XCTUnwrap(frames.compactMap(ClipFX.init).last)
        XCTAssertEqual(first.lanes[0].insert?.id, 1)
        XCTAssertEqual(first.lanes[0].insert?.mix, 127)
        XCTAssertEqual(first.lanes[0].reverb, 25)
        let knob = try device.run("spin K1 9\nspin K4 -4\nwait 80")
        let edited = try XCTUnwrap(knob.compactMap(ClipFX.init).last)
        XCTAssertEqual(edited.lanes[0].insert?.first, 73)
        XCTAssertEqual(edited.lanes[0].insert?.mix, 123)
        try device.run("tapkey b1")
        for id: UInt8 in [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 19, 11, 12, 13, 14, 15, 16, 17] {
            let response = try device.run("turn PRESET 1\nwait 60")
            let next = try XCTUnwrap(response.compactMap(ClipFX.init).last, "catalogue ID \(id)")
            XCTAssertEqual(next.lanes[0], edited.lanes[0])
            XCTAssertEqual(next.lanes[1].insert?.id, id) // current Sketchbook renders the full delay insert too
            XCTAssertNil(next.lanes[2].insert)
        }
        let faster = try device.run("bpm 150\nwait 80")
        let both = try XCTUnwrap(faster.compactMap(ClipFX.init).last)
        XCTAssertEqual(both.lanes[0].insert?.tempo, 1500)
        try device.run("tap FX\nturn SELECT -1\ntapkey b0\nexpect knobnum2 25\nprojsave 1 insert\nusb unplug\nwait 100\nreboot\nwait 300\nprojload 1\nwait 300\nusb plug\nwait 150")
        let loaded = try device.exchange(XCTUnwrap(probe.helloAcknowledgement), script: "wait 100")
        XCTAssertEqual(loaded.compactMap(ClipFX.init).last, both)
        let dry = try device.run("track 1\ntap SEQ\nspin ALGO 9\ntap FX\nturn PRESET -1\nwait 100")
        let last = try XCTUnwrap(dry.compactMap(ClipFX.init).last)
        XCTAssertNil(last.lanes[0].insert)
        XCTAssertEqual(last.lanes[0].reverb, 25)
        XCTAssertEqual(last.lanes[1], both.lanes[1])
    }

    func testClipTempoNegotiatesAndUpdatesWithoutRetriggering() throws {
        let device = try Instrument()
        defer { device.stop() }
        func clips(_ bytes: [[UInt8]]) -> [ClipCommand] { bytes.compactMap(ClipCommand.init) }
        let setup = try clips(device.run("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9"))
        let ack = try XCTUnwrap(setup.compactMap(\.helloAcknowledgement).first)
        XCTAssertFalse(setup.contains { $0.op == .tempo })
        let info = try XCTUnwrap(setup.first { $0.op == .info })
        try device.exchange(XCTUnwrap(info.reply(.ready)))
        let rec = try XCTUnwrap(clips(device.run("press REC\nturn K2 -1\nturn K4 -1\nrelease REC\ntap REC")).first { $0.op == .record })
        try device.exchange(XCTUnwrap(rec.reply(.recording)))
        let finish = try XCTUnwrap(clips(device.run("tapkey b2\nwait 400\ntap REC")).first { $0.op == .finish })
        let preview = [Float](repeating: 0.5, count: 960).withUnsafeBufferPointer { ClipPreview(samples: $0, sampleRate: 96) }
        try device.exchange(XCTUnwrap(finish.reply(.ready, id: 71, preview: preview)), script: "wait 200")
        let negotiated = try clips(device.exchange(ack, script: "wait 150"))
        XCTAssertEqual(negotiated.first { $0.op == .tempo }?.projectTempo, 1200)
        let started = try clips(device.run("tap PLAY\nwait 100"))
        let hit = try XCTUnwrap(started.first { $0.op == .trigger })
        XCTAssertEqual(hit.takeID, 71)
        XCTAssertTrue(hit.followsTempo) // untrimmed takes still carry their recorded BPM
        // Lookahead is always on: let the scheduled start sound before changing tempo.
        let faster = try clips(device.run("wait 400\nbpm 180\nwait 100"))
        let tempo = try XCTUnwrap(faster.first { $0.op == .tempo }?.projectTempo)
        XCTAssertEqual(hit.playbackRate(at: tempo), 1.5)
        XCTAssertFalse(faster.contains { $0.op == .trigger || $0.op == .seek })
        let quiet = try clips(device.run("wait 100"))
        XCTAssertFalse(quiet.contains { $0.op == .tempo })
        try device.run("tap PLAY\nwait 80\nusb unplug\nwait 100")
        let reconnected = try clips(device.run("usb plug\nwait 150"))
        XCTAssertTrue(reconnected.contains { $0.helloAcknowledgement == ack })
        XCTAssertFalse(reconnected.contains { $0.op == .tempo })
        // The one handshake brings tempo and lookahead back on reconnect.
        // The next trigger includes the original BPM AND deadline.
        XCTAssertTrue((250...300).contains(hit.leadMS))
        try device.exchange(ack)
        try device.exchange(XCTUnwrap(reconnected.compactMap(\.helloAcknowledgement).first), script: "wait 150")
        let scheduled = try clips(device.run("tap PLAY\nwait 80"))
        let downbeat = try XCTUnwrap(scheduled.first { $0.op == .trigger })
        XCTAssertEqual(downbeat.takeID, 71)
        XCTAssertEqual(downbeat.playbackRate(at: 1800), 1.5)
        XCTAssertTrue((250...300).contains(downbeat.leadMS))
        XCTAssertFalse(try clips(device.run("wait 400")).contains { $0.op == .trigger })
    }

    func testClipsRecordEditAndReconnectThroughRealPanel() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        func command(_ op: ClipCommand.Op, in bytes: [[UInt8]]) throws -> ClipCommand {
            try XCTUnwrap(bytes.compactMap(ClipCommand.init).first { $0.op == op })
        }
        let setup = try device.run("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9\nexpect page Clips")
        let info = try command(.info, in: setup)
        XCTAssertEqual(info.takeID, 0)
        try device.exchange(XCTUnwrap(setup.compactMap(ClipCommand.init).compactMap(\.helloAcknowledgement).first))
        try device.exchange(XCTUnwrap(info.reply(.ready)))
        cable.link.pollFollow()
        try cable.pump()
        guard case .following(let kit) = cable.link.followStatus else { return XCTFail("No CLIPS context") }
        XCTAssertEqual(kit.trackName, "Clips")
        XCTAssertNil(kit.primaryKind) // Never suggest replacing T1 from the CLIPS page.
        let rec = try command(.record, in: device.run("press REC\nturn K2 -1\nturn K4 -1\nrelease REC\ntap REC"))
        try device.exchange(XCTUnwrap(rec.reply(.recording)))
        let finish = try command(.finish, in: device.run("tapkey b2\nwait 320\ntap REC"))
        XCTAssertTrue(finish.matchesCapture(rec))
        let preview = [Float](repeating: 0.5, count: 960).withUnsafeBufferPointer { ClipPreview(samples: $0, sampleRate: 96) }
        let id = 0x0eeffeed
        let take = try XCTUnwrap(finish.reply(.ready, id: id, preview: preview))
        var stale = take
        stale[7] = info.tag
        try device.exchange(stale)
        // The matching reply wins, even after a stale response with another take ID.
        let assigned = try command(.prepare, in: device.exchange(take, script: "wait 200"))
        XCTAssertEqual(assigned.takeID, id)
        // An empty lane gets its start on capture. Tapping step 1 here would erase it.
        let trim = try device.run("bpm 90\nexpect wlight1 2\ntap EDIT\nspin K1 8\nspin K2 -15\nspin K3 -22\nspin K4 8\nwait 150")
        let hit = try command(.trigger, in: trim)
        XCTAssertEqual(trim.compactMap(ClipCommand.init).filter { $0.op == .trigger }.count, 1)
        XCTAssertEqual(hit.takeID, id)
        XCTAssertEqual(hit.trim(frames: 1000, rate: 100), 100..<813) // capture BPM 120, not project BPM 90
        XCTAssertEqual(hit.volume, 78 / Float(127))
        XCTAssertEqual(hit.pan, 8 / Float(63))
        _ = try command(.stop, in: device.run("tap SEL\nexpect listopen 1\nrow START\ntap SEL"))
        XCTAssertTrue(try command(.trigger, in: device.run("tapkey w0")).sharesSlice(with: hit))
        _ = try command(.stop, in: device.run("tap SEL\ntap SEL\nexpect listopen 0"))
        try device.run("projsave 1 audio\nusb unplug\nwait 100\nreboot\nwait 300\nprojload 1\nwait 300\ntrack 1\ntap SEQ\nspin ALGO 9")
        XCTAssertTrue(try device.run("tap PLAY\nwait 80\nexpect playing 1\ntap PLAY").compactMap(ClipCommand.init).isEmpty)
        let reconnect = try device.run("usb plug\nwait 150")
        let reopened = try command(.info, in: reconnect)
        XCTAssertEqual(reopened.takeID, hit.takeID)
        try device.exchange(XCTUnwrap(reconnect.compactMap(ClipCommand.init).compactMap(\.helloAcknowledgement).first))
        try device.exchange(XCTUnwrap(reopened.reply(.missing)))
        try device.run("tapkey b1")
        let retry = try command(.info, in: device.run("tapkey b0"))
        XCTAssertEqual(retry.takeID, id)
        try device.exchange(XCTUnwrap(retry.reply(.ready, id: id, preview: preview)))
        XCTAssertTrue(try command(.trigger, in: device.run("tap PLAY\nwait 50")).sharesSlice(with: hit))
        _ = try command(.stop, in: device.run("tap PLAY\nwait 50"))
    }

    func testClipLoopRecordingSelectsByNumberWithoutLosingOtherLanes() throws {
        let device = try Instrument()
        defer { device.stop() }
        func commands(_ script: String) throws -> [ClipCommand] { try device.run(script).compactMap(ClipCommand.init) }
        let select = try commands("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9")
        XCTAssertTrue(select.contains { $0.op == .groups })
        let info = try XCTUnwrap(select.first { $0.op == .info })
        try device.exchange(XCTUnwrap(select.compactMap(\.helloAcknowledgement).first))
        try device.exchange(XCTUnwrap(info.reply(.ready)))
        // Let the COUNT edit's group probes finish before checking the armed interval.
        try device.run("press REC\nturn K2 -1\nturn K4 1\nrelease REC\nwait 500")
        let arm = try XCTUnwrap(commands("spin K3 -3\nspin K2 -8\ntap REC").first { $0.op == .armLoop })
        try device.exchange(XCTUnwrap(arm.reply(.recording)))
        XCTAssertTrue(try commands("wait 500").isEmpty)
        // The lookahead delays the first edge slightly after PLAY.
        let play = try commands("tap PLAY\nwait 2300\ntap REC")
        let edges = play.filter { $0.op == .mark }
        XCTAssertEqual(edges.map(\.argument), [1, 2, 3]) // 8 steps at 120 bpm
        XCTAssertTrue(edges.allSatisfy { $0.matchesCapture(arm) })
        let end = try XCTUnwrap(play.first { $0.op == .finish })
        XCTAssertTrue(end.matchesCapture(arm))
        let group = try XCTUnwrap(ClipGroup([71, 72, 73]))
        let result = try XCTUnwrap(end.reply(.ready, id: 72, group: group))
        var corrupt = result
        corrupt[112] = 17
        try device.exchange(corrupt)
        let saved = try device.exchange(result, script: "wait 180\ntap EDIT\nexpect page Clip_trim\nexpect title Trim")
        XCTAssertTrue(saved.compactMap(ClipCommand.init).contains { $0.op == .prepare && $0.takeID == 72 })
        let picks = try commands("tapkey w0\ntapkey w2").filter { $0.op == .pick }
        XCTAssertEqual(picks.map(\.argument), [1, 3])
        let a = try XCTUnwrap(picks.first), b = try XCTUnwrap(picks.last)
        XCTAssertFalse(try device.exchange(XCTUnwrap(a.reply(.ready, id: 71, group: group)))
            .compactMap(ClipCommand.init).contains { $0.takeID == 71 })
        let audition = try device.exchange(XCTUnwrap(b.reply(.ready, id: 73, group: group)), script: "wait 50")
        XCTAssertTrue(audition.compactMap(ClipCommand.init).contains { $0.op == .switchTake && $0.takeID == 73 })
        XCTAssertFalse(try commands("tapkey w3").contains { $0.op == .pick })
        // The former throw keys must no longer send effect messages.
        let change = try commands("key b7 down\nwait 60\ntapkey b1\nkey b7 up\nwait 60")
        XCTAssertFalse(change.contains { $0.op == .effect })
        try device.run("tap PLAY\nprojsave 1 winner\nreboot\nwait 400\nprojload 1\nwait 400")
        let reopened = try commands("tap PLAY\nwait 1100\ntap PLAY").filter { $0.op == .trigger }
        XCTAssertEqual(reopened.map(\.takeID), [73, 73]) // recorded entry on empty lane, not the audition keys
    }

    func testClipFinishAndFastLaneChangeDoNotLoseTheWinner() throws {
        let device = try Instrument()
        defer { device.stop() }
        func commands(_ script: String) throws -> [ClipCommand] { try device.run(script).compactMap(ClipCommand.init) }
        let setup = try commands("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9\nspin K3 -3\ntap EDIT\npress REC\nturn K4 1\nrelease REC\ntap REC")
        let arm = try XCTUnwrap(setup.first { $0.op == .armLoop })
        try device.exchange(XCTUnwrap(setup.compactMap(\.helloAcknowledgement).first))
        let run = try device.exchange(XCTUnwrap(arm.reply(.recording)), script: "tap PLAY\nwait 2200\ntap REC\ntapkey b1")
        let end = try XCTUnwrap(run.compactMap(ClipCommand.init).first { $0.op == .finish })
        let group = try XCTUnwrap(ClipGroup([54, 55]))
        // C2 was requested while C1 was being split on the phone.
        let done = try device.exchange(XCTUnwrap(end.reply(.ready, id: 54, group: group)), script: "wait 180").compactMap(ClipCommand.init)
        XCTAssertTrue(done.contains { $0.op == .prepare && $0.lane == 0 && $0.takeID == 54 })
        // Resolve the silent last-take lookup before C2 can own the request tag.
        let latest = try XCTUnwrap(done.first { $0.op == .pick })
        XCTAssertEqual(latest.argument, 2)
        let loaded = try device.exchange(XCTUnwrap(latest.reply(.ready, id: 55, group: group)), script: "wait 180").compactMap(ClipCommand.init)
        XCTAssertTrue(loaded.contains { $0.op == .info && $0.lane == 1 })
        XCTAssertFalse(loaded.contains { $0.op == .switchTake })
        let back = try XCTUnwrap(commands("tapkey b0").first { $0.op == .info })
        XCTAssertEqual(back.takeID, 55)
        let pick = try device.exchange(XCTUnwrap(back.reply(.ready, id: 55, group: group)), script: "expect title Trim\ntapkey w0\ntapkey b2\ntapkey b3")
        let winner = try XCTUnwrap(pick.compactMap(ClipCommand.init).first { $0.op == .pick })
        XCTAssertEqual(winner.argument, 1)
        let confirm = try device.exchange(XCTUnwrap(winner.reply(.ready, id: 54, group: group)), script: "wait 180").compactMap(ClipCommand.init)
        XCTAssertTrue(confirm.contains { $0.op == .switchTake && $0.lane == 0 && $0.takeID == 54 })
        XCTAssertTrue(confirm.contains { $0.op == .info && $0.lane == 3 })
        let hits = try commands("wait 2100\ntap PLAY").filter { $0.op == .trigger }
        XCTAssertEqual(hits.map(\.takeID), [54])
        XCTAssertEqual(hits.map(\.lane), [0])
    }

    func testClipTakeTapDuringFocusLookupBelongsOnlyToDestination() throws {
        let device = try Instrument()
        defer { device.stop() }
        func commands(_ script: String) throws -> [ClipCommand] { try device.run(script).compactMap(ClipCommand.init) }
        let setup = try commands("wait 1200\ntrack 1\ntap SEQ\nspin ALGO 9\ntap EDIT")
        let group = try XCTUnwrap(ClipGroup([71, 72, 73]))
        let empty = try XCTUnwrap(setup.first { $0.op == .info })
        let browse = try XCTUnwrap(device.exchange(XCTUnwrap(empty.reply(.ready)), script: "turn PRESET 1")
            .compactMap(ClipCommand.init).first { $0.op == .next })
        try device.exchange(XCTUnwrap(browse.reply(.ready, id: 71, group: group)), script: "wait 200\nexpect title Trim\ntapkey b1")
        let focus = try commands("tapkey b0\ntapkey w1\ntapkey w2")
        XCTAssertFalse(focus.contains { $0.op == .pick })
        let info = try XCTUnwrap(focus.first { $0.op == .info })
        let reply = try device.exchange(XCTUnwrap(info.reply(.ready, id: 71, group: group)))
        let pick = try XCTUnwrap(reply.compactMap(ClipCommand.init).first { $0.op == .pick })
        XCTAssertEqual(pick.lane, 0)
        XCTAssertEqual(pick.argument, 3)
        // A missing alternate must not lose the working take or the other keys.
        let retry = try device.exchange(XCTUnwrap(pick.reply(.missing)), script: "wait 150\ntapkey w1")
        let second = try XCTUnwrap(retry.compactMap(ClipCommand.init).first { $0.op == .pick })
        XCTAssertEqual(second.argument, 2)
        XCTAssertEqual(second.takeID, 71)
        let jump = try commands("tapkey b1\ntapkey w0")
        XCTAssertFalse(jump.contains { $0.op == .pick })
        let confirm = try device.exchange(XCTUnwrap(second.reply(.ready, id: 72, group: group)), script: "wait 100")
        let other = try XCTUnwrap(confirm.compactMap(ClipCommand.init).first { $0.op == .info && $0.lane == 1 })
        let noGroup = try device.exchange(XCTUnwrap(other.reply(.ready)))
        XCTAssertFalse(noGroup.compactMap(ClipCommand.init).contains { $0.op == .pick })
    }

    func testClipPunchLeavesTheOtherVoiceAndExistingStartsInTime() throws {
        let device = try Instrument()
        defer { device.stop() }
        func commands(_ script: String) throws -> [ClipCommand] { try device.run(script).compactMap(ClipCommand.init) }
        try device.run("wait 1200\nbpm 120\ntrack 1\ntap SEQ")
        for i in 0...1 {
            let select = i == 0 ? "spin ALGO 9" : "tapkey b\(i)"
            let info = try XCTUnwrap(commands("\(select)\nspin K3 -3\nspin K2 -8\ntapkey w0").first { $0.op == .info })
            let browse = try device.exchange(XCTUnwrap(info.reply(.ready)), script: "turn PRESET 1")
            let next = try XCTUnwrap(browse.compactMap(ClipCommand.init).first { $0.op == .next })
            try device.exchange(XCTUnwrap(next.reply(.ready, id: i + 31)), script: "wait 180")
        }
        let start = try commands("tap PLAY\nwait 180\npress REC\nturn K4 1\nturn K4 1\nrelease REC\ntap REC")
        XCTAssertEqual(start.filter { $0.op == .trigger }.map(\.takeID), [31, 32])
        let punch = try XCTUnwrap(start.first { $0.op == .armPunch })
        let during = try device.exchange(XCTUnwrap(punch.reply(.recording)), script: "wait 2050\ntap REC").compactMap(ClipCommand.init)
        XCTAssertEqual(during.filter { $0.op == .trigger }.map(\.takeID), [31, 31])
        XCTAssertEqual(during.first { $0.op == .mark }?.lane, 1)
        let end = try XCTUnwrap(during.first { $0.op == .finish })
        let group = try XCTUnwrap(ClipGroup([43, 44]))
        let after = try device.exchange(XCTUnwrap(end.reply(.ready, id: 44, group: group)), script: "wait 2040\ntap PLAY")
        XCTAssertEqual(after.compactMap(ClipCommand.init).filter { $0.op == .trigger }.map(\.takeID), [31, 44, 31, 44])
    }

    func testClipDurationKeysFollowTempoTrimWrapAndLocks() throws {
        let device = try Instrument()
        defer { device.stop() }
        func commands(_ script: String) throws -> [ClipCommand] { try device.run(script).compactMap(ClipCommand.init) }
        let info = try XCTUnwrap(commands("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9").first { $0.op == .info })
        let browse = try XCTUnwrap(device.exchange(XCTUnwrap(info.reply(.ready)), script: "turn PRESET 1")
            .compactMap(ClipCommand.init).first { $0.op == .next })
        let group = try XCTUnwrap(ClipGroup([75, 76]))
        let preview = [Float](repeating: 0.5, count: 100).withUnsafeBufferPointer { ClipPreview(samples: $0, sampleRate: 100) }
        try device.exchange(XCTUnwrap(browse.reply(.ready, id: 75, preview: preview, group: group)), script: "wait 200\nspin K3 -3")
        // One second at 120 BPM: steps 15,16 and 1–6. Touching a lock must not lengthen the span.
        try device.run("tapkey w14\nwait 100\nexpect wlight15 2\nexpect wlight16 1\nexpect wlight1 1\nexpect wlight6 1\nexpect wlight7 0")
        try device.run("tap EDIT\nexpect title Trim\nkey w1 down\nspin K1 2\nexpect knobnum1 2\nkey w1 up\ntap SEQ\nwait 80\nexpect wlight2 1\nexpect wlight7 0")
        try device.run("bpm 60\nwait 100\nexpect wlight1 1\nexpect wlight3 0\nbpm 120\nspin K2 16\ntap OCT+\nwait 80")
        try device.run("expect wlight1 1\nexpect wlight6 1\nexpect wlight7 0\ntap EDIT\nspin K2 -4\nexpect knobnum2 4")
        let pick = try XCTUnwrap(commands("expect title Trim\ntapkey w1").first { $0.op == .pick })
        let selection = try device.exchange(XCTUnwrap(pick.reply(.ready, id: 76, preview: preview, group: group)),
                                             script: "wait 200\nexpect wlight2 3\ntap SEQ\ntap EDIT\nexpect knobnum2 4\ntap SEQ\nwait 100")
        XCTAssertEqual(selection.compactMap(ClipCommand.init).first { $0.op == .trigger }?.end, 64) // legacy peer
        try device.run("expect wlight2 1\nexpect wlight3 0\nspin K4 1\nwait 80\nexpect wlight16 1\nspin K4 1\nwait 80\nexpect wlight3 0")
        try device.run("tap OCT-\nwait 100\nexpect wlight1 0\nexpect wlight2 0\nexpect wlight3 0\nexpect wlight16 1")
        // Steps shows starts and duration, not take locks. Read the lock on Trim.
        try device.run("tap EDIT\nexpect title Trim\nkey w1 down\nexpect knobnum1 2\nkey w1 up")
    }

    func testClipLiveCompReplaysBetweenStartsWithoutChangingDefault() throws {
        let device = try Instrument()
        defer { device.stop() }
        func commands(_ script: String) throws -> [ClipCommand] { try device.run(script).compactMap(ClipCommand.init) }
        let setup = try commands("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9\ntapkey b2\nspin K3 -3\ntapkey w0\ntapkey w8")
        let info = try XCTUnwrap(setup.last { $0.op == .info })
        let browse = try XCTUnwrap(device.exchange(XCTUnwrap(info.reply(.ready)), script: "turn PRESET 1")
            .compactMap(ClipCommand.init).first { $0.op == .next })
        let group = try XCTUnwrap(ClipGroup([51, 52, 53]))
        let preview = [Float](repeating: 0.5, count: 100).withUnsafeBufferPointer { ClipPreview(samples: $0, sampleRate: 100) }
        try device.exchange(XCTUnwrap(browse.reply(.ready, id: 52, preview: preview, group: group)), script: "wait 200")
        // The playhead unwinds the interior keys but leaves boundaries visible.
        try device.run("tap PLAY\nwait 380\nexpect wlight1 2\nexpect wlight2 0\nexpect wlight7 1\ntap PLAY\nwait 100\nexpect wlight2 1")
        // A held step can change the launch take without deleting the start.
        try device.run("tap EDIT\nexpect title Trim\nkey w0 down\nspin K1 1\nkey w0 up\nwait 80\nexpect lanes 3")
        let play = try commands("tap PLAY\nwait 240\nkey b2 down\ntapkey w2\nkey b2 up\nwait 160\nkey b2 down\ntapkey w0\nkey b2 up")
        XCTAssertFalse(play.contains { $0.op == .pick || $0.op == .effect || $0.op == .trigger })
        let changes = play.filter { $0.lockedTake != nil }
        XCTAssertEqual(changes.map(\.op), [.takeStart, .takeLock, .takeLock])
        XCTAssertEqual(changes.compactMap(\.lockedTake), [1, 3, 1])
        XCTAssertTrue(changes.allSatisfy { $0.lane == 2 && $0.takeID == 52 && $0.argument == 100 })
        try device.run("tap PLAY")
        // A normal EDIT selection changes the default, not any of those three boundaries.
        let pick = try XCTUnwrap(commands("tapkey w2").first { $0.op == .pick })
        XCTAssertEqual(pick.argument, 3)
        try device.exchange(XCTUnwrap(pick.reply(.ready, id: 53, preview: preview, group: group)), script: "wait 200")
        try device.run("projsave 1 comp\nreboot\nwait 400\nprojload 1\nwait 400")
        let replay = try commands("tap PLAY\nwait 1600\ntap PLAY").filter { $0.lockedTake != nil || $0.op == .trigger }
        XCTAssertEqual(replay.map(\.op), [.takeStart, .takeLock, .takeLock, .trigger])
        XCTAssertEqual(replay.map { $0.playbackID(in: group) }, [51, 53, 51, 53])
        XCTAssertTrue(replay.allSatisfy { $0.lane == 2 && $0.takeID == 53 })
    }

    func testClipEditMenuRemovesTakeAndClearsOnlyItsAssignment() throws {
        let device = try Instrument()
        defer { device.stop() }
        func commands(_ script: String) throws -> [ClipCommand] { try device.run(script).compactMap(ClipCommand.init) }
        let setup = try commands("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9")
        let info = try XCTUnwrap(setup.first { $0.op == .info })
        try device.exchange(XCTUnwrap(setup.compactMap(\.helloAcknowledgement).first))
        let next = try XCTUnwrap(device.exchange(XCTUnwrap(info.reply(.ready)), script: "turn PRESET 1")
            .compactMap(ClipCommand.init).first { $0.op == .next })
        let group = try XCTUnwrap(ClipGroup([41, 42, 43]))
        try device.exchange(XCTUnwrap(next.reply(.ready, id: 42, group: group)), script: "wait 180\ntapkey w0\ntap EDIT\nexpect page Clip_trim\nexpect title Trim\nkey w0 down\nspin K1 2\nkey w0 up\nexpect lanes 3\nexpect title Trim\ntap SEL")
        XCTAssertFalse(try commands("row Remove Take 2\ntap SEL\ntap HOME").contains { $0.op == .removeTake })
        let removal = try XCTUnwrap(commands("row Remove Take 2\ntap SEL\ntap SEL").first { $0.op == .removeTake })
        XCTAssertEqual(removal.takeID, 42)
        XCTAssertEqual(removal.argument, 2)
        XCTAssertEqual(removal.removalCount, 3)
        let edited = try XCTUnwrap(ClipGroup([51, 53]))
        let changed = try device.exchange(XCTUnwrap(removal.reply(.ready, id: 53, group: edited)),
            script: "wait 180\nexpect lanes 2\ntap SEL\nrow Clear Clip C1\ntap SEL\ntap SEL\nwait 180\nexpect lanes 1")
        let assignments = changed.compactMap(ClipCommand.init).filter { $0.op == .prepare && $0.lane == 0 }
        XCTAssertEqual(assignments.map(\.takeID), [53, 0])
        try device.run("undo\nwait 180\nexpect lanes 2")
    }

    /// CLIPS undo held by Sketchbook's ClipRows, not the firmware's stand-in.
    func testClipUndoRowsLiveInSketchbook() throws {
        let device = try Instrument()
        defer { device.stop() }
        var rows = ClipRows()
        var swaps = 0
        // Answer every CL_ROWS frame the way USBClips does, including frames in the answers' output.
        func phone(_ out: [[UInt8]]) throws -> [[UInt8]] {
            var all = out, queue = out
            while !queue.isEmpty {
                let frame = queue.removeFirst()
                if ClipRows.matches(frame) && frame[6] == 2 { swaps += 1 }
                for answer in rows.receive(frame) {
                    let more = try device.exchange(answer)
                    all += more
                    queue += more
                }
            }
            return all
        }
        func commands(_ script: String) throws -> [ClipCommand] { try phone(device.run(script)).compactMap(ClipCommand.init) }
        let setup = try commands("phone_rows off\nwait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9\ntapkey b3\nspin K3 -3\ntapkey w0")
        let ack = try XCTUnwrap(setup.compactMap(\.helloAcknowledgement).first)
        rows.reset()
        let info = try XCTUnwrap(setup.last { $0.op == .info })
        _ = try phone(device.exchange(ack, script: "wait 100"))
        let browse = try XCTUnwrap(phone(device.exchange(XCTUnwrap(info.reply(.ready)), script: "turn PRESET 1"))
            .compactMap(ClipCommand.init).first { $0.op == .next })
        let group = try XCTUnwrap(ClipGroup(Array(31...46)))
        _ = try phone(device.exchange(XCTUnwrap(browse.reply(.ready, id: 31, group: group)), script: "wait 200"))
        _ = try phone(device.run("tap EDIT\nexpect title Trim\nkey w15 down\nspin K1 16\nkey w15 up\nwait 400\nexpect lanes 3"))
        _ = try phone(device.run("wait 1100\nkey w15 down\nspin K1 -16\nkey w15 up\nwait 400\nexpect lanes 2"))
        _ = try phone(device.run("undo"))
        _ = try phone(device.run("wait 50\nexpect lanes 3\nredo"))
        _ = try phone(device.run("wait 50\nexpect lanes 2\nundo"))
        _ = try phone(device.run("wait 50\nexpect lanes 3"))
        XCTAssertEqual(swaps, 3)
        // A swap for a snapshot Sketchbook never saw: the FM-1 keeps its CLIPS rows.
        rows.reset()
        _ = try phone(device.run("redo"))
        _ = try phone(device.run("wait 50\nexpect lanes 3"))
    }

    func testClipLockPastStep64UndoClearAndSceneCopy() throws {
        let device = try Instrument()
        defer { device.stop() }
        func commands(_ script: String) throws -> [ClipCommand] { try device.run(script).compactMap(ClipCommand.init) }
        // Only legacy Local patterns copy their rows rather than sharing a reference.
        let setup = try commands("wait 1200\nlegacyclips\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9\ntapkey b3\nspin K3 -3\ntapkey w0")
        let info = try XCTUnwrap(setup.last { $0.op == .info })
        // CLIPS undo needs the current Sketchbook (the host stands in for its ClipRows).
        try device.exchange(XCTUnwrap(setup.compactMap(\.helloAcknowledgement).first))
        let browse = try XCTUnwrap(device.exchange(XCTUnwrap(info.reply(.ready)), script: "turn PRESET 1")
            .compactMap(ClipCommand.init).first { $0.op == .next })
        let group = try XCTUnwrap(ClipGroup(Array(31...46)))
        try device.exchange(XCTUnwrap(browse.reply(.ready, id: 31, group: group)), script: "wait 200\nspin K4 1\npress HOME\nspin K2 240\nrelease HOME\nexpect knobnum2 256")
        try device.run(String(repeating: "tap OCT+\n", count: 15) + "tap EDIT\nexpect title Trim\nkey w15 down\nspin K1 16\nkey w15 up\nexpect lanes 3")
        // Start a separate gesture outside the arrangement editor's 1 s undo grouping window.
        try device.run("wait 1100\nkey w15 down\nspin K1 -16\nkey w15 up\nexpect lanes 2\nundo\nwait 50\nexpect lanes 3\nredo\nwait 50\nexpect lanes 2\nundo\nwait 50\nexpect lanes 3")
        try device.run("tap SEQ\ntap HOME\ntap SEL\nrow COPY SCENE\ntap SEL\ntapkey w1\nwait 100\nexpect scene 2\nexpect lanes 3")
        // The scene owns all three rows: the pattern, its Local kit and the late take lock.
        try device.run("tap SEL\nrow PASTE SCENE\ntap SEL\nwait 100\nexpect lanes 6\nundo\nwait 50\nexpect lanes 3\nredo\nwait 50\nexpect lanes 6")
        try device.run("projsave 1 ending\nreboot\nwait 400\nprojload 1\nwait 400\nexpect scene 2")
        // 16 bars at 120 BPM, plus the linked 300 ms start delay.
        let all = try commands("tap PLAY\nwait 32550\ntap PLAY")
        let play = all.filter { $0.op == .trigger || $0.lockedTake != nil }
        XCTAssertEqual(play.map(\.op), [.trigger, .takeLock, .trigger])
        XCTAssertEqual(play.map { $0.playbackID(in: group) }, [31, 46, 31])
        XCTAssertEqual(play.map(\.lane), [3, 3, 3])
    }

    func testPartnerCuesAndAppendsWithoutRepreparingTheWholeKit() throws {
        let device = try Instrument()
        defer { device.stop() }
        let setup = try device.run("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9").compactMap(ClipCommand.init)
        let info = try XCTUnwrap(setup.first { $0.op == .info })
        try device.exchange(XCTUnwrap(setup.compactMap(\.helloAcknowledgement).first))
        let next = try XCTUnwrap(device.exchange(XCTUnwrap(info.reply(.ready)), script: "turn PRESET 1")
            .compactMap(ClipCommand.init).first { $0.op == .next })
        let play = try device.exchange(XCTUnwrap(next.reply(.ready, id: 42)), script:
            "wait 1200\nspin K3 -3\ntapkey w0\npress HOME\ntapkey w4\nrelease HOME\nwait 250\ntap PLAY\nwait 50\ntap PLAY")
        let cues = play.filter { ClipCommand($0)?.op.isPositioned == true }
        XCTAssertEqual(cues.map(\.count), [28, 28])
        XCTAssertEqual(cues.compactMap(ClipCommand.init).map(\.op), [.preview, .seek])
        for wire in cues {
            XCTAssertEqual(Frame.number(wire[23..<25]), 8)
            XCTAssertEqual(Frame.number(wire[25..<27]), 1200)
            XCTAssertEqual(ClipCommand(wire)?.playbackOffset(frames: 44_100), 22_050)
        }
        let rec = try device.run("press REC\nturn K4 -1\nrelease REC\nspin K2 -8\ntap PLAY\nwait 200\ntap REC")
        let arm = try XCTUnwrap(rec.compactMap(ClipCommand.init).first { $0.latchedCycle })
        let capture = try device.exchange(XCTUnwrap(arm.reply(.recording)), script: "wait 1350\ntap REC")
        var passes = ClipPasses()
        let edges = capture.filter { ClipCommand($0)?.op == .mark }
        XCTAssertEqual(edges.map(\.count), [24, 18])
        for (index, edge) in edges.enumerated() {
            XCTAssertTrue(passes.mark(try XCTUnwrap(ClipCommand(edge)), capture: arm, frame: index * 44_100))
        }
        let finish = try XCTUnwrap(capture.compactMap(ClipCommand.init).first { $0.op == .finish })
        let after = try device.exchange(XCTUnwrap(finish.reply(.ready, id: 42, group: ClipGroup([42, 43]))),
            script: "wait 300\ntap PLAY\ntap EDIT\nexpect title Trim\nwait 150\ntapkey w1").compactMap(ClipCommand.init)
        XCTAssertFalse(after.contains { $0.op == .prepare })
        XCTAssertEqual(after.first { $0.op == .pick }?.argument, 2)
    }

    func testAutoMidPlayAddsAnAlignedSiblingWithoutMovingTheStart() throws {
        let device = try Instrument()
        defer { device.stop() }
        let setup = try device.run("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9").compactMap(ClipCommand.init)
        let info = try XCTUnwrap(setup.first { $0.op == .info })
        try device.exchange(XCTUnwrap(setup.compactMap(\.helloAcknowledgement).first))
        let next = try XCTUnwrap(device.exchange(XCTUnwrap(info.reply(.ready)), script: "turn PRESET 1")
            .compactMap(ClipCommand.init).first { $0.op == .next })
        let play = try device.exchange(XCTUnwrap(next.reply(.ready, id: 42)), script:
            "wait 200\npress REC\nturn K4 -1\nrelease REC\nspin K2 -8\nspin K3 -2\ntapkey w2\ntap PLAY\nwait 750\ntap REC")
        let arm = try XCTUnwrap(play.compactMap(ClipCommand.init).first { $0.alignedAuto })
        XCTAssertEqual(arm.takeID, 42)
        let capture = try device.exchange(XCTUnwrap(arm.reply(.recording)), script: "wait 620\ntap REC\nexpect playing 1\nexpect knobnum2 8")
            .compactMap(ClipCommand.init)
        let edge = try XCTUnwrap(capture.first { $0.op == .mark })
        var passes = ClipPasses()
        XCTAssertTrue(passes.mark(edge, capture: arm, frame: 0))
        let chunks = try passes.chunks(for: 0..<4400, rate: 44_100)
        // The linked transport starts 300 ms late (seq.c clip pre-roll), so REC lands one eighth into the cycle.
        XCTAssertEqual(chunks.map(\.count), [11_025, 4_400, 72_775])
        XCTAssertEqual(chunks.map(\.source), [nil, 0, nil])
        let finish = try XCTUnwrap(capture.first { $0.op == .finish })
        let after = try device.exchange(XCTUnwrap(finish.reply(.ready, id: 42, group: ClipGroup([42, 43]))),
            script: "wait 2000\ntap PLAY\ntap EDIT\nexpect title Trim\nwait 150\nexpect wlight2 2\ntapkey w1").compactMap(ClipCommand.init)
        XCTAssertEqual(after.filter { $0.op == .trigger }.map(\.takeID), [42])
        XCTAssertEqual(after.first { $0.op == .pick }?.argument, 2)
    }

    func testClipPunchCapturesNextStepAndRepeatsAtThatPhase() throws {
        let device = try Instrument()
        defer { device.stop() }
        func commands(_ script: String) throws -> [ClipCommand] { try device.run(script).compactMap(ClipCommand.init) }
        let setup = try commands("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9\ntapkey b1\nspin K3 -3\nspin K2 -8\ntap PLAY\nwait 200\npress REC\nturn K4 1\nturn K4 1\nrelease REC\ntap REC")
        let arm = try XCTUnwrap(setup.first { $0.op == .armPunch })
        XCTAssertEqual(arm.lane, 1)
        // Stay on C1: switching lanes now requests a recording handoff.
        let msgs = try device.exchange(XCTUnwrap(arm.reply(.recording)), script: "tapkey b1\nwait 1250\ntap PLAY\nwait 80").compactMap(ClipCommand.init)
        let edges = msgs.filter { $0.op == .mark }
        XCTAssertEqual(edges.map(\.argument), [1, 2])
        XCTAssertTrue(edges.allSatisfy { $0.matchesCapture(arm) })
        let end = try XCTUnwrap(msgs.first { $0.op == .finish })
        let group = try XCTUnwrap(ClipGroup([301, 302]))
        try device.exchange(XCTUnwrap(end.reply(.ready, id: 301, group: group)), script: "wait 200")
        XCTAssertFalse(try commands("tap PLAY\nwait 80").contains { $0.op == .trigger })
        XCTAssertEqual(try commands("wait 850").filter { $0.op == .trigger }.map(\.takeID), [301])
        XCTAssertEqual(try commands("wait 1000\ntap PLAY").filter { $0.op == .trigger }.map(\.takeID), [301])
    }

    func testClipPunchSwitchBeforeFirstEdgeCancelsOriginalLane() throws {
        let device = try Instrument()
        defer { device.stop() }
        let setup = try device.run("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9\ntapkey b1\nspin K3 -3\nspin K2 -8\ntap PLAY\nwait 200\npress REC\nturn K4 1\nturn K4 1\nrelease REC\ntap REC")
        let arm = try XCTUnwrap(setup.compactMap(ClipCommand.init).first { $0.op == .armPunch })
        let msgs = try device.exchange(XCTUnwrap(arm.reply(.recording)), script: "tapkey b3\nwait 1250\nexpect playing 0").compactMap(ClipCommand.init)
        XCTAssertTrue(msgs.contains { $0.op == .cancel && $0.matchesCapture(arm) && $0.lane == 1 })
        XCTAssertFalse(msgs.contains { $0.op == .mark || $0.op == .finish })
    }

    func testClipStopBeforeDownbeatClosesArmedMicEvenWithPermissionPending() throws {
        let device = try Instrument()
        defer { device.stop() }
        func commands(_ script: String) throws -> [ClipCommand] { try device.run(script).compactMap(ClipCommand.init) }
        try device.run("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9")
        try device.run("press REC\nturn K4 1\nrelease REC")
        for acknowledged in [false, true] {
            let arm = try XCTUnwrap(commands("tap PLAY\nwait 250\ntap REC").first { $0.op == .armLoop })
            if acknowledged { try device.exchange(XCTUnwrap(arm.reply(.recording))) }
            let stop = try commands("wait 180\ntap PLAY\nwait 100")
            XCTAssertTrue(stop.contains { $0.op == .cancel && $0.matchesCapture(arm) })
            XCTAssertFalse(stop.contains { $0.op == .finish || $0.op == .mark })
            try device.exchange(XCTUnwrap(arm.reply(.recording)))
            XCTAssertFalse(try commands("tap PLAY\nwait 180\ntap PLAY").contains { $0.op == .mark })
        }
    }

    func testClipLoopArmsAtDownbeatCancelsAndCapsAtSixteen() throws {
        let device = try Instrument()
        defer { device.stop() }
        func commands(_ script: String) throws -> [ClipCommand] { try device.run(script).compactMap(ClipCommand.init) }
        let setup = try commands("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9\ntap PLAY\nwait 200\npress REC\nturn K4 1\nrelease REC\ntap REC")
        let arm = try XCTUnwrap(setup.first { $0.op == .armLoop })
        try device.exchange(XCTUnwrap(arm.reply(.recording)))
        let cancel = try commands("wait 600\ntap REC\nexpect playing 1")
        XCTAssertFalse(cancel.contains { $0.op == .mark })
        XCTAssertTrue(cancel.contains { $0.op == .cancel && $0.matchesCapture(arm) })
        let second = try XCTUnwrap(commands("tap PLAY\npress REC\nturn K2 -1\nrelease REC\nspin K3 -3\nspin K2 -15\ntap REC").first { $0.op == .armLoop })
        let msgs = try device.exchange(XCTUnwrap(second.reply(.recording)), script: "tap PLAY\nwait 2400").compactMap(ClipCommand.init)
        XCTAssertEqual(msgs.filter { $0.op == .mark }.map(\.argument), Array(1...16))
        XCTAssertEqual(msgs.filter { $0.op == .finish }.count, 1)
    }

    func testClipVerseCuesOnceAcrossRepeatsAndScenesThenRearms() throws {
        let device = try Instrument()
        defer { device.stop() }
        func commands(_ script: String) throws -> [ClipCommand] {
            try device.run(script).compactMap(ClipCommand.init)
        }
        // Select P2 in both scenes. Switching to a different pattern would end the verse.
        let info = try XCTUnwrap(commands("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9\nturn K1 1").last { $0.op == .info })
        try device.exchange(XCTUnwrap(info.reply(.ready)), script: "wait 50")
        let browse = try XCTUnwrap(commands("turn PRESET 1").first { $0.op == .next })
        try device.exchange(XCTUnwrap(browse.reply(.ready, id: 511)), script: "wait 50\nspin K4 3\ntapkey w0\ntapkey w8")
        try device.run("tap HOME\ntapkey w1\nwait 100\nexpect scene 2\ntrack 1\ntap SEQ\nspin ALGO 9\nturn K1 1")
        try device.run("tap HOME\ntapkey w0\nwait 100\nexpect scene 1\nprojsave 1 song\nreboot\nwait 400\nprojload 1\nwait 400")
        let starts = try commands("tap PLAY\nwait 4250").filter { $0.op == .trigger }
        XCTAssertEqual(starts.map(\.mode), [.verse])
        let transition = try commands("tap HOME\ntapkey w1\nwait 4300\nexpect scene 2")
        XCTAssertFalse(transition.contains { $0.op == .trigger })
        XCTAssertEqual(transition.filter { $0.op == .stop }.map(\.lane), [1])
        let stop = try XCTUnwrap(commands("tap PLAY\nwait 90").first { $0.op == .stop })
        XCTAssertEqual(stop.lane, 0)
        XCTAssertEqual(try commands("tap PLAY\nwait 150\ntap PLAY").filter { $0.op == .trigger }.map(\.takeID), [511])
    }

    func testRollingNegotiationAndCancellationThroughRealPanel() throws {
        let device = try Instrument()
        defer { device.stop() }
        let setup = try device.run("wait 1200\nbpm 120\ntrack 1\ntap SEQ\nspin ALGO 9\nspin K3 -3").compactMap(ClipCommand.init)
        let info = try XCTUnwrap(setup.first { $0.op == .info })
        let browse = try device.exchange(XCTUnwrap(info.reply(.ready)), script: "turn PRESET 1")
        let next = try XCTUnwrap(browse.compactMap(ClipCommand.init).first { $0.op == .next })
        let steps = (0..<16).map { "tapkey w\($0)" }.joined(separator: "\n")
        try device.exchange(XCTUnwrap(next.reply(.ready, id: 42)), script: steps + "\nwait 1200")
        let probe = try XCTUnwrap(setup.first { $0.helloAcknowledgement != nil })
        try device.exchange(XCTUnwrap(probe.helloAcknowledgement), script: "wait 100")
        func starts() throws -> [ClipCommand] {
            try device.run("tap PLAY\nwait 90").compactMap(ClipCommand.init).filter { $0.op == .trigger }
        }
        let burst = try starts()
        XCTAssertGreaterThanOrEqual(burst.count, 2)
        XCTAssertEqual(burst.map(\.takeID), Array(repeating: 42, count: burst.count))
        XCTAssertTrue(burst.allSatisfy { (1...500).contains($0.leadMS) })
        var queue = ClipLaunchQueue()
        for hit in burst { queue.receive(hit, received: 1) }
        var draining = queue
        for hit in burst { XCTAssertEqual(draining.take(for: hit)?.leadMS, hit.leadMS) }
        let stop = try device.run("tap PLAY\nwait 650").compactMap(ClipCommand.init)
        let end = try XCTUnwrap(stop.firstIndex { $0.op == .stop })
        for command in stop[end...] { queue.receive(command, received: 1.1) }
        XCTAssertTrue(queue.pending.isEmpty)
    }

    func testElevenClipLanesRoundTripThroughPhoneBackup() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        let setup = try device.run("wait 1200\ntrack 1\ntap SEQ\nspin ALGO 9").compactMap(ClipCommand.init)
        let probe = try XCTUnwrap(setup.first { $0.helloAcknowledgement != nil })
        let ack = try XCTUnwrap(probe.helloAcknowledgement)
        let full = try device.exchange(ack, script: "wait 200")
        XCTAssertTrue(full.contains { [ClipFX.fullFrameSize, ClipFX.busFrameSize].contains($0.count) && ClipFX($0) != nil })
        for lane in 0..<ClipCommand.laneCount {
            let select = lane == 0 ? setup : try device.run("tapkey b\(lane)").compactMap(ClipCommand.init)
            let info = try XCTUnwrap(select.first { $0.op == .info })
            XCTAssertEqual(info.lane, lane)
            let browse = try device.exchange(XCTUnwrap(info.reply(.ready)), script: "wait 50\nturn PRESET 1")
            let next = try XCTUnwrap(browse.compactMap(ClipCommand.init).first { $0.op == .next })
            try device.exchange(XCTUnwrap(next.reply(.ready, id: 101 + lane)), script: "wait 150\ntapkey w0")
        }
        let change = try device.run("tap EDIT\nexpect title Trim\ntap SEL\nrow DENOISE\nspin ALGO 100\ntap HOME\nwait 200")
        let mix = try XCTUnwrap(change.compactMap(ClipFX.init).last)
        XCTAssertTrue(mix.lanes.dropLast().allSatisfy { $0.denoise == 35 })
        XCTAssertEqual(mix.lanes.last?.denoise, 100)
        try device.run("tap SEQ\nprojsave 1 kit\nwait 200")
        try cable.connect()
        let kit = try XCTUnwrap(cable.saved.first { $0.sourceSlot == 1 })
        try device.run("tapkey b10\ntapkey w0\nwait 100") // remove C11's start before recall
        try cable.send(kit)
        try device.run("wait 300")
        let hits = try device.run("tap PLAY\nwait 200\ntap PLAY").compactMap(ClipCommand.init).filter { $0.op == .trigger }
        XCTAssertEqual(hits.map(\.lane), Array(0...10))
        XCTAssertEqual(hits.map(\.takeID), Array(101...111))
    }

    func testClipKitChordsPerSceneCyclesAndUndo() throws {
        let device = try Instrument()
        defer { device.stop() }
        // Exercise scene-private Local kits as stored in older projects.
        let hello = try device.run("wait 1200\nlegacyclips\nbpm 120\ntrack 1\ntap SEQ").compactMap(ClipCommand.init)
        // CLIPS undo needs the current Sketchbook (the host stands in for its ClipRows).
        try device.exchange(XCTUnwrap(hello.compactMap(\.helloAcknowledgement).first))
        let ids = [101, 101, 102, 103]
        for lane in ids.indices {
            let select = try device.run(lane == 0 ? "spin ALGO 9" : "tapkey b\(lane)").compactMap(ClipCommand.init)
            let info = try XCTUnwrap(select.first { $0.op == .info })
            let browse = try device.exchange(XCTUnwrap(info.reply(.ready)), script: "wait 40\nturn PRESET 1").compactMap(ClipCommand.init)
            let next = try XCTUnwrap(browse.first { $0.op == .next })
            XCTAssertEqual(next.lane, lane)
            try device.exchange(XCTUnwrap(next.reply(.ready, id: ids[lane])), script: "wait 60\nspin K3 -3\ntapkey w0")
            if lane == 1 { try device.run("spin K4 1\ntap OCT+\ntapkey w2\ntap OCT-") }
            if lane == 3 { try device.run("spin K4 2") }
        }
        func hits(_ script: String) throws -> [ClipCommand] {
            try device.run(script).compactMap(ClipCommand.init).filter { $0.op == .trigger }
        }
        let chord = try hits("tap PLAY\nwait 50")
        XCTAssertEqual(chord.map(\.lane), [0, 1, 2, 3])
        XCTAssertEqual(chord.map(\.takeID), ids)
        XCTAssertEqual(chord.map(\.mode), [.once, .loop, .once, .reverse])
        // Linked to the current Sketchbook, triggers leave 300 ms ahead of the beat.
        XCTAssertEqual(try hits("wait 1800").map(\.lane), [0, 2, 3])
        XCTAssertEqual(try hits("wait 450").map(\.lane), [1])
        let scene2 = try device.run("tap PLAY\nwait 70\ntap HOME\ntapkey w1\nwait 100\nexpect scene 2\ntrack 1\ntap SEQ\nspin ALGO 9\ntapkey b0").compactMap(ClipCommand.init)
        let local = try XCTUnwrap(scene2.last { $0.op == .info && $0.lane == 0 })
        XCTAssertEqual(local.takeID, 0)
        let browse = try device.exchange(XCTUnwrap(local.reply(.ready)), script: "wait 40\nturn PRESET 1").compactMap(ClipCommand.init)
        let next = try XCTUnwrap(browse.first { $0.op == .next })
        // Keep the new start separate from the assignment for undo.
        try device.exchange(XCTUnwrap(next.reply(.ready, id: 104)), script: "wait 1100\ntapkey w0")
        let solo = try hits("tap PLAY\nwait 50\ntap PLAY")
        XCTAssertEqual(solo.map(\.lane), [0])
        XCTAssertEqual(solo.map(\.takeID), [104])
        try device.run("press HOME\ntap REC\nrelease HOME\nwait 150")
        XCTAssertTrue(try hits("tap PLAY\nwait 50\ntap PLAY").isEmpty)
        try device.run("press HOME\nturn PRESET -1\nrelease HOME\nwait 120\nexpect scene 1")
        XCTAssertEqual(try hits("tap PLAY\nwait 50\ntap PLAY").map(\.takeID), ids)
    }

    func testClipStepsLoopIndependentlyPastOldClockWrap() throws {
        let device = try Instrument()
        defer { device.stop() }
        let lengths = [13, 65, 73, 256], starts = [0, 64, 72, 255]
        try device.run("wait 1200\nbpm 120\ntrack 1\ntap SEQ")
        for lane in lengths.indices {
            let select = try device.run(lane == 0 ? "spin ALGO 9" : "tapkey b\(lane)").compactMap(ClipCommand.init)
            let info = try XCTUnwrap(select.first { $0.op == .info })
            XCTAssertEqual(info.lane, lane)
            let take = try device.exchange(XCTUnwrap(info.reply(.ready)), script: "wait 50\nturn PRESET 1")
            let next = try XCTUnwrap(take.compactMap(ClipCommand.init).first { $0.op == .next })
            let pages = String(repeating: "tap OCT+\n", count: starts[lane] / 16)
            try device.exchange(XCTUnwrap(next.reply(.ready, id: 100 + lane)), script: """
                wait 60
                spin K3 -3
                press HOME
                spin K2 \(lengths[lane] - 16)
                release HOME
                \(pages)tapkey w\(starts[lane] % 16)
                expect knobnum2 \(lengths[lane])
                """)
        }
        try device.run("projsave 1 cycles\nreboot\nwait 400\nprojload 1\nwait 300\nexpect tempo 120")
        // Check every 125 ms downbeat, including simultaneous starts, step 256,
        // and the point where the old 16/32/48/64 clock restarted at tick 192.
        for tick in 0...256 {
            let messages = try device.run(tick == 0 ? "tap PLAY\nwait 30" : "wait 125")
            let hits = messages.compactMap(ClipCommand.init).filter { $0.op == .trigger }
            let expected = lengths.indices.filter { tick % lengths[$0] == starts[$0] }
            XCTAssertEqual(hits.map(\.lane), expected, "tick \(tick)")
            XCTAssertEqual(hits.map(\.takeID), expected.map { 100 + $0 }, "tick \(tick)")
        }
    }

    func testLiveFollowChangesPageEngineAndTrackDuringPlayback() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        try device.run("wait 300\ntrack 2\nknob 2 engine knit\ntap EDIT\nwait 60")
        let knit = try cable.capture(.preset)
        try device.run("knob 2 engine rayon\nwait 60")
        let rayon = try cable.capture(.preset)
        try device.run("tap PLAY\nwait 120\nexpect playing 1")
        let start = ProcessInfo.processInfo.systemUptime
        cable.link.pollFollow(at: start)
        try cable.pump()
        guard case .following(let edit) = cable.link.followStatus else { return XCTFail("No context") }
        XCTAssertEqual(edit.area, .edit)
        XCTAssertEqual(edit.page, "Engine")
        XCTAssertEqual(edit.track, 2)
        XCTAssertEqual(edit.engineName, "Rayon")
        XCTAssertEqual([knit, rayon].filter(edit.matches).map(\.id), [rayon.id])
        try device.run("track 3\nknob 3 engine kit\ntap SEQ\nwait 60\nexpect playing 1")
        cable.link.pollFollow(at: start + 1)
        try cable.pump()
        guard case .following(let steps) = cable.link.followStatus else { return XCTFail("No sequence context") }
        XCTAssertEqual(steps.page, "Steps")
        XCTAssertEqual(steps.track, 3)
        XCTAssertEqual(steps.engineName, "Kit")
        XCTAssertEqual(steps.primaryKind, .sequence)
        try device.run("expect playing 1\nexpect ask 0")
    }

    func testSaveCurrentFollowSequenceOnUSBAndBluetooth() throws {
        for wireless in [false, true] {
            let device = try Instrument(), cable = Cable(device, bluetooth: wireless)
            defer { device.stop() }
            try device.run("wait 1300\ntrack 2\ntap SEQ\nstep 2 1 1 60 100\nwait 60")
            if wireless {
                try device.run("usb unplug\nble connect")
                var probe = BluetoothProbe()
                XCTAssertTrue(probe.accept(try XCTUnwrap(device.exchange(probe.request, bluetooth: true).first)))
            }
            cable.link.pollFollow()
            try cable.pump()
            guard case .following(let context) = cable.link.followStatus else { return XCTFail("No sequence context") }
            XCTAssertEqual(context.primaryKind, .sequence)
            XCTAssertEqual(context.track, 2)

            let first = try cable.capture(.sequence)
            try device.run("expect ask 0\nexpect note 2 1 1 60\nstep 2 1 1 64 100\nwait 60")
            let edited = try cable.capture(.sequence)
            cable.link.requestPreviewSound(in: context)
            try cable.pump()
            guard case .previewSound(.preset(let sound)) = cable.link.consumeStatus() else {
                return XCTFail("Missing current instrument")
            }
            XCTAssertEqual(sound.project[16], context.engine)
            let pcm = try PresetAudition.render(sound, sequence: first)
            XCTAssertTrue(pcm.contains { abs($0) > 0.001 })
            XCTAssertTrue(pcm.allSatisfy { $0.isFinite && abs($0) <= 0.551 })
            XCTAssertFalse(try PresetAudition.render(sound, sequence: edited) == pcm)
            XCTAssertTrue(context.matches(edited))
            XCTAssertNotEqual(first.id, edited.id)
            XCTAssertNotEqual(first.project, edited.project)
            try device.run("expect ask 0\nexpect note 2 1 1 64\nexpect store_tries 0")
            try device.run("track 1\nwait 60")
            cable.link.requestPreviewSound(in: context)
            try cable.pump()
            guard case .failed(.target) = cable.link.status else { return XCTFail("Stale track accepted") }
            cable.link.requestPreviewSound()
            try cable.pump()
            guard case .previewSound(.preset(let other)) = cable.link.status else { return XCTFail("Missing track 1") }
            XCTAssertNotEqual(sound.project[16], other.project[16])
            XCTAssertFalse(try PresetAudition.render(other, sequence: first) == pcm)
            XCTAssertEqual(cable.saved.map(\.id), [first.id, edited.id])
        }
    }

    func testCurrentDrumKitPreviewOnUSBAndBluetooth() throws {
        for wireless in [false, true] {
            let device = try Instrument(), cable = Cable(device, bluetooth: wireless)
            defer { device.stop() }
            try device.run("wait 1300\ntrack 3\nknob 3 engine kit\ntap SEQ\nwait 100\nhits 3 1 1 x...x...\nhits 3 1 8 x.......\nhits 3 1 11 ..x.....\nwait 60")
            if wireless {
                try device.run("usb unplug\nble connect")
                var probe = BluetoothProbe()
                XCTAssertTrue(probe.accept(try XCTUnwrap(device.exchange(probe.request, bluetooth: true).first)))
            }
            cable.link.pollFollow()
            try cable.pump()
            guard case .following(let context) = cable.link.followStatus else { return XCTFail("No kit context") }
            let beat = try cable.capture(.sequence)
            XCTAssertTrue(context.matches(beat))
            XCTAssertTrue(beat.isDrumSequence)
            cable.link.requestPreviewSound(in: context, kit: true)
            try cable.pump()
            guard case .previewSound(.kit(let kit)) = cable.link.consumeStatus() else { return XCTFail("Missing kit") }
            let pcm = try PresetAudition.render(.kit(kit), sequence: beat)
            XCTAssertTrue(pcm.contains { abs($0) > 0.001 })
            XCTAssertTrue(pcm.allSatisfy { $0.isFinite && abs($0) <= 0.551 })
            XCTAssertThrowsError(try PresetAudition.render(.kit(kit.dropLast()), sequence: beat))
            // Format 21: 16-byte header and 39 shared controls precede key 1.
            let model = 16 + 39
            var variant = kit
            variant[model] = 127
            XCTAssertThrowsError(try PresetAudition.render(.kit(variant), sequence: beat))
            variant[model] = 10 // DM_SAMPLE
            variant[model + 1] = 127 // missing user sample, not a factory fallback
            XCTAssertThrowsError(try PresetAudition.render(.kit(variant), sequence: beat)) { error in
                XCTAssertTrue(error.localizedDescription.contains("outside the factory bank"))
            }
            if !wireless {
                variant[model + 1] = 0
                for voice in UInt8(0)...29 { // DM_KICK through DM_909CRASH
                    variant[model] = voice
                    let audio = try PresetAudition.render(.kit(variant), sequence: beat)
                    XCTAssertEqual(audio.count, pcm.count)
                    XCTAssertTrue(audio.allSatisfy { $0.isFinite && abs($0) <= 0.551 })
                }
            }
            try device.run("knob 3 d1.model 26\nwait 100\nexpect par3.d1.model 26")
            cable.link.requestPreviewSound(kit: true)
            try cable.pump()
            guard case .previewSound(.kit(let edited)) = cable.link.consumeStatus() else { return XCTFail("Missing edit") }
            XCTAssertNotEqual(edited, kit)
            XCTAssertFalse(try PresetAudition.render(.kit(edited), sequence: beat) == pcm)
            XCTAssertEqual(cable.saved.map(\.id), [beat.id])
            try device.run("expect ask 0\nexpect store_tries 0\nexpect par3.d1.model 26\nexpect spat1.3 1")
            XCTAssertEqual(try cable.capture(.sequence).project, beat.project)
            try device.run("track 2\nwait 60")
            for target in [context, nil] {
                cable.link.requestPreviewSound(in: target, kit: true)
                try cable.pump()
                guard case .failed(.target) = cable.link.status else { return XCTFail("Wrong track accepted") }
            }
        }
    }

    func testInstantPresetHistoryOnUSBAndBluetooth() throws {
        for wireless in [false, true] {
            let device = try Instrument(), cable = Cable(device, bluetooth: wireless)
            defer { device.stop() }
            try device.run("wait 1300\ntrack 2\nknob 2 engine rayon\ntap EDIT\nwait 70")
            if wireless {
                try device.run("usb unplug\nble connect")
                var probe = BluetoothProbe()
                XCTAssertTrue(probe.accept(try XCTUnwrap(device.exchange(probe.request, bluetooth: true).first)))
            }
            try device.run("knob 2 cut 30\nwait 60")
            let preset = try cable.capture(.preset)
            try device.run("knob 2 cut 65\nwait 60")
            let original = try cable.capture(.preset)
            XCTAssertNotEqual(original.project, preset.project)
            cable.link.pollFollow()
            try cable.pump()
            guard case .following(let context) = cable.link.followStatus else { return XCTFail("No context") }
            XCTAssertTrue(context.supportsInstantPresets)
            cable.link.auditionPreset(preset, in: context)
            try cable.pump()
            guard case .loaded = cable.link.consumeStatus() else { return XCTFail("Did not apply") }
            XCTAssertEqual(try cable.capture(.preset).project, preset.project)
            XCTAssertNotNil(cable.link.recentSound(.previous, in: context))
            cable.link.stepSound(.previous, in: context)
            try cable.pump()
            XCTAssertEqual(try cable.capture(.preset).project, original.project)
            XCTAssertNotNil(cable.link.recentSound(.next, in: context))
            cable.link.stepSound(.next, in: context)
            try cable.pump()
            XCTAssertEqual(try cable.capture(.preset).project, preset.project)
        }
    }

    func testInstantPresetRejectsTrackSwitchAndNewKnobEdit() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        try device.run("wait 300\ntrack 2\nknob 2 engine rayon\ntap EDIT\nwait 60")
        let preset = try cable.capture(.preset)
        cable.link.pollFollow()
        try cable.pump()
        guard case .following(let context) = cable.link.followStatus else { return XCTFail("No context") }
        try device.run("track 3\nknob 3 engine rayon\nwait 60")
        cable.link.auditionPreset(preset, in: context)
        try cable.pump()
        guard case .failed(.target) = cable.link.consumeStatus() else { return XCTFail("Wrong track was not rejected") }
        try device.run("track 2\nwait 60")
        cable.link.auditionPreset(preset, in: context)
        try cable.pump(beforeInstantOffer: "knob 2 cut 64\nwait 60")
        guard case .failed(.target) = cable.link.consumeStatus() else { return XCTFail("Stale snapshot was not rejected") }
        XCTAssertNil(cable.link.recentSound(.previous, in: context))
        XCTAssertNotEqual(try cable.capture(.preset).project, preset.project)
    }

    func testWirelessHandshakeCaptureRecallAndReconnect() throws {
        let device = try Instrument()
        defer { device.stop() }
        try device.run("wait 1300\nusb unplug\nble connect\nbpm 123.4\nwait 60")
        let cable = Cable(device, bluetooth: true)
        var probe = BluetoothProbe()
        let pull = Frame(.pull, 17, [Kind.project.rawValue]).bytes
        XCTAssertTrue(try device.exchange(pull, script: "wait 80", bluetooth: true).isEmpty)
        let reply = try XCTUnwrap(device.exchange(probe.request, bluetooth: true).first)
        XCTAssertFalse(probe.accept(Array(reply.prefix(5))))
        XCTAssertTrue(probe.accept([0xF8] + reply.dropFirst(5)))
        cable.link.pollFollow()
        try cable.pump()
        guard case .following = cable.link.followStatus else { return XCTFail("No Bluetooth page context") }

        let sketch = try cable.capture(.project)
        XCTAssertEqual(sketch.tempo, 1234)
        XCTAssertGreaterThan(sketch.project.count, 56)
        try device.run("bpm 141\nwait 80")
        try cable.send(sketch)
        try device.run("expect tempo 123")

        try device.run("ble disconnect\nble connect")
        XCTAssertTrue(try device.exchange(pull, script: "wait 80", bluetooth: true).isEmpty)
        probe = BluetoothProbe()
        XCTAssertTrue(probe.accept(try XCTUnwrap(device.exchange(probe.request, bluetooth: true).first)))
        let library = Library(folder: device.directory.appendingPathComponent("wireless"))
        cable.link.backUpConnection(in: library, current: { [] })
        XCTAssertEqual(cable.queue.first.flatMap(Frame.init)?.command, .pull)
        try cable.pump()
        XCTAssertEqual(cable.link.backupProgress, .complete(added: 1, unsupported: 0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.archiveURL.path))
    }
    private let setup = "wait 200\nbpm 122.3\ntapkey w0\ntapkey w4\ntap HOME\nspin K1 10\nwait 50\nexpect tempo 132\nexpect dirty 1"

    // A pull or poll starts on the next display frame. Only legacy recalls
    // prompt; instant presets and temporary samples must never wait for SEL.
    private final class Cable {
        let device: Instrument
        var queue = [[UInt8]]()
        var saved = [Sketch]()
        var failSave = false
        lazy var link = Transfer(persist: { [unowned self] in
            if failSave { throw SketchError.storage }
            saved.append($0)
        },
                                 send: { [unowned self] in queue.append($0) })
        init(_ device: Instrument, bluetooth: Bool = false) {
            self.device = device
            link.bluetooth = bluetooth
        }

        func pump(confirm: String = "SEL", during: String = "", beforeInstantOffer: String = "", slotInstall: Bool = false) throws {
            var count = 0
            while !queue.isEmpty {
                count += 1
                guard count <= 1100 else { return XCTFail("Transfer did not terminate") }
                let frame = try XCTUnwrap(Frame(queue.removeFirst()))
                var script = ""
                switch frame.command {
                case .pull, .poll, .openSlot: script = "wait 80"
                case .offer where frame.body.first == 9 || frame.body.first == 10:
                    if !beforeInstantOffer.isEmpty { try device.run(beforeInstantOffer) }
                    script = "wait 80\nexpect ask 0"
                case .offer: script = "wait 50\nexpect ask 1\ntap \(confirm)\nwait 60"
                case .done where slotInstall: script = "wait 50\nexpect ask 1\ntap \(confirm)\nwait 60"
                case .get where count == 2: script = during
                default: break
                }
                for response in try device.exchange(frame.bytes, script: script, bluetooth: link.bluetooth) { link.receive(response) }
            }
        }
        // Only the transport envelope for the system backup is simulated.
        // Sample reads and the working project use the device's actual SysEx.
        @discardableResult func connect(corruptSample: Bool = false) throws -> Int {
            let library = Library(folder: device.directory.appendingPathComponent("library"))
            link.backUpConnection(in: library, current: { [unowned self] in saved })
            XCTAssertEqual(queue, [ArchiveStream.request])
            queue.removeAll()
            try device.run("backup store.lm8b")
            let image = try Data(contentsOf: device.directory.appendingPathComponent("store.lm8b"))
            for packet in BackupWire.packets(image) {
                link.receive(Array(packet.prefix(7)) + [0xf8]); link.receive(Array(packet.dropFirst(7)))
            }
            XCTAssertEqual(try Data(contentsOf: library.archiveURL), image)
            var reads = 0
            while let request = queue.first, request.starts(with: Frame.prefix + [17]) {
                queue.removeFirst()
                reads += 1
                guard reads < 1100 else { throw SketchError.invalid }
                let replies = try device.exchange(request)
                for var reply in replies {
                    if corruptSample, reads == 12, reply.count > 12 { reply[11] ^= 1 } // first audio byte
                    link.receive(reply)
                }
            }
            try pump()
            return reads
        }

        func capture(_ kind: Kind) throws -> Sketch {
            link.capture(kind)
            try pump()
            guard case .saved(let item) = link.status else { throw SketchError.interrupted }
            XCTAssertEqual(item.kind, kind)
            return item
        }
        func soundPoll() throws {
            link.pollSounds()
            try pump()
        }
        func send(_ sketch: Sketch) throws {
            link.recall(sketch)
            try pump()
            guard case .loaded = link.status else { return XCTFail("Recall failed: \(link.status)") }
        }
        func samples() throws -> [Sketch] {
            link.capture(.sample)
            try pump()
            guard case .selectSamples(let items) = link.status else {
                XCTFail("Sample browse failed: \(link.status)")
                throw SketchError.interrupted
            }
            return items
        }
    }

    func testProjectLibrarySwitchFromSequencer() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        try device.run("wait 1300\nbpm 90\nprojsave 1\nbpm 110\nprojsave 2\ntrack 1\ntap SEQ\ntap PLAY\nwait 100\nexpect playing 1")
        let start = ProcessInfo.processInfo.systemUptime
        func readSlots(_ offset: TimeInterval) throws -> FollowContext {
            cable.link.pollFollow(at: start + offset)
            try cable.pump()
            guard case .following(let context) = cable.link.followStatus else { throw SketchError.interrupted }
            return context
        }
        let playing = try readSlots(0)
        XCTAssertEqual(playing.primaryKind, .sequence)
        XCTAssertEqual(playing.projectSlots?.active, 2)
        XCTAssertEqual(playing.projectSlots?.block, .playing)
        XCTAssertEqual(playing.projectSlots?.canOpen(1), false)
        XCTAssertEqual(playing.projectSlots?.canOpenNewProject, false)

        try device.run("tap PLAY\nwait 100\nexpect playing 0")
        let ready = try readSlots(1)
        XCTAssertEqual(ready.primaryKind, .sequence)
        XCTAssertEqual(ready.projectSlots?.canOpen(1), true)
        XCTAssertEqual(ready.projectSlots?.canOpen(2), false)
        XCTAssertEqual(ready.projectSlots?.canOpen(3), false)
        cable.link.openSlot(1, in: ready)
        try cable.pump()
        XCTAssertEqual(cable.saved.map(\.tempo), [1100])
        try device.run("expect projslot 1\nexpect tempo 90")
        let refreshed = try readSlots(2)
        XCTAssertEqual(refreshed.projectSlots?.active, 1)
        XCTAssertEqual(refreshed.projectSlots?.canOpen(2), true)
    }

    func testSongRoundTripWithVerifiedUnloadAndEmptySlotGuard() throws {
        for wireless in [false, true] {
            let device = try Instrument(), cable = Cable(device, bluetooth: wireless)
            defer { device.stop() }
            try device.run("wait 1300\nbpm 111\nwait 80\nprojsave 1\nwait 80")
            if wireless {
                try device.run("usb unplug\nble connect")
                var probe = BluetoothProbe()
                XCTAssertTrue(probe.accept(try XCTUnwrap(device.exchange(probe.request, bluetooth: true).first)))
            }
            func context() throws -> FollowContext {
                cable.link.stopFollowing()
                cable.link.pollFollow()
                try cable.pump()
                guard case .following(let context) = cable.link.followStatus else { throw SketchError.interrupted }
                return context
            }
            let id = 0x0abcde1
            let initial = try context()
            XCTAssertEqual(initial.projectSlots?.supportsLibrary, true)
            XCTAssertNil(initial.projectSlots?.loadedSong)
            cable.link.identifyProject(id, name: "TS song", in: initial)
            try cable.pump()
            guard case .namedProject = cable.link.consumeStatus() else { return XCTFail("Name failed") }
            let song = try XCTUnwrap(cable.saved.last)
            XCTAssertEqual(song.name, "TS song")
            XCTAssertEqual(song.songID, id)
            XCTAssertFalse(song.autosaved)
            let named = try context()
            XCTAssertEqual(named.projectSlots?.loadedSong, id)
            XCTAssertEqual(named.projectSlots?.savedSong(in: 1), id)
            cable.link.installProject(song, in: 1, context: named)
            guard case .failed(.target) = cable.link.consumeStatus() else { return XCTFail("Occupied slot accepted") }
            XCTAssertTrue(cable.queue.isEmpty)
            try device.run("bpm 117\nwait 80")
            cable.failSave = true
            cable.link.unloadSlot(1, in: try context()); try cable.pump()
            guard case .failed(.storage) = cable.link.consumeStatus() else { return XCTFail("Backup failure ignored") }
            try device.run("expect projslot 1\nexpect tempo 117\nexpect slot 1 1110 1")
            cable.failSave = false
            cable.link.unloadSlot(1, in: try context()); try cable.pump(during: "bpm 119")
            guard case .failed(.busy) = cable.link.consumeStatus() else { return XCTFail("Late edit lost") }
            try device.run("expect projslot 1\nexpect tempo 119")
            cable.link.unloadSlot(1, in: try context()); try cable.pump()
            guard case .unloadedSlot(1) = cable.link.consumeStatus() else { return XCTFail("Unload failed") }
            let take = try XCTUnwrap(cable.saved.last)
            XCTAssertEqual(take.songID, id)
            XCTAssertEqual(take.tempo, 1190)
            XCTAssertFalse(take.autosaved)
            let library = Library(folder: device.directory.appendingPathComponent("songs"))
            try library.saveVerified(take)
            let restored = try XCTUnwrap(library.read().sketches.first)
            let empty = try context()
            XCTAssertEqual(empty.projectSlots?.canInstall(in: 1), true)
            XCTAssertNil(empty.projectSlots?.loadedSong)
            cable.link.installProject(restored, in: 1, context: empty)
            try cable.pump(confirm: "HOME", slotInstall: true)
            guard case .failed(.declined) = cable.link.consumeStatus() else { return XCTFail("Cancel ignored") }
            XCTAssertEqual(try context().projectSlots?.isSaved(1), false)
            for slot in [1, 2] {
                cable.link.installProject(restored, in: slot, context: try context())
                try cable.pump(slotInstall: true)
                guard case .installedSlot(slot) = cable.link.consumeStatus() else { return XCTFail("Install failed") }
                try device.run("expect projslot \(slot)\nexpect tempo 119\nexpect slot \(slot) 1190 1")
                let inventory = try context()
                XCTAssertEqual(inventory.projectSlots?.active, slot)
                XCTAssertEqual(inventory.projectSlots?.loadedSong, id)
                XCTAssertEqual(inventory.projectSlots?.savedSong(in: slot), id)
                XCTAssertEqual(inventory.projectSlots?.savedSong(in: 1), id)
            }
        }
    }

    func testNewProjectUsesNativeTemplateAfterBackupAndLeavesFullSlotsIntact() throws {
        for wireless in [false, true] {
            let device = try Instrument(), cable = Cable(device, bluetooth: wireless)
            defer { device.stop() }
            try device.run("wait 1300\nbpm 101\nwait 80\nprojsave 1\nbpm 112\nwait 80\nprojsave 2\nbpm 123\nwait 80")
            if wireless {
                try device.run("usb unplug\nble connect")
                var probe = BluetoothProbe()
                XCTAssertTrue(probe.accept(try XCTUnwrap(device.exchange(probe.request, bluetooth: true).first)))
            }
            let start = ProcessInfo.processInfo.systemUptime
            func context(_ tick: TimeInterval) throws -> FollowContext {
                cable.link.pollFollow(at: start + (tick - 1) * 0.5)
                try cable.pump()
                guard case .following(let context) = cable.link.followStatus else { throw SketchError.interrupted }
                return context
            }
            let initial = try context(0)
            XCTAssertEqual(initial.projectSlots?.canOpenNewProject, true)
            cable.failSave = true
            cable.link.openNewProject(in: initial); try cable.pump()
            guard case .failed(.storage) = cable.link.consumeStatus() else { return XCTFail("Backup failure ignored") }
            try device.run("expect projslot 2\nexpect tempo 123\nexpect slot 2 1120 1")
            cable.failSave = false
            cable.link.openNewProject(in: try context(1)); try cable.pump(during: "bpm 124")
            guard case .failed(.busy) = cable.link.consumeStatus() else { return XCTFail("Edit discarded") }
            try device.run("expect projslot 2\nexpect tempo 124")
            cable.link.openNewProject(in: try context(2)); try cable.pump()
            guard case .openedNewProject = cable.link.consumeStatus() else { return XCTFail("New failed") }
            try device.run("expect ask 0\nexpect tempo 90\nexpect projslot 3\nexpect dirty 1\nexpect slot 2 1240 1")
            try device.run("bpm 135\nwait 80\nprojsave 3\nwait 80")
            let full = try context(3)
            XCTAssertNotEqual(initial.projectGeneration, full.projectGeneration)
            XCTAssertEqual(full.projectSlots?.active, 3)
            XCTAssertEqual(full.projectSlots?.canOpenNewProject, true)
            cable.link.openNewProject(in: full); try cable.pump()
            guard case .openedNewProject = cable.link.consumeStatus() else { return XCTFail("Full slots blocked New") }
            try device.run("expect projslot 0\nexpect tempo 90\nbpm 146\nwait 80")
            let unslotted = try context(4)
            XCTAssertNil(unslotted.projectSlots?.active)
            cable.link.openNewProject(in: unslotted); try cable.pump()
            guard case .openedNewProject = cable.link.consumeStatus() else { return XCTFail("Unslotted New failed") }
            XCTAssertEqual(cable.saved.map(\.tempo), [1230, 1240, 1350, 1460])
            XCTAssertTrue(cable.saved.allSatisfy(\.autosaved))
            try device.run("expect projslot 0\nexpect tempo 90\nexpect slot 1 1010 1\nexpect slot 2 1240 1\nexpect slot 3 1350 1")
        }
    }

    func testLiveFollowSwitchBacksUpBeforeSavingAndOpening() throws {
        for wireless in [false, true] {
            let device = try Instrument(), cable = Cable(device, bluetooth: wireless)
            defer { device.stop() }
            try device.run("wait 1300\nbpm 90\nprojsave 1\nbpm 110\nprojsave 2\nbpm 124\nwait 80")
            if wireless {
                try device.run("usb unplug\nble connect")
                var probe = BluetoothProbe()
                XCTAssertTrue(probe.accept(try XCTUnwrap(device.exchange(probe.request, bluetooth: true).first)))
            }
            if !wireless { try device.run("tap GLO\ntap SEL\nrow Projects\ntap SEL\nexpect listopen 1") }
            let start = ProcessInfo.processInfo.systemUptime
            cable.link.pollFollow(at: start); try cable.pump()
            guard case .following(let context) = cable.link.followStatus else { return XCTFail("No slot context") }
            if !wireless { XCTAssertEqual(context.page, "Projects") }
            XCTAssertEqual(context.projectSlots?.active, 2)
            XCTAssertEqual(context.projectSlots?.isSaved(3), false)
            XCTAssertEqual(context.projectSlots?.canOpen(1), true)
            cable.failSave = true
            cable.link.openSlot(1, in: context); try cable.pump()
            guard case .failed(.storage) = cable.link.consumeStatus() else { return XCTFail("Expected save failure") }
            try device.run("expect projslot 2\nexpect tempo 124\nexpect playing 0")
            XCTAssertTrue(cable.saved.isEmpty)
            cable.failSave = false
            cable.link.pollFollow(at: start + 1); try cable.pump()
            guard case .following(let refreshed) = cable.link.followStatus else { return XCTFail("No refreshed slots") }
            cable.link.openSlot(1, in: refreshed); try cable.pump(during: "bpm 125")
            guard case .failed(.busy) = cable.link.consumeStatus() else { return XCTFail("Switched despite a new edit") }
            try device.run("expect projslot 2\nexpect tempo 125")
            cable.link.pollFollow(at: start + 2); try cable.pump()
            guard case .following(let ready) = cable.link.followStatus else { return XCTFail("No slots after edit") }
            cable.link.openSlot(1, in: ready); try cable.pump()
            guard case .openedSlot(1) = cable.link.consumeStatus() else { return XCTFail("Did not open slot") }
            XCTAssertEqual(cable.saved.map(\.tempo), [1240, 1250])
            XCTAssertTrue(cable.saved.allSatisfy(\.autosaved))
            XCTAssertEqual(cable.saved.first?.id, cable.saved.last?.id)
            try device.run("expect listopen 0\nexpect projslot 1\nexpect tempo 90\nexpect playing 0\nprojload 2\nexpect projslot 2\nexpect tempo 125")
        }
    }

    func testConnectionBacksUpAllSlotsAndUnsavedWorkWithoutPlayback() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        try device.run("wait 300\nbpm 90\nwait 100\nprojsave 1\nbpm 100\nwait 100\nprojsave 2\nbpm 110\nwait 100\nprojsave 3\nbpm 120\nwait 100\nexpect playing 0")
        try cable.connect()
        XCTAssertEqual(cable.link.backupProgress, .complete(added: 4, unsupported: 0))
        let archive = try Data(contentsOf: device.directory.appendingPathComponent("store.lm8b"))
        XCTAssertEqual(archive.le(4, 2), 4)
        XCTAssertEqual(try DeviceArchive(archive).items.compactMap(\.sourceSlot), [1, 2, 3])
        XCTAssertEqual(cable.saved.map(\.tempo), [900, 1000, 1100, 1200])
        XCTAssertEqual(cable.saved.map(\.sourceSlot), [1, 2, 3, nil])
        try device.run("expect tempo 120\nexpect playing 0")
        let slotTwo = try XCTUnwrap(cable.saved.first { $0.sourceSlot == 2 })
        cable.saved[0].name = "Edited on phone"; cable.saved[0].favorite = true
        cable.link.disconnect()
        try cable.connect()
        XCTAssertEqual(cable.link.backupProgress, .complete(added: 0, unsupported: 0))
        XCTAssertEqual(cable.saved.count, 4)
        XCTAssertTrue(cable.saved[0].favorite)
        try device.run("bpm 145\nwait 100\nprojsave 2")
        try cable.connect()
        XCTAssertEqual(cable.saved.filter { $0.sourceSlot == 2 }.map(\.tempo), [1000, 1450])
        try cable.send(slotTwo)
        try device.run("expect tempo 100\nexpect projslot 0")
    }

    func testConnectionPresetsFavoritesAndBusyWorkingCopy() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        // Import a pre-retirement LFB1 bank (T2 step 1, note 60). As before, the
        // phrase omits sound-specific locks, including the source's cutoff lock.
        // Preserve the current host's store layout, replacing only its empty final OBJ_FAV.
        try device.run("wait 300\nprojnew\ntrack 2\ntap SEQ\nstoresave legacy.store")
        let url = device.directory.appendingPathComponent("legacy.store")
        var store = try Data(contentsOf: url)
        XCTAssertEqual(store.suffix(4), Data(repeating: 0xff, count: 4))
        let bank = try XCTUnwrap(Data(base64Encoded: "TEZCMTQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAATEZBVgEBNABTbG90IDEAAAAAAAAAAAAABxABAABkAAAAgAYAAQA8gAMAgQsAgQAAqEcSxg=="))
        store.replaceSubrange((store.count - 4)..<store.count, with: [UInt8(bank.count), 0, 0, 0])
        store.append(bank)
        try store.write(to: url)
        try device.run("storeload legacy.store\nexpect listopen 0")
        let preset = try cable.capture(.preset)
        let write = Frame.prefix + [29, 47, 21, 0] + Frame.pack(preset.project.dropFirst(4)) + [0xf7]
        XCTAssertEqual(try device.exchange(write).first, Frame.prefix + [29, 47, 0, 0xf7])
        cable.saved.removeAll()
        try device.run("projsave 1\ntap PLAY\nwait 100\nexpect playing 1")
        try cable.connect()
        XCTAssertEqual(cable.link.backupProgress, .waiting)
        XCTAssertFalse(cable.link.busy)
        XCTAssertEqual(cable.saved.map(\.kind), [.project, .preset, .sequence])
        XCTAssertEqual(cable.saved[1].project, preset.project)
        try device.run("expect playing 1\ntap PLAY\nwait 100\nbpm 123")
        cable.link.retryWorkingProject(); try cable.pump()
        XCTAssertEqual(cable.link.backupProgress, .complete(added: 4, unsupported: 0))
        XCTAssertEqual(cable.saved.last?.tempo, 1230)
        try cable.send(cable.saved[2])
        try device.run("wait 80\nexpect spat1.2 2\nexpect note 2 2 1 60\nexpect lock 2 2 1 cut -1\nexpect note 2 1 1 0")
    }

    func testPresetAndSequenceRoundTrips() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        try device.run("wait 300\ntrack 2\ntap SEQ\nstep 2 1 1 60 100\nwait 100\nexpect par2.engine 2")
        let sound = try cable.capture(.preset)
        let melody = try cable.capture(.sequence)
        XCTAssertFalse(melody.isDrumSequence)
        try device.run("track 1\nwait 60\nexpect par1.engine 3")
        cable.link.recall(sound)
        try cable.pump(confirm: "HOME")
        try device.run("wait 80\nexpect par1.engine 3")
        try cable.send(sound)
        try device.run("wait 80\nexpect par1.engine 2\nexpect dirty 1")
        XCTAssertEqual(try cable.capture(.preset).project, sound.project)
        try cable.send(melody)
        try device.run("wait 80\nexpect note 1 2 1 60\nexpect note 2 1 1 60\nexpect spat1.1 2")
        try device.run("track 3\nknob 3 engine kit\nwait 100\nhits 3 1 1 x...\nhits 3 1 2 x...")
        let beat = try cable.capture(.sequence)
        XCTAssertTrue(beat.isDrumSequence)
        XCTAssertThrowsError(try PresetAudition.render(sound, sequence: beat))
        cable.link.recall(melody)
        try cable.pump()
        guard case .failed(.target) = cable.link.status else { return XCTFail("Wrong track accepted") }
        try cable.send(beat)
        try device.run("wait 80\nexpect spat1.3 2\nexpect smask 3 1 3")
        XCTAssertEqual(try cable.capture(.sequence).project, beat.project)
        let library = Library(folder: device.directory.appendingPathComponent("takes"))
        for item in [sound, melody, beat] { try library.save(item) }
        XCTAssertEqual(try library.read().sketches, [beat, melody, sound])
    }

    func testRollingSaveWhilePlayingAndNewProgram() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        try device.run("wait 300")
        cable.link.poll(); try cable.pump()
        XCTAssertTrue(cable.saved.isEmpty)
        try device.run("tap PLAY\nwait 120\nexpect playing 1")
        cable.link.poll(); try cable.pump()
        let initial = try XCTUnwrap(cable.saved.first)
        XCTAssertTrue(initial.autosaved)
        cable.link.poll(); try cable.pump()
        XCTAssertEqual(cable.saved.count, 1)
        try device.run("expect playing 1\ntap HOME\nspin K1 10\nwait 100")
        cable.link.poll(); try cable.pump(during: "tap PLAY\nwait 80\nexpect playing 0")
        XCTAssertEqual(cable.saved.count, 2)
        let changed = try XCTUnwrap(cable.saved.last)
        XCTAssertEqual(changed.id, initial.id)
        XCTAssertNotEqual(changed.tempo, initial.tempo)
        try device.run("wait 100\nexpect store_tries 0\ntap GLO\ntap SEL\nrow NEW PROJECT\ntap SEL\nwait 100\ntap SEL\nwait 200\ntap HOME\nwait 100")
        cable.link.poll(); try cable.pump()
        XCTAssertEqual(cable.saved.count, 2)
        try device.run("tap PLAY\nwait 100\nexpect playing 1")
        cable.link.poll(); try cable.pump()
        XCTAssertEqual(cable.saved.count, 3)
        XCTAssertNotEqual(cable.saved.last?.id, initial.id)
        try device.run("expect playing 1")
    }

    func testPlayingKeysRecordingAndRetry() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        try device.run("wait 300\ntrack 2\ntap EDIT\nkey w0 down\nwait 140\nexpect playing 0")
        cable.link.poll(); try cable.pump()
        let first = try XCTUnwrap(cable.saved.first)
        try device.run("key w0 up\ntap PLAY\nwait 300\ntap REC\nwait 100\nexpect rec 1\ntapkey w4\nwait 180")
        cable.link.poll(); try cable.pump()
        XCTAssertEqual(cable.saved.count, 1, "Don't snapshot a recording in progress")
        try device.run("tap REC\nwait 100\nexpect rec 0\nexpect playing 1")
        cable.link.poll()
        let poll = try XCTUnwrap(cable.queue.popLast())
        let offer = try XCTUnwrap(device.exchange(poll, script: "wait 80").first.flatMap(Frame.init))
        // A phone that switched off autosave in the meantime must not accept this offer.
        cable.link.stopPolling()
        cable.link.receive(offer.bytes)
        XCTAssertEqual(cable.queue.first.flatMap(Frame.init)?.command, .cancel)
        try cable.pump()
        XCTAssertEqual(cable.saved.count, 1)
        cable.link.poll(); try cable.pump()
        XCTAssertEqual(cable.saved.count, 2)
        XCTAssertEqual(cable.saved.last?.id, first.id)
        XCTAssertNotEqual(cable.saved.last?.project, first.project)
        try device.run("expect playing 1")
        cable.link.disconnect()
        cable.link.poll(); try cable.pump()
        XCTAssertEqual(cable.saved.count, 3)
        XCTAssertNotEqual(cable.saved.last?.id, first.id)
    }

    func testEditHistoryIgnoresStepsAndRestoresEarlierSound() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        try device.run("wait 300\ntrack 2\nwait 80")
        try cable.soundPoll()
        XCTAssertTrue(cable.saved.isEmpty, "Fresh boot must not create backups")
        try device.run("preset 2 dusty_pad knit\nstep 2 1 1 60 100\nlock 2 1 1 cut 40\nknob 2 level 67\nwait 100")
        try cable.soundPoll()
        XCTAssertTrue(cable.saved.isEmpty, "Preset selection, locks and mix aren't sound edits")
        try device.run("knob 2 cut 31\ntrack 1\nwait 100\nexpect playing 0")
        try cable.soundPoll()
        let first = try XCTUnwrap(cable.saved.first)
        let backup = try XCTUnwrap(first.backup)
        XCTAssertEqual(backup.track, 2)
        XCTAssertNil(backup.slot)
        try cable.soundPoll()
        XCTAssertEqual(cable.saved.count, 1)
        try device.run("tap PLAY\nwait 200\nexpect playing 1\nexpect lock 2 1 1 cut 40")
        try cable.soundPoll()
        XCTAssertEqual(cable.saved.count, 1)
        cable.link.poll(); try cable.pump()
        XCTAssertEqual(cable.saved.last?.id, backup.session)
        try device.run("knob 2 cut 72\nwait 100")
        try cable.soundPoll()
        let second = try XCTUnwrap(cable.saved.last)
        XCTAssertEqual(second.backup, backup)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertNotEqual(first.project, second.project)
        try device.run("expect playing 1\ntap PLAY\ntrack 2\nwait 140\nexpect par2.cut 72")
        let library = Library(folder: device.directory.appendingPathComponent("versions"))
        for item in cable.saved { try library.save(item) }
        let groups = BackupGroup.history(try library.read().sketches)
        XCTAssertEqual(groups.map(\.id), [.session(backup.session)])
        let versions = try XCTUnwrap(groups.first?.sounds.first?.versions)
        XCTAssertEqual(versions, [second, first])
        let history = try XCTUnwrap(groups.first?.sounds.first)
        XCTAssertEqual(history.engineName, "Knit")
        XCTAssertEqual(history.changes(at: 0), [SoundChange(parameter: "Cutoff", before: 31, after: 72)])
        XCTAssertNil(history.changes(at: 1))
        let copy = try first.copyPreset()
        XCTAssertNil(copy.backup)
        XCTAssertNotEqual(copy.id, first.id)
        XCTAssertEqual(copy.project, first.project)
        try cable.send(versions[1])
        try device.run("expect par2.cut 31\nexpect lock 2 1 1 cut 40")
        try cable.soundPoll()
        XCTAssertEqual(cable.saved.count, 3, "Restore doesn't echo a new version")
    }

    func testBackupsFollowProjectAndRetryAfterCancel() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        try device.run("wait 300\ntrack 2\nknob 2 cut 23\nwait 100")
        cable.link.pollSounds()
        let poll = try XCTUnwrap(cable.queue.popLast())
        let offer = try XCTUnwrap(device.exchange(poll, script: "wait 80").first)
        cable.link.stopPolling()
        cable.link.receive(offer)
        XCTAssertEqual(cable.queue.first.flatMap(Frame.init)?.command, .cancel)
        try cable.pump()
        XCTAssertTrue(cable.saved.isEmpty)
        try cable.soundPoll()
        let session = try XCTUnwrap(cable.saved.last?.backup?.session)
        try device.run("wait 100\ntap SAVE\nwait 300\nexpect projslot 1\nknob 2 cut 53\nknob 1 cut 14\nwait 80")
        try cable.soundPoll(); try cable.soundPoll()
        XCTAssertEqual(cable.saved.count, 3)
        XCTAssertEqual(cable.saved.last?.backup?.slot, 1)
        let groups = BackupGroup.history(cable.saved.reversed())
        XCTAssertEqual(groups.map(\.id), [.project(1)])
        XCTAssertEqual(groups.first?.sounds.map { $0.versions.count }.sorted(), [1, 2])
        let project = try cable.capture(.project)
        try cable.send(project)
        try device.run("wait 140\nexpect projslot 0")
        try cable.soundPoll()
        XCTAssertEqual(cable.saved.count, 4)
        try device.run("knob 2 cut 52\nwait 90")
        try cable.soundPoll()
        let fresh = try XCTUnwrap(cable.saved.last?.backup)
        XCTAssertNil(fresh.slot)
        XCTAssertNotEqual(fresh.session, session)
        XCTAssertEqual(BackupGroup.history(cable.saved.reversed()).map(\.id), [.session(fresh.session), .project(1)])
    }

    func testLostSoundReceiptDoesNotDuplicateOrDiscardTheNextEdit() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        try device.run("wait 300\ntrack 2\nknob 2 cut 30\nwait 100")
        cable.link.pollSounds()
        for _ in 0..<2 {
            let request = try XCTUnwrap(cable.queue.popLast())
            for frame in try device.exchange(request, script: "wait 80") { cable.link.receive(frame) }
        }
        XCTAssertEqual(cable.queue.popLast().flatMap(Frame.init)?.command, .done) // drop it
        XCTAssertEqual(cable.saved.count, 1)
        try device.run("wait 4200")
        cable.link.pollSounds()
        // On retry another edit lands between capture and acknowledgment.
        try cable.pump(during: "knob 2 cut 62\nwait 40")
        XCTAssertEqual(cable.saved.count, 1)
        try cable.soundPoll()
        XCTAssertEqual(cable.saved.count, 2)
        XCTAssertNotEqual(cable.saved.first?.project, cable.saved.last?.project)
        XCTAssertEqual(cable.saved.last?.project, try cable.capture(.preset).project)
    }

    func testFullUserBankCannotBeOverwritten() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        // Valid v3 bank: 32 short samples, plenty of unused flash but no spare slot.
        var bank = Data(repeating: 0, count: 2048 + 32 * 68)
        func put(_ offset: Int, _ value: Int) {
            for i in 0..<4 { bank[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
        }
        put(0, 0x504D534C); bank[4] = 3; bank[6] = 32
        put(8, bank.count - 2048); put(16, SampleBank.capacity)
        for i in 0..<32 {
            let entry = 64 + i * 40, start = 2048 + i * 68
            bank[entry] = UInt8(65 + i)
            put(entry + 12, start + 4); put(entry + 16, start); put(entry + 20, 128)
            bank[entry + 32] = 60; put(entry + 36, 16000 + i)
        }
        put(12, Int(Project.checksum(bank.dropFirst(2048))))
        try bank.write(to: device.directory.appendingPathComponent("full.bin"))
        try device.run("wait 300\nsamples full.bin\nwait 80\nexpect user 32\nexpect rate32 16031")
        let samples = try cable.samples()
        cable.link.recall(try XCTUnwrap(samples.first))
        let offer = try XCTUnwrap(cable.queue.popLast())
        for reply in try device.exchange(offer, script: "wait 60\nexpect ask 0") { cable.link.receive(reply) }
        guard case .failed(.full) = cable.link.status else { return XCTFail("Expected a full bank refusal") }
        try device.run("expect rate32 16031\nexpect user 32")
        XCTAssertEqual(try cable.samples().map(\.project), samples.map(\.project))
    }

    func testFactoryBankAndCapacity() throws {
        guard let path = ProcessInfo.processInfo.environment["LOOM_FACTORY_BANK"] else {
            throw XCTSkip("Set LOOM_FACTORY_BANK to gen_samples.py's standard factory.bin")
        }
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        let url = device.directory.appendingPathComponent("factory.bin")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: url)
        try device.run("wait 300\nsamples factory.bin\nwait 80")
        let original = try cable.samples()
        XCTAssertEqual(original.count, 14)
        XCTAssertEqual(try cable.connect(), 11, "Skip factory audio")
        XCTAssertTrue(cable.saved.allSatisfy { $0.kind != .sample })
        let piano = try XCTUnwrap(original.first { $0.name == "steinway b" })
        try device.run("track 2\nwait 100")
        try cable.send(piano)
        try device.run("wait 80\nexpect user 0\nexpect par2.engine 6\nexpect par2.e1 49\nexpect rate32 22050")
        XCTAssertEqual(try cable.samples().map(\.project), original.map(\.project))
        // No room to stage another large sample without erasing the live one.
        cable.link.recall(piano)
        let offer = try XCTUnwrap(cable.queue.popLast())
        for reply in try device.exchange(offer, script: "wait 60\nexpect ask 0") { cable.link.receive(reply) }
        guard case .failed(.full) = cable.link.status else { return XCTFail("Expected bank full") }
        try device.run("tap SAVE\nwait 100\nexpect dirty 0\nusb unplug\nreboot\nwait 300\nprojload 1\nwait 80\nexpect rate32 22050\nexpect par2.e1 49")
        try device.run("peakreset\nplay 2 60 on 100\nwait 400\nexpect peak_db_min -66\nplay 2 60 off\nwait 1200\nusb plug\nwait 100")

        // Simulate a bank installed by the standalone tool, with a user piano.
        var bank = try Data(contentsOf: url)
        bank[64 + 13 * 40 + 33] = 0
        try bank.write(to: url)
        try device.run("samples factory.bin\nwait 80\nexpect user 1")
        try device.run("bpm 177\nwait 100")
        XCTAssertGreaterThan(try cable.connect(corruptSample: true), 11)
        XCTAssertEqual(cable.link.backupProgress, .samplesIncomplete)
        XCTAssertEqual(cable.saved.last?.tempo, 1770)
        XCTAssertTrue(cable.saved.allSatisfy { $0.kind != .sample })
        XCTAssertGreaterThan(try cable.connect(), 11)
        XCTAssertEqual(cable.saved.filter { $0.kind == .sample }.map(\.project), [piano.project])
        XCTAssertEqual(try cable.connect(), 11, "Unchanged bank needs only its header")
        cable.saved.removeAll { $0.kind == .sample }
        XCTAssertGreaterThan(try cable.connect(), 11, "Missing local sample invalidates the cache")
        XCTAssertEqual(cable.saved.filter { $0.kind == .sample }.count, 1)
        let after = try cable.samples().map(\.project)
        XCTAssertEqual(after, original.map(\.project))
        var renamed = piano
        renamed.name = "My piano"
        let picker = SampleImport(bank: try cable.samples(), library: [renamed])
        XCTAssertEqual(picker.entries.count, 14, "Bank duplicates share one row")
        XCTAssertEqual(picker.entries.compactMap(\.saved), [renamed])
        XCTAssertEqual(picker.entries.filter { $0.saved == nil }.count, 13)
    }

    func testSamplerFollowsTrackAndLoadsTrimmedMicAudioWithoutSaving() throws {
        for wireless in [false, true] {
            let device = try Instrument(), cable = Cable(device, bluetooth: wireless)
            defer { device.stop() }
            try device.run("wait 1300")
            if wireless {
                try device.run("usb unplug\nble connect")
                var probe = BluetoothProbe()
                XCTAssertTrue(probe.accept(try XCTUnwrap(device.exchange(probe.request, bluetooth: true).first)))
            }
            func follow(_ script: String) throws -> FollowContext {
                try device.run(script + "\nwait 100")
                cable.link.stopFollowing()
                cable.link.pollFollow()
                try cable.pump()
                guard case .following(let live) = cable.link.followStatus else { throw SketchError.interrupted }
                return live
            }
            let sample = try follow("track 2\nknob 2 engine sample\ntap EDIT")
            XCTAssertEqual(sample.engineName, "Sample")
            XCTAssertEqual(sample.track, 2)
            XCTAssertTrue(sample.showsSampler)
            XCTAssertTrue(try follow("tap SEQ").showsSampler)
            XCTAssertFalse(try follow("track 1\nknob 1 engine knit\ntap EDIT").showsSampler)
            XCTAssertTrue(try follow("track 2").showsSampler)
            let pcm = (0..<16_000).map { Float(sin(Double($0) * 0.1) * 0.2) }
            let take = try pcm.withUnsafeBufferPointer { try MicSample(mono: $0, rate: 44_100) }
            let item = try take.sketch(name: "M154035", trim: 131..<7932)
            let phone = Library(folder: device.directory.appendingPathComponent("library"))
            try phone.save(item)
            let saved = try XCTUnwrap(phone.read().sketches.first)
            XCTAssertEqual(saved, item)
            try device.run("expect ask 0\nexpect rate32 0")
            // The track changed between the last Live Follow report and the tap.
            cable.link.recall(saved)
            XCTAssertEqual(Frame(try XCTUnwrap(cable.queue.first))?.body.first, 10)
            guard case .sending = cable.link.status else { return XCTFail("Unexpected confirmation") }
            try cable.pump(beforeInstantOffer: "track 3\nwait 80")
            guard case .failed(.target) = cable.link.status else { return XCTFail("Wrong track accepted") }
            try device.run("expect rate32 0\nexpect ask 0")
            _ = try follow("track 2")
            try cable.send(saved)
            try device.run("wait 4100\nexpect par2.engine 6\nexpect par2.e1 49\nexpect rate32 22050\nexpect dirty 1\nexpect projslot 0\nexpect store_tries 0")
            try device.run("tap SAVE\nwait 200\nexpect dirty 0\nusb unplug\nreboot\nwait 300\nprojload 1\nwait 100\nexpect rate32 22050\nexpect par2.e1 49")
            XCTAssertEqual(try phone.read().sketches.first, item)
        }
    }

    func testTemporarySampleReplacementPreservesOtherTracksAndRecyclesOnlyUnusedAudio() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        let take = try MicSample.encode([Int16](repeating: 200, count: 320)[...], name: "Test")
        try device.run("wait 1200\ntrack 8\nwait 80")
        try cable.send(take)
        // T8 remains live while its replacement is staged one sector later.
        try cable.send(take)
        try device.run("wait 80\nexpect par8.e1 48\nexpect rate32 0\nexpect rate31 22050\ntrack 2\nwait 80")
        try cable.send(take)
        try device.run("wait 80\nexpect par2.e1 49\nexpect rate32 22050\nexpect rate31 22050")
        try device.run("knob 8 engine knit\ntrack 3\nknob 3 engine knit\nwait 80")
        try cable.send(take)
        try device.run("expect par3.e1 48\nexpect par2.e1 49\nexpect rate30 0\nexpect store_tries 0")
    }

    func testTemporarySampleDiscardAndRebootReclaimTheSameSpace() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        try device.run("wait 1200\nbpm 130\nwait 80\nprojsave 1\nbpm 151\ntrack 8\nwait 100")
        let project = try cable.capture(.project)
        try cable.send(project)
        try device.run("track 8\nwait 80\nexpect projslot 0")
        let sample = try MicSample.encode([Int16](repeating: 200, count: 320)[...], name: "M184834")
        try cable.send(sample)
        try device.run("wait 4100\nexpect projslot 0\nexpect slot 1 1300 1\nexpect rate32 22050\nexpect par8.e1 49")
        try cable.send(project)
        try device.run("track 8\nwait 80\nexpect rate32 0")
        try cable.send(sample)
        try device.run("expect rate32 22050\nexpect par8.e1 49\nusb unplug\nreboot\nwait 1200\nexpect rate32 0\nexpect slot 1 1300 1")
    }

    func testSampleOnUnslottedTrackEightWithAllSlotsFull() throws {
        guard let path = ProcessInfo.processInfo.environment["LOOM_FACTORY_BANK"] else {
            throw XCTSkip("Set LOOM_FACTORY_BANK to gen_samples.py's standard factory.bin")
        }
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: device.directory.appendingPathComponent("factory.bin"))
        try device.run("wait 1200\nsamples factory.bin\nbpm 123\nwait 80\nprojsave 1\nbpm 132\nwait 80\nprojsave 2\nbpm 144\nwait 80\nprojsave 3\nreboot\nwait 1300\nexpect projslot 0")
        try device.run("bpm 155\ntrack 8\nknob 8 engine sample\ntap EDIT\nwait 100")
        let original = try cable.samples().map(\.project)
        let pcm = (0..<111_573).map { Int16(sin(Double($0) * 0.06) * 16000) }
        let sample = try MicSample.encode(pcm[...], name: "M184834")
        XCTAssertEqual(sample.sampleDuration, 5.060)
        try cable.send(sample)
        try device.run("wait 4100\nexpect ask 0\nexpect projslot 0\nexpect dirty 1\nexpect slot 1 1230 1\nexpect slot 2 1320 1\nexpect slot 3 1440 1")
        XCTAssertEqual(try cable.samples().map(\.project), original)
        try device.run("usb unplug\ntrack 2\nwait 80\ntrack 8\nwait 100\nexpect par8.engine 6\nexpect par8.e1 49\nexpect rate32 11025\nexpect frames32 55787")
        try device.run("step 8 1 1 60 100\npeakreset\ntap PLAY\nwait 400\nexpect peak_db_min -66\ntap PLAY\nwait 200")
        // Only an explicit SAVE asks to replace a slot. HOME keeps the audition
        // detached, even past autosave; SEL on the next SAVE commits it.
        try device.run("tap SAVE\nwait 120\nexpect ask 1\ntap HOME\nwait 4150\nexpect ask 0\nexpect projslot 0\nexpect dirty 1\nexpect par8.e1 49")
        try device.run("expect slot 1 1230 1\nexpect slot 2 1320 1\nexpect slot 3 1440 1")
        try device.run("tap SAVE\nwait 80\nexpect ask 1\ntap SEL\nwait 160\nexpect projslot 1\nexpect dirty 0")
        try device.run("expect slot 1 1550 1\nexpect slot 2 1320 1\nexpect slot 3 1440 1")
        try device.run("reboot\nwait 300\nprojload 1\nwait 100\nexpect note 8 1 1 60\nexpect par8.e1 49\nexpect rate32 11025\nexpect frames32 55787")
        try device.run("peakreset\nplay 8 60 on 100\nwait 400\nexpect peak_db_min -66\nplay 8 60 off")
    }

    func testCompactSampleChecksWireCRCAndFitsTheLongestTake() throws {
        guard let path = ProcessInfo.processInfo.environment["LOOM_FACTORY_BANK"] else {
            throw XCTSkip("Set LOOM_FACTORY_BANK to gen_samples.py's standard factory.bin")
        }
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: device.directory.appendingPathComponent("factory.bin"))
        try device.run("wait 1200\nsamples factory.bin\ntrack 8\nwait 80")
        let frames = MicSample.rate * MicSample.seconds
        let take = try MicSample.encode([Int16](repeating: 4800, count: frames)[...], name: "Long")
        // A matching length alone does not authorize rewriting an imported loop.
        var loop = take.project
        loop[28] = 120
        cable.link.recall(try Sketch.captured(loop, as: .sample))
        try cable.pump()
        guard case .failed(.full) = cable.link.status else { return XCTFail("Unexpected loop conversion") }
        // A damaged original OFFER must not authorize a fresh compact transfer.
        cable.link.recall(take)
        let offer = try XCTUnwrap(cable.queue.popLast().flatMap(Frame.init))
        var body = offer.body
        body[4] ^= 1
        cable.queue.append(Frame(.offer, offer.id, body).bytes)
        try cable.pump()
        guard case .failed(.invalid) = cable.link.status else { return XCTFail("Bad CRC accepted") }
        try device.run("wait 80\nexpect rate32 0\nexpect store_tries 0")
        try cable.send(take)
        try device.run("tap SAVE\nwait 100\nexpect dirty 0\nusb unplug\nreboot\nwait 300\nprojload 1\nwait 80\nexpect rate32 11025\nexpect frames32 \(frames / 2)")
    }

    func testCompactSampleRetryUsesLargestGapRechecksTargetAndProtectsSavedAudio() throws {
        guard let path = ProcessInfo.processInfo.environment["LOOM_FACTORY_BANK"] else {
            throw XCTSkip("Set LOOM_FACTORY_BANK to gen_samples.py's standard factory.bin")
        }
        let device = try Instrument(), cable = Cable(device, bluetooth: true)
        defer { device.stop() }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: device.directory.appendingPathComponent("factory.bin"))
        try device.run("wait 1200\nsamples factory.bin\ntrack 8\nwait 80\nusb unplug\nble connect")
        var probe = BluetoothProbe()
        XCTAssertTrue(probe.accept(try XCTUnwrap(device.exchange(probe.request, bluetooth: true).first)))
        func sample(_ frames: Int) throws -> Sketch {
            try MicSample.encode([Int16](repeating: 1700, count: frames)[...], name: "Gap")
        }
        // Thirteen spare sectors: free five at the front, keep four pinned
        // in the middle, leave four free at the end. Never sum disjoint gaps.
        try cable.send(sample(32_000))
        try device.run("track 2\nwait 80")
        try cable.send(sample(24_000))
        try device.run("knob 8 engine knit\nwait 80\ntap SAVE\nwait 150\nexpect projslot 1\nexpect rate27 22050\nexpect rate32 0")
        try device.run("track 8\nwait 80")
        func negotiate(_ take: Sketch) throws {
            cable.link.recall(take)
            let original = try XCTUnwrap(cable.queue.popLast().flatMap(Frame.init))
            XCTAssertEqual(original.body.count, 9)
            let reply = try XCTUnwrap(device.exchange(original.bytes, script: "wait 80\nexpect ask 0", bluetooth: true).first.flatMap(Frame.init))
            XCTAssertEqual(reply.command, .cancel)
            XCTAssertEqual(reply.id, original.id)
            XCTAssertEqual(reply.body.first, 8) // Older Sketchbook sees ordinary FULL.
            guard reply.body.count == 17 else { throw SketchError.incompatible }
            XCTAssertEqual(Frame.number(reply.body[1..<4]), 5 * 4096 - 8)
            XCTAssertEqual(reply.body[4..<12], original.body[1..<9])
            XCTAssertEqual(reply.body[15], 7)
            cable.link.receive(reply.bytes)
        }
        try negotiate(sample(80_000))
        guard case .failed(.full) = cable.link.status else { return XCTFail("Oversized retry") }
        XCTAssertTrue(cable.queue.isEmpty)
        let take = try sample(72_000)
        try negotiate(take)
        try cable.pump(beforeInstantOffer: "track 3\nwait 80")
        guard case .failed(.target) = cable.link.status else { return XCTFail("Retargeted a retry") }
        try device.run("track 8\nwait 80\nexpect rate32 0\nexpect rate27 22050")
        try negotiate(take)
        let retry = try XCTUnwrap(cable.queue.popLast().flatMap(Frame.init))
        var damaged = retry.body
        damaged[4] ^= 1 // CRC of the actual compact bytes, not the original.
        cable.queue.append(Frame(.offer, retry.id, damaged).bytes)
        try cable.pump()
        guard case .failed(.invalid) = cable.link.status else { return XCTFail("Accepted damaged retry") }
        try device.run("wait 80\nexpect projslot 1\nexpect rate32 0\nexpect rate27 22050")
        try cable.send(take)
        try device.run("wait 4100\nexpect projslot 0\nexpect rate32 11025\nexpect frames32 36000\nexpect rate27 22050")
        try device.run("reboot\nwait 300\nprojload 1\nwait 100\nexpect rate32 0\nexpect rate27 22050\nexpect frames27 24000")
    }

    func testTrimForStockBankCanPlayAfterRebootWithoutOverwritingFactoryAudio() throws {
        guard let path = ProcessInfo.processInfo.environment["LOOM_FACTORY_BANK"] else {
            throw XCTSkip("Set LOOM_FACTORY_BANK to gen_samples.py's standard factory.bin")
        }
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path),
                                         to: device.directory.appendingPathComponent("factory.bin"))
        try device.run("wait 300\nsamples factory.bin\ntrack 2\nwait 80")
        let original = try cable.samples().map(\.project)
        let pcm = (0..<(44_100 * MicSample.seconds)).map { Float(sin(Double($0) * 0.06) * 0.5) }
        let take = try pcm.withUnsafeBufferPointer { try MicSample(mono: $0, rate: 44_100) }
        let cut = try take.sketch(name: "M013001", trim: MicSample.rate..<(5 * MicSample.rate))
        try cable.send(cut)
        // The first copy fits at full rate. Even half rate cannot stage a second eight seconds.
        cable.link.recall(try take.sketch(name: "M013000", trim: take.frames.indices))
        let offer = try XCTUnwrap(cable.queue.popLast())
        for reply in try device.exchange(offer, script: "wait 60\nexpect ask 0") { cable.link.receive(reply) }
        guard case .failed(.full) = cable.link.status else { return XCTFail("Expected bank full") }
        XCTAssertEqual(try cable.samples().map(\.project), original)
        try device.run("tap SAVE\nwait 100\nexpect dirty 0\nusb unplug\nreboot\nwait 300\nprojload 1\nwait 80\nexpect rate32 22050\nexpect par2.e1 49")
        try device.run("peakreset\nplay 2 60 on 100\nwait 400\nexpect peak_db_min -66\nplay 2 60 off")
    }

    func testTrackSampleFailedReplacementPreservesSavedSound() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        // One ADPCM block with a checkpoint and no slices. No installed bank required.
        var record = Data(repeating: 0, count: 108)
        record[0] = 65; record[12] = 44; record[16] = 40; record[20] = 128
        record[32] = 60; record[36] = 0x80; record[37] = 0x3e
        let first = try Sketch.captured(record, as: .sample)
        try device.run("wait 300\ntrack 2\nwait 80")
        let header = Frame.encode(record.count) + Frame.encode(Int(first.checksum), width: 5)
        for legacy: UInt8 in [4, 6, 8] {
            let refused = try device.exchange(Frame(.offer, 10, [legacy] + header).bytes, script: "expect ask 0")
            XCTAssertEqual(refused, [Frame(.cancel, 10, [6]).bytes])
        }
        try cable.send(first)
        try device.run("wait 80\nexpect par2.e1 49\nexpect rate32 16000\ntap SAVE\nwait 100\nexpect projslot 1")
        record[0] = 66; record[36] = 0xc0; record[37] = 0x5d
        // A complete flash record with a bad wire CRC must never be published.
        let get = try device.exchange(Frame(.offer, 11, [10] + header).bytes, script: "wait 80\nexpect ask 0")
        XCTAssertEqual(get, [Frame(.get, 11, Frame.encode(0)).bytes])
        let rejected = try device.exchange(Frame(.data, 11, Frame.encode(0) + Frame.pack(record)).bytes)
        XCTAssertEqual(rejected, [Frame(.cancel, 11, [3]).bytes])
        try device.run("wait 80\nexpect rate31 0\nexpect par2.e1 49\nflash_fail 1")
        // Audition does not write the project. A failed explicit SAVE must
        // leave it detached and must not overwrite the previous saved take.
        try cable.send(Sketch.captured(record, as: .sample))
        try device.run("wait 4100\nexpect rate31 24000\nexpect rate32 16000\nexpect par2.e1 48\nexpect projslot 0")
        try device.run("tap SAVE\nwait 80\nexpect ask 1\ntap SEL\nwait 100\nflash_fail 0\nwait 4100\nexpect projslot 0\nexpect dirty 1\nexpect par2.e1 48")
        try device.run("usb unplug\nreboot\nwait 300\nprojload 1\nwait 80\nexpect rate31 0\nexpect rate32 16000\nexpect par2.e1 49")
    }

    func testActiveTrackSampleOfflineAndReclamation() throws {
        let device = try Instrument(), cable = Cable(device)
        defer { device.stop() }
        // Use a standard LSMP v3 image. Two sectors of ADPCM, two slices, loop.
        var bank = Data(repeating: 0, count: 2048 + 4 + 512 + 8192)
        func write(_ i: Int, _ v: Int) {
            for j in 0..<4 { bank[i+j] = UInt8(truncatingIfNeeded: v >> (8*j)) }
        }
        write(0, 0x504D534C); bank[4] = 3; bank[6] = 1
        write(8, bank.count - 2048); write(16, SampleBank.capacity)
        bank.replaceSubrange(64..<68, with: "Bell".utf8)
        write(76, 2564); write(80, 2052); write(84, 16384); write(88, 4096); write(92, 16384)
        bank[96] = 60; bank[99] = 2; write(100, 16000); bank[2051] = 128
        for i in 2564..<bank.count { bank[i] = UInt8(truncatingIfNeeded: i) }
        write(12, Int(Project.checksum(bank.dropFirst(2048))))
        try bank.write(to: device.directory.appendingPathComponent("bank.bin"))
        try device.run("wait 300\nsamples bank.bin\nwait 80\nexpect user 1")
        let item = try XCTUnwrap(cable.samples().first)
        XCTAssertEqual(item.name, "Bell")
        XCTAssertEqual(item.sampleDuration, 1.024)
        let library = Library(folder: device.directory.appendingPathComponent("samples"))
        try library.save(item)
        let copy = try XCTUnwrap(library.read().sketches.first)
        XCTAssertEqual(item, copy)
        try device.run("track 2\nwait 80")
        // Drop USB after the first sector has already been staged.
        cable.link.recall(copy)
        for i in 0..<25 {
            let msg = try XCTUnwrap(cable.queue.first)
            cable.queue.removeFirst()
            for reply in try device.exchange(msg, script: i == 0 ? "wait 80\nexpect ask 0" : "") {
                cable.link.receive(reply)
            }
        }
        cable.queue.removeAll()
        cable.link.disconnect()
        try device.run("usb unplug\nwait 100\nusb plug\nwait 100\nexpect user 1")
        XCTAssertEqual(try cable.samples().map(\.project), [item.project])
        try cable.send(copy)
        try device.run("wait 80\nexpect user 1\nexpect userbytes 8708\nexpect rate32 16000\nexpect par2.engine 6\nexpect par2.e1 49\nexpect dirty 1")
        var alternate = item.project
        alternate[36] = 0xC0; alternate[37] = 0x5D // 24 kHz
        let other = try Sketch.captured(alternate, as: .sample)
        try device.run("track 1\nwait 100\nexpect rate32 16000")
        try cable.send(other)
        // The first record spans three sectors. The second starts at User 29.
        try device.run("wait 80\nexpect user 1\nexpect rate32 16000\nexpect rate29 24000\nexpect par1.e1 46")
        XCTAssertEqual(try cable.samples().map(\.project), [item.project])
        try device.run("tap SAVE\nwait 100\nexpect dirty 0\nusb unplug\nreboot\nwait 300\nprojload 1\nwait 100\nexpect rate32 16000\nexpect rate29 24000\nexpect par1.e1 46\nexpect par2.e1 49\nexpect rate1 16000")
        // Two projects pin the same samples. Replacing one track in only one
        // project doesn't release its audio or change the other project.
        try device.run("projsave 2\nknob 2 e1 0\nprojsave 2\nexpect rate32 16000\nreboot\nwait 300\nprojload 1\nwait 100\nexpect par2.e1 49\nexpect rate32 16000")
        // An inactive pattern's sample lock is enough to keep the audio.
        try device.run("step 2 2 1 60 100\nlock 2 2 1 e1 49\nknob 2 e1 0\nprojsave 1\nexpect rate32 16000")
        try device.run("reboot\nwait 300\nprojload 1\nwait 100\nexpect lock 2 2 1 e1 49\nexpect rate32 16000")
        try device.run("knob 2 engine 0\nprojsave 1\nexpect rate32 0\nexpect rate29 24000\nreboot\nwait 300\nprojload 1\nwait 100\nexpect rate32 0\nexpect rate29 24000")
        try device.run("usb plug\ntrack 2\nwait 100")
        try cable.send(other)
        try device.run("wait 80\nexpect rate32 24000\nexpect par2.e1 49\nexpect rate29 24000\nexpect userbytes 8708")
    }

    func testFirmwareRoundTrip() throws {
        let device = try Instrument()
        defer { device.stop() }
        let library = Library(folder: device.directory.appendingPathComponent("phone"))
        var outgoing = [[UInt8]]()
        let link = Transfer(persist: library.save, send: { outgoing.append($0) })
        func pump(_ replies: [[UInt8]]) throws {
            var frames = replies
            for _ in 0..<150 {
                for message in frames { link.receive(message) }
                if outgoing.isEmpty { return }
                frames = try device.exchange(outgoing.removeFirst())
            }
            XCTFail("Transfer did not terminate")
        }
        try device.run(setup)
        try pump(device.run(capture))
        guard case .saved = link.status else { return XCTFail("Capture: \(link.status)") }
        try device.run("wait 100\nexpect store_tries 0\nexpect projslot 1\nexpect dirty 1")
        let sketch = try XCTUnwrap(library.read().sketches.first)
        XCTAssertEqual(sketch.tempo, 1323)
        try device.run("tapkey w4\nbpm 102\nwait 60\nexpect tempo 102")
        for button in ["HOME", "SEL"] {
            link.recall(sketch)
            try pump(device.exchange(outgoing.removeFirst(), script: "wait 40\nexpect ask 1\ntap \(button)\nwait 50"))
            if button == "HOME" {
                guard case .failed(.declined) = link.status else { return XCTFail("Cancel: \(link.status)") }
                try device.run("expect tempo 102\nexpect projslot 1\nexpect store_tries 0")
            }
        }
        guard case .loaded = link.status else { return XCTFail("Recall: \(link.status)") }
        // Let LOOM's normal three-second autosave deadline pass. A recall owns no slot.
        try device.run("wait 4100\nexpect ask 0\nexpect tempo 132\nexpect note 1 1 1 60\nexpect note 1 1 5 60\nexpect dirty 1\nexpect projslot 0\nexpect store_tries 0")
        try pump(device.run(capture))
        let copies = try library.read().sketches
        XCTAssertEqual(copies.count, 2)
        XCTAssertEqual(copies.first?.tempo, 1323)
        // The ordinary LOOM loader normalizes unused song slots and parameter defaults.
        // Once normalized, a second recall and capture must match byte for byte.
        let normalized = try XCTUnwrap(copies.first)
        link.recall(normalized)
        try pump(device.exchange(outgoing.removeFirst(), script: "wait 40\ntap SEL\nwait 50"))
        try device.run("wait 100\nexpect store_tries 0\nexpect projslot 0")
        try pump(device.run(capture))
        let repeated = try library.read().sketches
        XCTAssertEqual(repeated.count, 3)
        XCTAssertEqual(repeated.first?.project, normalized.project)
    }

    func testShortcutDoesNotFallThroughToSlotSave() throws {
        let device = try Instrument()
        defer { device.stop() }
        try device.run(setup + "\nusb unplug\nwait 100")
        XCTAssertTrue(try device.run(capture).isEmpty)
        try device.run("expect dirty 1\nexpect store_tries 0\nusb plug\nwait 100\ntap PLAY\nwait 100\nexpect playing 1")
        XCTAssertTrue(try device.run(capture).isEmpty)
        try device.run("expect playing 1\nexpect dirty 1\nexpect store_tries 0\ntap PLAY\nwait 100")
        let offer = try XCTUnwrap(device.run(capture).first.flatMap(Frame.init))
        XCTAssertEqual(offer.command, .offer)
    }

    func testInterruptedRecallLeavesLiveProjectUntouched() throws {
        let device = try Instrument()
        defer { device.stop() }
        try device.run(setup)
        let offer = Frame(.offer, 42, [1] + Frame.encode(1000) + Frame.encode(0, width: 5))
        let first = Frame(.data, 42, Frame.encode(0) + Frame.pack(Data(repeating: 0, count: Frame.chunk)))
        let get = Frame(.get, 42, Frame.encode(0)).bytes
        for interruption in ["usb unplug\nwait 100\nusb plug\nwait 100", "wait 4200"] {
            let response = try device.exchange(offer.bytes, script: "wait 50\nexpect ask 1\ntap SEL\nwait 50")
            XCTAssertEqual(response, [get])
            XCTAssertEqual(try device.exchange(first.bytes), [Frame(.get, 42, Frame.encode(Frame.chunk)).bytes])
            try device.run(interruption + "\nexpect ask 0\nexpect tempo 132\nexpect note 1 1 1 60\nexpect note 1 1 5 60\nexpect projslot 1")
        }
        // A cancelled session must release the screen buffer and allow a new transfer.
        XCTAssertEqual(try device.run(capture).first.flatMap(Frame.init)?.command, .offer)
    }

    func testFirmwareRejectsDamageAndRecovers() throws {
        let device = try Instrument()
        defer { device.stop() }
        var outgoing = [[UInt8]]()
        var saved: Sketch?
        let link = Transfer(persist: { saved = $0 }, send: { outgoing.append($0) })
        try device.run(setup)
        let start = try device.run(capture)
        XCTAssertEqual(start.count, 1)
        try device.run("usb unplug\nwait 100\nusb plug\nwait 100\nexpect tempo 132\nexpect store_tries 0")
        for response in try device.run(capture) { link.receive(response) }
        for _ in 0..<150 where !outgoing.isEmpty {
            for response in try device.exchange(outgoing.removeFirst()) { link.receive(response) }
        }
        let sketch = try XCTUnwrap(saved)
        try device.run("wait 100\nbpm 99\nwait 100")
        for validCRC in [false, true] {
            var bytes = sketch.project
            bytes[4] = 0x80 // impossible LZ backreference at the first byte
            let crc = validCRC ? Project.checksum(bytes) : sketch.checksum
            let header = Frame.encode(bytes.count) + Frame.encode(Int(crc), width: 5)
            let offer = Frame(.offer, 23, [1] + header)
            var reply = try device.exchange(offer.bytes, script: "wait 50\nexpect ask 1\ntap SEL\nwait 50")
            for i in stride(from: 0, to: bytes.count, by: Frame.chunk) {
                XCTAssertEqual(reply, [Frame(.get, 23, Frame.encode(i)).bytes])
                let data = bytes[i..<min(i + Frame.chunk, bytes.count)]
                reply = try device.exchange(Frame(.data, 23, Frame.encode(i) + Frame.pack(data)).bytes)
            }
            XCTAssertEqual(reply, [Frame(.cancel, 23, [3]).bytes])
            try device.run("wait 100\nexpect tempo 99\nexpect projslot 1\nexpect dirty 1\nexpect store_tries 0")
        }
        link.recall(sketch)
        let expired = try device.exchange(outgoing.removeFirst(), script: "wait 21000\nexpect ask 0\nexpect tempo 99")
        for frame in expired { link.receive(frame) }
        guard case .failed(.waiting) = link.status else { return XCTFail("Timeout: \(link.status)") }
    }
}
#endif
