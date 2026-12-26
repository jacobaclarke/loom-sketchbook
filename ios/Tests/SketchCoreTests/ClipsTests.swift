import CLoomDSP
import Foundation
import XCTest
@testable import SketchCore

final class ClipsTests: XCTestCase {
    private func command(_ op: UInt8, lane: UInt8 = 3, tag: UInt8 = 127) -> [UInt8] {
        [0xf0, 0x7d, 0x4c, 0x43, 1, op, lane, tag, 1, 2, 3, 4, 12, 126, 127, 64, 2, 0xf7]
    }

    func testLiveRecordingPeakSnapshotsAreOptInAndPreserveTransients() throws {
        var meter = ClipMonitor.Meter()
        XCTAssertNil(ClipCommand(command(2))?.livePeaks(meter)) // Older firmware.
        for op: UInt8 in [2, 11, 12, 3] {
            var request = command(op, lane: 2, tag: 42)
            request[16] |= 8
            if op == 3 { XCTAssertNil(ClipCommand(request)) }
            else { XCTAssertTrue(try XCTUnwrap(ClipCommand(request)).requestsLivePeaks) }
        }
        var request = command(2, lane: 2, tag: 42)
        request[16] |= 8
        let capture = try XCTUnwrap(ClipCommand(request))
        let header: [UInt8] = [0xf0, 0x7d, 0x4c, 0x43, 1, 74, 2, 42]
        XCTAssertEqual(capture.livePeaks(meter), header + [0, 0xf7])
        meter.sample(seconds: 0.25, decibels: -10)
        meter.sample(seconds: 0.5, decibels: -30)
        meter.sample(seconds: 0.75, decibels: -20)
        meter.sample(seconds: 1.25, decibels: -60)
        XCTAssertEqual(capture.livePeaks(meter), header + [105, 84, 0, 0xf7])
        meter.sample(seconds: 60, decibels: 0)
        let full = try XCTUnwrap(capture.livePeaks(meter))
        XCTAssertEqual(full.count, 105)
        XCTAssertEqual(Array(full.suffix(2)), [127, 0xf7])
    }

    func testClipFXRejectsPartialOrOutOfRangeSnapshots() throws {
        var frame: [UInt8] = [0xf0, 0x7d, 0x4c, 0x43, 1, 26, 48, 9, 20, 1, 30, 2]
        frame += Array(repeating: 0, count: 12) + [0xf7]
        let mix = try XCTUnwrap(ClipFX(frame))
        XCTAssertEqual(mix.lanes.count, 11)
        XCTAssertEqual(mix.lanes[0].seconds, 0.5)
        XCTAssertEqual(mix.lanes[1].seconds, 0.25)
        XCTAssertNil(ClipCommand(frame))
        XCTAssertNil(ClipFX(Array(frame.dropLast())))
        for (index, byte) in [(0, 0), (5, 25), (7, 0), (8, 101), (9, 3), (22, 127), (23, 3), (24, 0)] {
            var bad = frame
            bad[index] = UInt8(byte)
            XCTAssertNil(ClipFX(bad))
        }
        frame[6] = 72; frame[7] = 1 // 20 BPM: clamp to the audio unit's range
        XCTAssertEqual(ClipFX(frame)?.lanes[0].seconds, 2)
    }

    func testClipFXExtendedFrameRejectsInvalidInserts() throws {
        var frame: [UInt8] = [0xf0, 0x7d, 0x4c, 0x43, 1, 26, 48, 9]
        frame += Array(repeating: 0, count: 36) + [0xf7]
        frame[39] = 14; frame[40] = 2; frame[43] = 127
        XCTAssertEqual(ClipFX(frame)?.lanes[3].insert?.mix, 127)
        for (id, first): (UInt8, UInt8) in [(16, 0), (18, 0), (20, 0), (14, 3), (19, 24), (1, 128)] {
            frame[39] = id; frame[40] = first
            XCTAssertNil(ClipFX(frame))
        }
        frame.remove(at: 40)
        XCTAssertNil(ClipFX(frame))
    }

    func testClipFXRackSurvivesCoreMIDIPacketBoundaries() throws {
        var rack: [UInt8] = [0xf0, 0x7d, 0x4c, 0x43, 1, 26, 48, 9]
        rack += Array(repeating: 0, count: ClipFX.slotFrameSize - 9)
        XCTAssertEqual(ClipFX(rack + [0xf7])?.lanes.map(\.denoise), Array(repeating: 35, count: 11))
        XCTAssertNil(ClipFX(rack + [0, 1, 2, 101, 0xf7]))
        XCTAssertNil(ClipFX(rack + [0, 1, 2, 0xf7]))
        rack += [0, 35, 50, 100, 0xf7]
        rack[8] = 75     // C1 reverb
        rack[99] = 45    // C4, slot 4
        rack[103] = 127
        var framer = FM1Framer()
        let whole = try XCTUnwrap(framer.receive(rack).first.flatMap(ClipFX.init))
        XCTAssertEqual(whole.lanes.map(\.denoise), [0, 35, 50, 100] + Array(repeating: 35, count: 7))
        XCTAssertEqual(whole.lanes[0].reverb, 75)
        XCTAssertEqual(whole.lanes[3].slots[3]?.mix, 127)
        let hit = command(4)
        for split in 1..<rack.count {
            XCTAssertTrue(framer.receive(Array(rack.prefix(split))).isEmpty)
            let rest = [UInt8(0xf8)] + rack.dropFirst(split) + hit
            XCTAssertEqual(framer.receive(Array(rest)), [rack, hit], "Split at \(split)")
        }
    }

    func testLegacyFXPadsAllSevenUnusedLanesWithPlaybackDefaults() throws {
        let defaults = ClipFX.playbackDefaults.lanes
        XCTAssertEqual(defaults.count, 11)
        for size in [25, 45, 105, 169, 173] {
            var bytes: [UInt8] = [240, 125, 76, 67, 1, 26, 48, 9]
            bytes += Array(repeating: 0, count: size - 9) + [247]
            bytes[20] = 100
            let mix = try XCTUnwrap(ClipFX(bytes))
            XCTAssertEqual(mix.lanes[3].reverb, 100)
            XCTAssertEqual(mix.lanes.dropFirst(4), defaults.dropFirst(4), "size \(size)")
        }
    }

    func testElevenLaneRackAndNegotiation() throws {
        XCTAssertEqual(ClipCommand.laneCount, 11)

        var rack: [UInt8] = [240, 125, 76, 67, 1, 26, 48, 9]
        for lane: UInt8 in 0...10 { rack += [lane, 1, 100 - lane, 2] }
        for slot: UInt8 in 0...3 {
            for lane: UInt8 in 0...10 { rack += [20 + slot, lane, slot, 0, 127] }
        }
        for slot: UInt8 in 0...3 {
            for lane: UInt8 in 0...10 { rack += [slot, lane, 3, 4] }
        }
        rack += Array(90...100) + [247]
        XCTAssertEqual(rack.count, 460)
        let mix = try XCTUnwrap(ClipFX(rack))
        XCTAssertEqual(mix.lanes.count, 11)
        for (i, lane) in mix.lanes.enumerated() {
            XCTAssertEqual(lane.reverb, Float(i))
            XCTAssertEqual(lane.delay, Float(100 - i))
            XCTAssertEqual(lane.space, .hall)
            XCTAssertEqual(lane.seconds, 0.5)
            XCTAssertEqual(lane.denoise, UInt8(90 + i))
            XCTAssertEqual(lane.slots.count, 4)
            for (slot, insert) in lane.slots.enumerated() {
                XCTAssertEqual(insert?.id, UInt8(20 + slot))
                XCTAssertEqual(insert?.first, UInt8(i))
                XCTAssertEqual(insert?.changes, [UInt8(slot), UInt8(i), 3, 4])
            }
        }
        for (offset, byte): (Int, UInt8) in [(48, 101), (51, 3), (267, 46), (447, 128), (458, 101)] {
            var invalid = rack
            invalid[offset] = byte
            XCTAssertNil(ClipFX(invalid), "offset \(offset)")
        }
        XCTAssertNil(ClipFX(Array(rack.dropLast(2)) + [247]))
        var framer = FM1Framer()
        let hit = command(4, lane: 10)
        for split in 1..<rack.count {
            XCTAssertTrue(framer.receive(Array(rack.prefix(split))).isEmpty)
            let rest = [UInt8(0xf8)] + rack.dropFirst(split) + hit
            XCTAssertEqual(framer.receive(Array(rest)), [rack, hit], "Split at \(split)")
        }
        // An overlong frame must be discarded, not truncated into a valid rack.
        let overflow = Array(rack.dropLast()) + [UInt8](repeating: 0, count: ClipFX.busFrameSize - rack.count + 1) + [0xf7]
        XCTAssertEqual(framer.receive(overflow + hit + rack), [hit, rack])
    }

    private func cleaned(_ input: [Float]) -> [Float] {
        var result = [Float](repeating: .nan, count: input.count)
        loom_take_clean(input, &result, UInt32(input.count))
        return result
    }

    func testTakeDenoiseSuppressesHissDuringSustainedNoteWithoutNoiseSample() throws {
        // No silent lead-in or gaps. The old downward expander could not
        // clean noise within an open band. Measure error against a known stem.
        let count = ListeningPCM.rate
        var seed: UInt32 = 4391
        let tone = (0..<count).map { Float(0.12 * sin(Double($0) * 2 * .pi * 440 / Double(count))) }
        let source = tone.map { x -> Float in
            seed = seed &* 1664525 &+ 1013904223
            return x + Float(Int32(bitPattern: seed)) * (0.008 / Float(Int32.max))
        }
        let clean = cleaned(source)
        func error(_ audio: [Float]) -> Float {
            zip(audio, tone).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }
        }
        let mix = try XCTUnwrap(loom_take_create())
        defer { loom_take_free(mix) }
        func render(_ amount: UInt8, pan: Float = 0) -> ([Float], [Float]) {
            var left = source, right = clean
            loom_take_set(mix, amount, pan)
            loom_take_run(mix, &left, &right, UInt32(count))
            return (left, right)
        }
        let normal = ClipFX.playbackDefaults.lanes[0].denoise
        XCTAssertEqual(normal, 35)
        let gentle = render(normal)
        XCTAssertEqual(gentle.0, gentle.1)
        XCTAssertLessThan(error(gentle.0), error(source) * 0.55)
        let strong = render(100)
        XCTAssertLessThan(error(strong.0), error(gentle.0) * 0.5)
        let projection = zip(strong.0, tone).reduce(Float(0)) { $0 + $1.0*$1.1 }
        XCTAssertEqual(projection / tone.reduce(0) { $0 + $1*$1 }, 1, accuracy: 0.005)
        let off = render(0)
        XCTAssertEqual(off.0.dropFirst(128), source.dropFirst(128)) // after the short knob ramp
        XCTAssertEqual(off.0, off.1)
        let panned = render(0, pan: 1)
        XCTAssertTrue(panned.0.dropFirst(128).allSatisfy { $0 == 0 })
        XCTAssertEqual(panned.1, source)
    }

    func testTakeDenoiseReducesRoomToneWithoutDelayingAttacks() {
        var room = (0..<16391).map { Float(0.001) * sin(Float($0) * 0.014) }
        for index in [0, 8097, room.count-1] { room[index] = 0.8 }
        let output = cleaned(room)
        for index in [0, 8097, room.count-1] { XCTAssertEqual(output[index], 0.8, accuracy: 0.005) }
        func power(_ signal: [Float]) -> Float { signal[2048..<7000].reduce(0) { $0 + $1*$1 } }
        XCTAssertLessThan(power(output), power(room)*0.25)
        XCTAssertEqual(cleaned([1, 0, 0, 0]), [1, 0, 0, 0])
        let silence = [Float](repeating: 0, count: 8001)
        XCTAssertEqual(cleaned(silence), silence)
        XCTAssertEqual(cleaned(room), output) // no profile carryover from other takes
    }

    func testClipFXRackRejectsBadLastSlotAndPreservesGaps() throws {
        var frame: [UInt8] = [0xf0, 0x7d, 0x4c, 0x43, 1, 26, 48, 9]
        frame += Array(repeating: 0, count: 96) + [0xf7]
        frame[99] = 43; frame[103] = 127
        let rack = try XCTUnwrap(ClipFX(frame))
        XCTAssertEqual(rack.lanes[3].slots.map { $0?.id }, [nil, nil, nil, 43])
        XCTAssertTrue(rack.lanes[3].hasTail)
        XCTAssertFalse(rack.lanes[0].hasTail)
        for bad: UInt8 in [16, 18, 46, 127, 128] {
            frame[99] = bad
            XCTAssertNil(ClipFX(frame))
        }
        frame[99] = 45
        frame.remove(at: 100)
        XCTAssertNil(ClipFX(frame))
    }

    func testNativeClipFXRenderTailsAndExtraControls() throws {
        let state = try XCTUnwrap(loom_insert_create())
        defer { loom_insert_free(state) }
        var frame: [UInt8] = [0xf0, 0x7d, 0x4c, 0x43, 1, 26, 48, 9]
        frame += Array(repeating: 0, count: ClipFX.slotFrameSize - 9) + [0xf7]
        func render(id: UInt8, change: UInt8) throws -> [Float] {
            // Last lane and last slot exercise both banks' end offsets.
            frame[99...103] = [id, 64, 80, 56, 100]
            frame[164] = change
            let lane = try XCTUnwrap(ClipFX(frame)).lanes[3]
            XCTAssertTrue(lane.hasTail)
            lane.applyInserts(to: state)
            loom_insert_reset(state)
            var l = [Float](repeating: 0, count: 66151), r = l
            for i in 0..<1024 { l[i] = 0.4 * sin(Float(i) * 0.123); r[i] = -0.5 * l[i] }
            XCTAssertEqual(loom_insert_run(state, &l, &r, UInt32(l.count)), 1)
            XCTAssertTrue((l + r).allSatisfy { $0.isFinite && abs($0) < 10 })
            XCTAssertTrue(l.dropFirst(1100).contains { abs($0) > 0.00001 }, "No tail: \(id) / \(change)")
            return l
        }
        let standard = try render(id: 18, change: 0)
        for type: UInt8 in 0..<12 {
            XCTAssertFalse(try render(id: 18, change: type ^ 12) == standard, "Type \(type)")
        }
        frame[164] = 13 ^ 12
        XCTAssertNil(ClipFX(frame))
        let delay = try render(id: 16, change: 0)
        XCTAssertFalse(try render(id: 16, change: 31) == delay)
    }

    func testClipFXRackSerialOrderBypassAndReset() throws {
        let n = 4411
        let input = (0..<n).map { 0.45 * sin(Float($0) * 0.071) }
        let lane = try XCTUnwrap(loom_insert_create())
        defer { loom_insert_free(lane) }
        func render(_ ids: [UInt8], _ signal: [Float]) -> [Float] {
            let records = ids.flatMap { [$0, 87, 74, 61, 103] as [UInt8] }
            loom_rack_set(lane, records, 1200)
            loom_insert_reset(lane)
            var l = signal, r = signal.map { -0.4 * $0 }
            _ = loom_insert_run(lane, &l, &r, UInt32(n))
            XCTAssertTrue((l + r).allSatisfy { $0.isFinite })
            return l
        }
        XCTAssertEqual(render([0, 0, 0, 0], input), input)
        let ids: [UInt8] = [20, 24, 44, 26]
        let chain = render(ids, input)
        var serial = input
        for id in ids { serial = render([id, 0, 0, 0], serial) }
        XCTAssertEqual(chain, serial)
        XCTAssertFalse(chain == render(ids.reversed(), input))
        XCTAssertEqual(chain, render(ids, input))
        XCTAssertEqual(render([0, 44, 0, 0], input), render([0, 0, 0, 44], input))
    }

    func testClipFXAudioEachInsertProcessesStereoAndResetsIndependently() throws {
        let lane = try XCTUnwrap(loom_insert_create()), dry = try XCTUnwrap(loom_insert_create())
        defer { loom_insert_free(lane); loom_insert_free(dry) }
        let n = 32769  // beyond rumble’s longest line (503 × 32), plus a one-frame remainder
        let input = (0..<n).map { 0.2 * sin(Float($0) * 0.071) }
        let side = input.map { -0.4 * $0 }
        var l = input, r = side
        for id: UInt8 in [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 17, 19] {
            loom_insert_set(lane, id, id == 14 || id == 19 ? 1 : 91, 94, 61, 97, 1200)
            l = input; r = side
            XCTAssertEqual(loom_insert_run(lane, &l, &r, UInt32(n)), 1)
            for (output, source) in [(l, input), (r, side)] {
                XCTAssertTrue(output.allSatisfy { $0.isFinite && abs($0) < 10 }, "ID \(id)")
                XCTAssertFalse(output.suffix(4096).elementsEqual(source.suffix(4096)), "ID \(id)")
            }
            l = input; r = side
            XCTAssertEqual(loom_insert_run(dry, &l, &r, UInt32(n)), 0)
            XCTAssertEqual(l, input); XCTAssertEqual(r, side)
        }
        loom_insert_set(lane, 17, 90, 85, 60, 127, 1200)
        _ = loom_insert_run(lane, &l, &r, UInt32(n))
        loom_insert_reset(lane)
        l = Array(repeating: 0, count: n); r = l
        _ = loom_insert_run(lane, &l, &r, UInt32(n))
        XCTAssertTrue(l.allSatisfy { $0 == 0 } && r.allSatisfy { $0 == 0 })
        loom_insert_set(lane, 17, 90, 85, 60, 0, 1200)
        _ = loom_insert_run(lane, &l, &r, UInt32(n))
        l = input; r = side
        XCTAssertEqual(loom_insert_run(lane, &l, &r, UInt32(n)), 0)
        XCTAssertEqual(l, input); XCTAssertEqual(r, side)
    }

    func testPacketSplittingAndAllSimultaneousVoices() {
        var framer = FM1Framer()
        let one = command(4, lane: 0)
        XCTAssertTrue(framer.receive(Array(one.prefix(6))).isEmpty)
        var rest = [UInt8(0xf8)] + one.dropFirst(6)
        rest += Frame(.poll, 1, []).bytes
        for lane: UInt8 in 1...10 { rest += command(4, lane: lane) }
        let hits = framer.receive(Array(rest)).compactMap(ClipCommand.init)
        XCTAssertEqual(hits.map(\.lane), Array(0...10))
        var launches = ClipLaunchQueue()
        for hit in hits { launches.receive(hit) }
        XCTAssertEqual(launches.pending.count, 11)
        if let stop = ClipCommand(command(24, lane: 10)) { launches.receive(stop) }
        XCTAssertEqual(launches.pending.keys.sorted(), Array(0...9))
        XCTAssertEqual(hits.first?.takeID, 1 + 2 * 128 + 3 * 16384 + 4 * 2097152)
        XCTAssertTrue(hits.allSatisfy { $0.op == .trigger && $0.mode == .reverse && $0.reply(.ready) == nil })
    }

    func testEmptySlotAndFullWidthTakeID() throws {
        var info: [UInt8] = [0xf0, 0x7d, 0x4c, 0x43, 1, 1, 0, 0, 0, 0, 0, 0, 0, 127, 100, 64, 0, 0xf7]
        let empty = try XCTUnwrap(ClipCommand(info))
        XCTAssertEqual(empty.takeID, 0)
        let reply = try XCTUnwrap(empty.reply(.ready))
        XCTAssertEqual(reply.count, 112)
        XCTAssertTrue(reply[6...110].allSatisfy { $0 == 0 })
        info[8...11] = [127, 127, 127, 127]
        let full = try XCTUnwrap(ClipCommand(info))
        XCTAssertEqual(full.takeID, (1 << 28) - 1)
        XCTAssertEqual(full.reply(.ready, id: full.takeID)?[9...12], info[8...11])
    }

    func testInvalidFramesIgnored() {
        let valid = command(2)
        XCTAssertNil(ClipCommand(Array(valid.dropLast())))
        XCTAssertNil(ClipCommand(valid + [0xf7]))
        for (index, byte): (Int, UInt8) in [(0, 0), (2, 70), (4, 2), (5, 0), (5, 65), (6, 11), (8, 128),
                                            (12, 126), (13, 0), (14, 128), (16, 4), (17, 0)] {
            var invalid = valid
            invalid[index] = byte
            XCTAssertNil(ClipCommand(invalid), "index \(index)")
        }
    }

    func testGridTrimUsesRecordedTempoAndExactSampleBoundaries() throws {
        func grid(_ op: UInt8, _ bpm: Int, _ start: Int, _ end: Int) -> [UInt8] {
            Array(command(op, tag: 1).dropLast()) + [bpm, start, end].flatMap { Frame.encode($0, width: 2) } + [0xf7]
        }
        let prepped = try XCTUnwrap(ClipCommand(grid(10, 1200, 1, 5)))
        let hit = try XCTUnwrap(ClipCommand(grid(4, 1200, 1, 5)))
        XCTAssertEqual(hit.trim(frames: 48_000, rate: 48_000), 6_000..<30_000)
        XCTAssertEqual(hit.trim(frames: 100, rate: 100), 13..<63)
        XCTAssertTrue(prepped.sharesSlice(with: hit))
        XCTAssertFalse(hit.sharesSlice(with: try XCTUnwrap(ClipCommand(grid(4, 900, 1, 5)))))
        XCTAssertFalse(hit.sharesSlice(with: try XCTUnwrap(ClipCommand(command(4)))))
        let tail = try XCTUnwrap(ClipCommand(grid(18, 1200, 1, 2047)))
        XCTAssertEqual(tail.trim(frames: 14_000, rate: 48_000), 6_000..<14_000)
        for malformed in [grid(1, 1200, 1, 5), grid(4, 199, 1, 5), grid(4, 1200, 5, 5), grid(4, 1200, 5, 2048)] {
            XCTAssertNil(ClipCommand(malformed))
        }
    }

    func testTempoFollowRequiresNegotiatedLaunchWithCaptureGrid() throws {
        let prefix: [UInt8] = [0xf0, 0x7d, 0x4c, 0x43, 1, 29, 0, 0, 0, 0, 0, 0]
        func tempo(_ bpm: Int) -> [UInt8] { prefix + Frame.encode(bpm, width: 2) + [0, 0, 0, 0xf7] }
        XCTAssertEqual(ClipCommand(tempo(1800))?.projectTempo, 1800)
        XCTAssertNil(ClipCommand(tempo(199)))
        XCTAssertNil(ClipCommand(tempo(4001)))
        var malformed = tempo(1200)
        malformed[6] = 1
        XCTAssertNil(ClipCommand(malformed))

        var hit = command(4)
        let grid = [1200, 0, 2047].flatMap { Frame.encode($0, width: 2) }
        hit.insert(contentsOf: grid, at: 17)
        let audition = try XCTUnwrap(ClipCommand(hit))
        XCTAssertEqual(audition.playbackRate(at: 1800), 1)
        hit[16] |= 4
        let synced = try XCTUnwrap(ClipCommand(hit))
        XCTAssertEqual(synced.mode, .reverse)
        XCTAssertTrue(synced.sharesSlice(with: audition))
        XCTAssertEqual(synced.playbackRate(at: 1800), 1.5)
        XCTAssertEqual(synced.playbackRate(at: 900), 0.75)
        XCTAssertEqual(synced.playbackRate(at: nil), 1)
        hit.removeSubrange(17..<23)
        XCTAssertNil(ClipCommand(hit))
    }

    func testOnlyVerseSurvivesSceneBoundary() throws {
        let scene = try XCTUnwrap(ClipCommand(command(5, lane: 1)))
        let stop = try XCTUnwrap(ClipCommand(command(5, lane: 0)))
        for mode: UInt8 in 0...3 {
            var bytes = command(4)
            bytes[16] = mode
            let voice = try XCTUnwrap(ClipCommand(bytes))
            XCTAssertEqual(scene.stops(voice), mode != 3)
            XCTAssertTrue(stop.stops(voice))
            XCTAssertFalse(voice.stops(voice))
        }
    }

    func testRecordingOwnershipAndReplyPolicy() throws {
        let start = try XCTUnwrap(ClipCommand(command(2)))
        for op: UInt8 in [3, 9] {
            XCTAssertTrue(try XCTUnwrap(ClipCommand(command(op))).matchesCapture(start))
            XCTAssertFalse(try XCTUnwrap(ClipCommand(command(op, lane: 0))).matchesCapture(start))
            XCTAssertFalse(try XCTUnwrap(ClipCommand(command(op, tag: 0))).matchesCapture(start))
        }
        for op: UInt8 in 1...10 {
            let reply = try XCTUnwrap(ClipCommand(command(op))).reply(.error)
            if [4, 5, 8, 9, 10].contains(op) { XCTAssertNil(reply); continue }
            let bytes = try XCTUnwrap(reply)
            XCTAssertEqual(bytes, [0xf0, 0x7d, 0x4c, 0x43, 1, 65, 3, 127, 3] + [UInt8](repeating: 0, count: 102) + [0xf7])
        }
    }

    func testReplyWireOrderAndNormalizedAbsolutePeaks() throws {
        var samples = [Float](repeating: 0, count: 192)
        samples[0] = 0.1
        samples[1] = -0.5
        samples[2] = 0.25
        samples[191] = -0.125
        let preview = samples.withUnsafeBufferPointer { ClipPreview(samples: $0, sampleRate: 96) }
        let request = try XCTUnwrap(ClipCommand(command(1)))
        let bytes = try XCTUnwrap(request.reply(.ready, id: request.takeID, preview: preview))
        XCTAssertEqual(bytes.count, 112)
        XCTAssertEqual(Array(bytes.prefix(17)), [0xf0, 0x7d, 0x4c, 0x43, 1, 65, 3, 127, 0, 1, 2, 3, 4, 72, 1, 127, 64])
        XCTAssertTrue(bytes[17...109].allSatisfy { $0 == 0 })
        XCTAssertEqual(bytes.suffix(2), [32, 0xf7])
        let silent = [Float](repeating: 0, count: 60).withUnsafeBufferPointer { ClipPreview(samples: $0, sampleRate: 1) }
        XCTAssertEqual(silent.centiseconds, 6000)
        XCTAssertEqual(silent.peaks, Array(repeating: 0, count: 96))
    }

    func testPreparedSliceMatchesHitsUntilTakeTrimOrModeChanges() throws {
        let prepared = try XCTUnwrap(ClipCommand(command(10)))
        var hit = command(4, tag: 99)
        hit[14...15] = [40, 0]
        XCTAssertTrue(try XCTUnwrap(ClipCommand(hit)).sharesSlice(with: prepared))
        for index in [8, 12, 13, 16] {
            var changed = hit
            changed[index] -= 1
            XCTAssertFalse(try XCTUnwrap(ClipCommand(changed)).sharesSlice(with: prepared))
        }
    }

    func testTrimAndMix() throws {
        var bytes = command(4)
        let command = try XCTUnwrap(ClipCommand(bytes))
        XCTAssertEqual(command.trim(frames: 1270), 120..<1260)
        XCTAssertEqual(command.trim(frames: 1), 0..<1)
        XCTAssertEqual(command.volume, 1)
        XCTAssertEqual(command.pan, 0)
        bytes[12...16] = [0, 127, 0, 127, 1]
        let loop = try XCTUnwrap(ClipCommand(bytes))
        XCTAssertEqual(loop.trim(frames: 12345), 0..<12345)
        XCTAssertEqual(loop.mode, .loop)
        XCTAssertEqual(loop.volume, 0)
        XCTAssertEqual(loop.pan, 1)
        bytes[15] = 0
        XCTAssertEqual(ClipCommand(bytes)?.pan, -1)
    }

    @MainActor func testClipMonitorRetainsElevenIndependentAssignmentsAndResets() throws {
        let monitor = ClipMonitor()
        XCTAssertEqual(monitor.lanes.count, 11)
        for lane: UInt8 in 0...10 {
            var bytes = command(1, lane: lane)
            bytes[8...11] = [lane + 1, 0, 0, 0]
            let info = try XCTUnwrap(ClipCommand(bytes))
            XCTAssertEqual(info.reply(.ready)?[6], lane)
            monitor.receive(info)
            monitor.showPlayingTake(Int(lane) + 1, in: info.lane)
        }
        XCTAssertEqual(monitor.selected, 10)
        XCTAssertEqual(monitor.lanes.compactMap { $0.sound?.takeID }, Array(1...11))
        XCTAssertEqual(monitor.playingTakes[10], 11)
        monitor.disconnect()
        XCTAssertEqual(monitor.lanes.count, 11)
        XCTAssertTrue(monitor.lanes.allSatisfy { $0.sound == nil })
        XCTAssertTrue(monitor.playingTakes.isEmpty)
        monitor.receive(try XCTUnwrap(ClipCommand(command(2, lane: 10))))
        XCTAssertEqual(monitor.capturing, 10)
        XCTAssertEqual(monitor.selected, 10)
    }

    @MainActor func testClipMonitorFollowsFocusWithoutLosingSharedTakeOrShowingLatePeaks() throws {
        let monitor = ClipMonitor()
        var message = command(1, lane: 1)
        let info = try XCTUnwrap(ClipCommand(message))
        monitor.receive(info)
        message[5] = 10
        message[6] = 2
        monitor.receive(try XCTUnwrap(ClipCommand(message)))
        XCTAssertEqual(monitor.selected, 1)
        let preview = Array(repeating: Float(0.8), count: 127).withUnsafeBufferPointer {
            ClipPreview(samples: $0, sampleRate: 100)
        }
        monitor.describe(id: info.takeID, preview: preview)
        XCTAssertEqual(monitor.lanes[1].range, 12..<126)
        XCTAssertEqual(monitor.lanes[2].preview?.centiseconds, 127)
        message[8...11] = [0, 0, 0, 0]
        monitor.receive(try XCTUnwrap(ClipCommand(message)))
        monitor.describe(id: info.takeID, preview: nil)
        XCTAssertTrue(monitor.lanes[1].missing)
        XCTAssertFalse(monitor.lanes[2].missing)
        XCTAssertNil(monitor.lanes[2].preview)
        monitor.receive(try XCTUnwrap(ClipCommand(command(2))))
        XCTAssertEqual(monitor.capturing, 3)
        monitor.meter = .init()
        monitor.disconnect()
        XCTAssertNil(monitor.meter)
        XCTAssertNil(monitor.capturing)
        XCTAssertFalse(monitor.lanes.contains { $0.sound != nil })
    }

    func testLiveMicMeterClampsAndKeepsPeakWithinEachInterval() {
        var meter = ClipMonitor.Meter()
        meter.sample(seconds: 0.1, decibels: -12)
        meter.sample(seconds: 0.2, decibels: -90)
        XCTAssertEqual(meter.decibels, -60)
        XCTAssertEqual(meter.peaks.first, 101)
        meter.sample(seconds: 0.25, decibels: -30)
        XCTAssertEqual(meter.peaks[1], 63)
        meter.sample(seconds: 61, decibels: 1)
        meter.sample(seconds: .nan, decibels: .nan)
        XCTAssertEqual(meter.peaks.last, 127)
        XCTAssertEqual(meter.seconds, 60)
        XCTAssertEqual(meter.decibels, 0)
    }

    func testPassEdgesRejectGapsRemovePrerollAndKeepPartial() throws {
        var passes = ClipPasses()
        XCTAssertNil(passes.split(frames: 100, rate: 100))
        XCTAssertFalse(passes.mark(number: 2, frame: 0))
        XCTAssertTrue(passes.mark(number: 1, frame: 400))
        XCTAssertFalse(passes.mark(number: 1, frame: 500))
        XCTAssertFalse(passes.mark(number: 2, frame: 400))
        XCTAssertTrue(passes.mark(number: 2, frame: 1400))
        XCTAssertTrue(passes.mark(number: 3, frame: 2400))
        let plan = try XCTUnwrap(passes.split(frames: 2600, rate: 1000))
        XCTAssertEqual(plan.ranges, [400..<1400, 1400..<2400, 2400..<2600])
        XCTAssertEqual(plan.preferred, 1)
        XCTAssertEqual(passes.split(frames: 2410, rate: 1000)?.ranges.count, 2)
        XCTAssertEqual(passes.split(frames: 3400, rate: 1000)?.preferred, 2)
        for n in 4...16 { XCTAssertTrue(passes.mark(number: n, frame: 1000 * n)) }
        XCTAssertFalse(passes.mark(number: 17, frame: 17000))
    }

    func testAlignedAutoKeepsShortAndWrappedPassesAtTheRecordedStep() throws {
        func message(_ op: UInt8, _ arg: UInt8, _ timing: [Int] = []) throws -> ClipCommand {
            var packet = command(op)
            packet[12...16] = [0, 127, arg, 64, 0]
            packet.insert(contentsOf: timing.flatMap { Frame.encode($0, width: 2) }, at: 17)
            return try XCTUnwrap(ClipCommand(packet))
        }
        let arm = try message(12, 126)
        XCTAssertTrue(arm.appendsTakes)
        XCTAssertFalse(try message(12, 0).appendsTakes)
        XCTAssertTrue(try message(12, 127).appendsTakes)
        var passes = ClipPasses()
        let mark = try message(13, 1, [1200, 12, 16])
        XCTAssertFalse(passes.mark(try message(13, 1), capture: arm, frame: 0))
        XCTAssertFalse(passes.mark(mark, capture: try message(12, 127), frame: 0))
        XCTAssertTrue(passes.mark(mark, capture: arm, frame: 10))
        XCTAssertFalse(passes.mark(try message(13, 2, [1200, 0, 16]), capture: arm, frame: 26))
        XCTAssertTrue(passes.mark(try message(13, 2, [1200, 12, 16]), capture: arm, frame: 26))
        // At 16 frames/s, one frame is one 32nd. The second pass crosses the seam.
        let plan = try XCTUnwrap(passes.split(frames: 32, rate: 16))
        func audio(_ range: Range<Int>) throws -> [Int] {
            try passes.chunks(for: range, rate: 16).flatMap { chunk -> [Int] in
                guard let start = chunk.source else { return Array(repeating: 0, count: chunk.count) }
                return Array(start..<(start + chunk.count))
            }
        }
        XCTAssertEqual(try audio(plan.ranges[0]), Array(14..<26) + Array(10..<14))
        XCTAssertEqual(try audio(plan.ranges[1]), [30, 31] + Array(repeating: 0, count: 10) + [26, 27, 28, 29])
        XCTAssertEqual(try audio(26..<28), Array(repeating: 0, count: 12) + [26, 27, 0, 0])
        var trimmed = ClipPasses()
        XCTAssertTrue(trimmed.mark(mark, capture: try message(12, 126, [1200, 2, 2047]), frame: 0))
        let chunks = try trimmed.chunks(for: 0..<1000, rate: 44_100)
        XCTAssertEqual(chunks.map(\.count).reduce(0, +), 55_125)
        XCTAssertEqual(chunks.prefix(while: { $0.source == nil }).map(\.count).reduce(0, +), 44_100)
        var legacy = command(12)
        legacy[12...16] = [63, 127, 126, 64, 0]
        let fraction = try XCTUnwrap(ClipCommand(legacy))
        let prefix = fraction.paddingBeforeCycle(length: 44_100, rate: 44_100)
        XCTAssertEqual(fraction.trim(frames: 44_100 + prefix).count, 44_100)
        var invalid = command(13)
        invalid[14] = 1
        invalid.insert(contentsOf: [1200, 16, 16].flatMap { Frame.encode($0, width: 2) }, at: 17)
        XCTAssertNil(ClipCommand(invalid))
        invalid[19...22] = [0, 0, 65, 7] // 961 32nds > 60 seconds at 120 BPM
        XCTAssertNil(ClipCommand(invalid))
    }

    func testNumberedTakesSurviveReopeningAndRollback() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let files = (0..<3).map { dir.appendingPathComponent("tmp\($0)") }
        for (i, file) in files.enumerated() { try Data([UInt8(i)]).write(to: file) }
        let group = try ClipStore(directory: dir).saveGroup(files)
        let store = ClipStore(directory: dir)
        for (i, id) in group.ids.enumerated() {
            XCTAssertEqual(store.group(for: id)?.ids, group.ids)
            XCTAssertEqual(group.take(i + 1), id)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.file(id))), Data([UInt8(i)]))
        }
        XCTAssertNil(group.take(0))
        XCTAssertNil(group.take(4))
        XCTAssertNil(ClipGroup([1, 1]))
        XCTAssertNil(ClipGroup([1 << 28]))
        try Data([55]).write(to: files[0])
        XCTAssertThrowsError(try store.saveGroup(files))
        XCTAssertEqual(Set(try store.recordings().map(\.id)), Set(group.ids))
        let info = try XCTUnwrap(ClipCommand(command(1)))
        let take = try XCTUnwrap(info.reply(.ready, id: group.ids[1], group: group))
        XCTAssertEqual(take.count, 114)
        XCTAssertEqual(take.suffix(3), [2, 3, 247])
        XCTAssertEqual(info.reply(.ready, id: group.ids[1])?.count, 112)
    }

    func testRemovingTakeForksOnlyThatAssignmentAndKeepsAudio() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let files = try (1...3).map { number in
            let url = dir.appendingPathComponent("input\(number)")
            try Data([UInt8(number)]).write(to: url)
            return url
        }
        let store = ClipStore(directory: dir)
        let original = try store.saveGroup(files)
        let id = try XCTUnwrap(original.take(2))
        XCTAssertThrowsError(try store.forkRemoving(2, from: id, expectedCount: 2))
        XCTAssertThrowsError(try store.forkRemoving(3, from: id, expectedCount: 3))
        let edited = try store.forkRemoving(2, from: id, expectedCount: 3)
        let reopened = ClipStore(directory: dir)
        XCTAssertTrue(Set(edited.ids).isDisjoint(with: original.ids))
        for (i, member) in original.ids.enumerated() {
            XCTAssertEqual(reopened.group(for: member)?.ids, original.ids)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(reopened.file(member))), Data([UInt8(i + 1)]))
        }
        for (member, value) in zip(edited.ids, [UInt8(1), 3]) {
            XCTAssertEqual(reopened.group(for: member)?.ids, edited.ids)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(reopened.file(member))), Data([value]))
        }
        let last = try reopened.forkRemoving(1, from: edited.ids[0], expectedCount: 2)
        XCTAssertEqual(last.ids.count, 1)
        XCTAssertThrowsError(try reopened.forkRemoving(1, from: last.ids[0], expectedCount: 1))
    }

    func testAppendPreservesNumbersAndDefaultAcrossSeparateSessions() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = ClipStore(directory: dir)
        func recording(_ value: UInt8) throws -> URL {
            let url = dir.appendingPathComponent(UUID().uuidString)
            try Data([value]).write(to: url)
            return url
        }
        let first = try store.save(recording(1)) // an existing ordinary single take
        let two = try store.appendTakes([recording(2)], to: first)
        let second = try XCTUnwrap(two.take(2))
        let three = try store.appendTakes([recording(3)], to: second)
        XCTAssertEqual(three.ids.prefix(2), [first, second])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(store.file(first))), Data([1]))
        for id in three.ids { XCTAssertEqual(ClipStore(directory: dir).group(for: id)?.ids, three.ids) }
        let missing = dir.appendingPathComponent("missing")
        XCTAssertThrowsError(try store.appendTakes([recording(4), missing], to: first))
        XCTAssertEqual(store.group(for: first)?.ids, three.ids)
        XCTAssertEqual(Set(try store.recordings().map(\.id)), Set(three.ids))
        let filled = try store.appendTakes((4...16).map { try recording($0) }, to: second)
        XCTAssertEqual(filled.ids.count, 16)
        XCTAssertThrowsError(try store.appendTakes([recording(17)], to: first))
        XCTAssertEqual(store.group(for: first)?.ids, filled.ids)
        let legacy = try store.saveGroup([recording(1), recording(2)])
        let extended = try store.appendTakes([recording(3)], to: legacy.ids[1])
        XCTAssertEqual(store.group(for: legacy.ids[0])?.ids, extended.ids)
        XCTAssertEqual(extended.ids.prefix(2), ArraySlice(legacy.ids))
    }

    func testMicInputPeakReadsBothChannelsAndHonorsStride() {
        var stereo: [Float] = [0, 0.01, .nan, -0.7, 0.2, .infinity]
        stereo.withUnsafeMutableBufferPointer { samples in
            let base = samples.baseAddress!
            XCTAssertEqual(ClipMonitor.inputPeak([base, base + 1], count: 2, frames: 3, stride: 2), 0.7)
            XCTAssertEqual(ClipMonitor.inputPeak([base], count: 1, frames: 3, stride: 2), 0.2)
            XCTAssertEqual(ClipMonitor.inputPeak([base, base + 3], count: 2, frames: 3, stride: 1), 0.7)
        }
    }

    @MainActor func testMicDistinguishesSilentBuffersFromQuietSingingBeforeGain() throws {
        let monitor = ClipMonitor()
        monitor.connected = true
        monitor.usbOutput = true
        monitor.vocalMonitorEnabled = true
        monitor.monitorPeak(0)
        XCTAssertFalse(monitor.receivedMicSignal)
        XCTAssertEqual(monitor.vocalMonitorDB, ClipMonitor.micFloor)
        for gain in [0.05, 1.0] {
            monitor.vocalMonitorLevel = gain
            monitor.monitorPeak(0.0001)
            XCTAssertEqual(try XCTUnwrap(monitor.vocalMonitorDB), -80, accuracy: 0.01)
            XCTAssertTrue(monitor.receivedMicSignal)
        }
        monitor.monitorPeak(0)
        XCTAssertTrue(monitor.receivedMicSignal) // A pause after sound isn't a failed start.
        monitor.resetVocalMonitor(muted: true)
        XCTAssertFalse(monitor.receivedMicSignal)
        XCTAssertNil(monitor.vocalMonitorDB)
    }

    func testOnlyAudibleMonitorStartsRequest128Frames() {
        for use in [ClipMicUse.monitor, .take, .sample, .calibration, .monitorRetry] {
            for audible in [false, true] {
                for rate in [44_100.0, 48_000, 0, .nan] {
                    var requests = [Double]()
                    let short = use.requestBuffer(audible: audible, sampleRate: rate) { requests.append($0) }
                    let monitoring = audible && (use == .monitor || use == .take) && rate > 0
                    XCTAssertEqual(short, monitoring)
                    XCTAssertEqual(requests, [monitoring ? 128 / rate : 0.006])
                }
            }
        }
    }

    func testRejectedMonitorBufferFallsBackToNormal() {
        var requests = [Double]()
        let short = ClipMicUse.monitor.requestBuffer(audible: true, sampleRate: 44_100) {
            requests.append($0)
            if requests.count == 1 { throw CocoaError(.featureUnsupported) }
        }
        XCTAssertFalse(short)
        XCTAssertEqual(requests, [128.0 / 44_100, 0.006])
    }

    @MainActor func testVocalMonitorBeforeDuringAndAfterRecording() throws {
        let monitor = ClipMonitor()
        monitor.connected = true
        monitor.usbOutput = true
        XCTAssertNil(monitor.vocalMonitorGain)
        monitor.vocalMonitorEnabled = true
        monitor.vocalMonitorLevel = 0.2
        XCTAssertEqual(monitor.vocalMonitorGain, 0.2)
        XCTAssertNil(monitor.vocalMonitorDB) // Permission or switch alone isn’t live audio.
        monitor.monitorPeak(0.1)
        XCTAssertEqual(try XCTUnwrap(monitor.vocalMonitorDB), -20, accuracy: 0.01)
        XCTAssertNil(monitor.meter)
        XCTAssertNil(monitor.capturing)
        monitor.receive(try XCTUnwrap(ClipCommand(command(12))))
        XCTAssertNotNil(monitor.capturing)
        XCTAssertEqual(monitor.vocalMonitorGain, 0.2)
        monitor.meter = ClipMonitor.Meter()
        monitor.meter?.sample(seconds: 2, decibels: -12)
        monitor.vocalMonitorLevel = 0
        monitor.resetVocalMonitor(muted: true)
        monitor.monitorPeak(1)
        XCTAssertNil(monitor.vocalMonitorDB)
        XCTAssertNil(monitor.vocalMonitorGain)
        XCTAssertEqual(monitor.meter?.decibels, -12)
        monitor.vocalMonitorLevel = 1
        monitor.monitorPeak(0.5)
        monitor.endCapture()
        XCTAssertNil(monitor.meter)
        XCTAssertEqual(monitor.vocalMonitorGain, 1)
        XCTAssertNotNil(monitor.vocalMonitorDB)
        monitor.disconnect()
        XCTAssertFalse(monitor.vocalMonitorEnabled)
        XCTAssertNil(monitor.vocalMonitorDB)
        XCTAssertNil(monitor.vocalMonitorGain)
    }

    @MainActor func testVocalMonitorRequiresWiredOutputAndRejectsStalePeaks() {
        let monitor = ClipMonitor()
        monitor.vocalMonitorEnabled = true
        XCTAssertNil(monitor.vocalMonitorGain)
        monitor.connected = true
        monitor.monitorPeak(1)
        XCTAssertNil(monitor.vocalMonitorDB)
        XCTAssertNil(monitor.vocalMonitorGain)
        monitor.usbOutput = true
        monitor.vocalMonitorLevel = 2
        XCTAssertEqual(monitor.vocalMonitorGain, 1)
        monitor.monitorPeak(0)
        XCTAssertEqual(monitor.vocalMonitorDB, ClipMonitor.micFloor)
        monitor.resetVocalMonitor(error: "No input")
        monitor.monitorPeak(1)
        XCTAssertNil(monitor.vocalMonitorDB)
        XCTAssertFalse(monitor.vocalMonitorEnabled)
        XCTAssertEqual(monitor.vocalMonitorError, "No input")
        monitor.disconnect()
        XCTAssertNil(monitor.vocalMonitorError)
    }

    @MainActor func testArmedSessionAndThrowIsolation() throws {
        let monitor = ClipMonitor()
        let start = try XCTUnwrap(ClipCommand(command(12)))
        monitor.receive(start)
        XCTAssertEqual(monitor.captureMode, .armPunch)
        var edge = command(13)
        for bad: UInt8 in [0, 17, 127] { edge[14] = bad; XCTAssertNil(ClipCommand(edge)) }
        edge[14] = 1
        let first = try XCTUnwrap(ClipCommand(edge))
        XCTAssertTrue(first.matchesCapture(start))
        XCTAssertTrue(first.stops(start))
        XCTAssertFalse(try first.stops(XCTUnwrap(ClipCommand(command(4, lane: 1)))))
        XCTAssertNil(first.reply(.ready))
        var fx = command(15)
        XCTAssertNil(ClipCommand(fx))
        fx[12] = 32; fx[13] = 6 // 80.0 BPM reuses the two trim bytes.
        XCTAssertNil(ClipCommand(fx))
        fx[14] = 4
        let beat = try XCTUnwrap(ClipCommand(fx)).beatSeconds
        XCTAssertEqual(beat, 0.75)
        XCTAssertEqual(ClipThrow.chop.mix(level: 1, pan: 0, elapsed: 0.07, beat: beat).level, 1)
        monitor.receive(try XCTUnwrap(ClipCommand(fx)))
        XCTAssertEqual(monitor.effects[3], .pan)
        fx[14] = 0
        monitor.receive(try XCTUnwrap(ClipCommand(fx)))
        XCTAssertNil(monitor.effects[3])
        XCTAssertEqual(monitor.lanes[3].sound?.volume, 1)
        XCTAssertEqual(ClipThrow.mute.mix(level: 1, pan: 0, elapsed: 0).level, 0)
        XCTAssertEqual(ClipThrow.pan.mix(level: 1, pan: 0, elapsed: 0.25).pan, 1)
        XCTAssertEqual(ClipThrow.chop.mix(level: 1, pan: 0, elapsed: 0.07).level, 0)
        XCTAssertEqual(ClipThrow.off.mix(level: 0.7, pan: -1, elapsed: 1).level, 0.7)
        monitor.endCapture()
        XCTAssertNil(monitor.captureMode)
    }

    func testLiveTakeSwitchFollowsSoundingPhraseButNotAnExpiredHit() throws {
        let swap = try XCTUnwrap(ClipCommand(command(17)))
        let hit = try XCTUnwrap(ClipCommand(command(4)))
        XCTAssertNil(swap.reply(.ready))
        XCTAssertEqual(swap.auditionOffset(head: 438, previousFrames: 960, looping: false, frames: 958), 438)
        XCTAssertEqual(swap.auditionOffset(head: 438, previousFrames: 960, looping: false, frames: 238), 0)
        XCTAssertEqual(swap.auditionOffset(head: 1458, previousFrames: 960, looping: false, frames: 4000), 0)
        XCTAssertEqual(swap.auditionOffset(head: 1458, previousFrames: 960, looping: true, frames: 954), 498)
        XCTAssertEqual(hit.auditionOffset(head: 438, previousFrames: 960, looping: false, frames: 960), 0)
    }

    func testTakeLockSplicesInPlaceAndCannotWakeADeadVoice() throws {
        let hit = try XCTUnwrap(ClipCommand(command(4)))
        let lock = try XCTUnwrap(ClipCommand(command(18, tag: 2)))
        let launch = try XCTUnwrap(ClipCommand(command(19, tag: 2)))
        let group = try XCTUnwrap(ClipGroup([hit.takeID, 42]))
        XCTAssertEqual(launch.playbackID(in: group), 42)
        XCTAssertEqual(launch.playbackID(in: nil), hit.takeID)
        XCTAssertNil(lock.playbackID(in: nil))
        XCTAssertNil(lock.playbackID(in: ClipGroup([51, 52])))
        XCTAssertEqual(lock.playbackID(in: group), 42)
        XCTAssertEqual(lock.volume, hit.volume)
        XCTAssertTrue(lock.sharesSlice(with: hit))
        XCTAssertNil(lock.reply(.ready))
        XCTAssertNil(launch.reply(.ready))
        XCTAssertEqual(launch.spliceOffset(after: hit, head: 500, previousFrames: 960, frames: 960), 0)
        XCTAssertEqual(lock.spliceOffset(after: hit, head: 500, previousFrames: 960, frames: 960), 500)
        XCTAssertNil(lock.spliceOffset(after: nil, head: 0, previousFrames: 0, frames: 960))
        XCTAssertNil(lock.spliceOffset(after: hit, head: 500, previousFrames: 960, frames: 480))
        XCTAssertNil(lock.spliceOffset(after: hit, head: 960, previousFrames: 960, frames: 1920))
        XCTAssertNil(lock.spliceOffset(after: ClipCommand(command(4, lane: 2)), head: 500, previousFrames: 960, frames: 960))
        var loop = command(18, tag: 1)
        loop[16] = 1
        let next = try XCTUnwrap(ClipCommand(loop))
        XCTAssertEqual(next.spliceOffset(after: next, head: 2358, previousFrames: 960, frames: 960), 438)
        XCTAssertNil(next.spliceOffset(after: hit, head: 30, previousFrames: 960, frames: 960))
        for op: UInt8 in [18, 19] {
            XCTAssertNil(ClipCommand(command(op, tag: 0)))
            XCTAssertNil(ClipCommand(command(op, tag: 17)))
            var invalid = command(op, tag: 1)
            invalid[8...11] = [0, 0, 0, 0]
            XCTAssertNil(ClipCommand(invalid))
        }
    }

    @MainActor func testPlayingTakeFollowsReadyAudioRatherThanKitEditsOrLockRequests() throws {
        let hit = try XCTUnwrap(ClipCommand(command(4)))
        let lock = try XCTUnwrap(ClipCommand(command(18, tag: 1)))
        let launch = try XCTUnwrap(ClipCommand(command(19, tag: 1)))
        let group = try XCTUnwrap(ClipGroup([42, hit.takeID, 43]))
        let onlyDefault: (Int) -> Bool = { $0 == hit.takeID }
        let prepared: (Int) -> Bool = { group.ids.contains($0) }
        XCTAssertEqual(hit.readyPlaybackID(in: group, available: prepared), hit.takeID)
        XCTAssertEqual(launch.readyPlaybackID(in: group, available: onlyDefault), hit.takeID)
        XCTAssertNil(lock.readyPlaybackID(in: group, available: onlyDefault))
        XCTAssertEqual(lock.readyPlaybackID(in: group, available: prepared), 42)
        XCTAssertNil(launch.readyPlaybackID(in: group, available: { _ in false }))

        let monitor = ClipMonitor()
        monitor.receive(try XCTUnwrap(ClipCommand(command(10))))
        monitor.receive(lock)
        XCTAssertTrue(monitor.playingTakes.isEmpty)
        monitor.showPlayingTake(group.number(of: hit.takeID), in: 3)
        XCTAssertEqual(monitor.playingTakes[3], 2)
        monitor.receive(lock)
        XCTAssertEqual(monitor.playingTakes[3], 2)
        monitor.showPlayingTake(group.number(of: 42), in: 3)
        XCTAssertEqual(monitor.playingTakes[3], 1)
        XCTAssertEqual(monitor.lanes[3].sound?.takeID, hit.takeID)
        var other = command(10)
        other[8] = 43
        let sibling = try XCTUnwrap(ClipCommand(other))
        XCTAssertTrue(sibling.sharesTrim(with: launch))
        XCTAssertFalse(sibling.sharesSlice(with: launch))
        monitor.receive(sibling)
        XCTAssertEqual(monitor.playingTakes[3], 1)
        monitor.showPlayingTake(3, in: 0)
        monitor.showPlayingTake(nil, in: 3)
        XCTAssertEqual(monitor.playingTakes, [0: 3])
        monitor.disconnect()
        XCTAssertTrue(monitor.playingTakes.isEmpty)
    }

    func testDurableTakeIDsAndChronologicalWraparound() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("Clips")
        let store = ClipStore(directory: folder)
        XCTAssertNil(try store.step(from: 0, previous: true))
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var ids: [Int] = []
        for i in 0..<3 {
            let tmp = root.appendingPathComponent("pending.caf")
            try Data([UInt8(i)]).write(to: tmp)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1000 + i))], ofItemAtPath: tmp.path)
            ids.append(try store.save(tmp))
            XCTAssertEqual(try store.recordings().map(\.id), ids)
            XCTAssertFalse(fm.fileExists(atPath: tmp.path))
        }
        XCTAssertEqual(Set(ids).count, 3)
        XCTAssertTrue(ids.allSatisfy { (1..<(1 << 28)).contains($0) })
        let reopened = ClipStore(directory: folder)
        XCTAssertNil(reopened.file(0))
        XCTAssertEqual(try reopened.step(from: 0, previous: true), ids.last)
        XCTAssertEqual(try reopened.step(from: 0, previous: false), ids.first)
        for (i, id) in ids.enumerated() {
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(reopened.file(id))), Data([UInt8(i)]))
            XCTAssertEqual(try reopened.step(from: id, previous: false), ids[(i + 1) % 3])
            XCTAssertEqual(try reopened.step(from: id, previous: true), ids[(i + 2) % 3])
        }
    }
}
