import CLoomDSP
import XCTest
@testable import SketchCore

final class ClipTransportTests: XCTestCase {
    private func packet(_ op: UInt8, lane: UInt8 = 2, tag: UInt8 = 0, mode: UInt8 = 0,
                        gain: UInt8 = 100, pan: UInt8 = 64, grid: [Int]? = nil, ms: Int = 0) -> [UInt8] {
        var bytes: [UInt8] = [0xf0, 0x7d, 0x4c, 0x43, 1, op, lane, tag, 42, 0, 0, 0, 10, 110, gain, pan, mode]
        if let grid { bytes += grid.flatMap { Frame.encode($0, width: 2) } }
        if op == 20 || op == 21 {
            if grid == nil { bytes += [0, 0, 0, 0, 0, 0] }
            bytes += Frame.encode(ms, width: 3)
        }
        return bytes + [0xf7]
    }

    private func ahead(_ frame: [UInt8], _ ms: Int) -> ClipCommand? {
        ClipCommand(Array(frame.dropLast()) + Frame.encode(ms, width: 2) + [247])
    }

    func testDelayedMIDIHandlingDoesNotMoveRecordedBeats() throws {
        let arm = try XCTUnwrap(ClipCommand(packet(11)))
        var passes = ClipPasses()
        // The file cursor trails physical input by 9 ms. Vary main-queue
        // delay across 2-second takes, including an edge ahead of the cursor.
        for (index, age) in [0.003, 0.072, 0.011].enumerated() {
            let edge = try XCTUnwrap(ClipCommand(packet(13, gain: UInt8(index + 1))))
            let cursor = Double(1 + 2 * index) + age - 0.009
            let start = ClipTiming.markFrame(cursor: cursor, age: age, inputLatency: 0.004, ioBuffer: 0.005)
            XCTAssertTrue(passes.mark(edge, capture: arm, frame: start))
        }
        XCTAssertEqual(passes.starts, [44_100, 132_300, 220_500])
        let plan = try XCTUnwrap(passes.split(frames: 220_400, rate: 44_100))
        XCTAssertEqual(plan.ranges, [44_100..<132_300, 132_300..<220_400])
        XCTAssertEqual(ClipTiming.markFrame(cursor: 0.002, age: 0.01, inputLatency: 0, ioBuffer: 0), 0)
        XCTAssertEqual(ClipTiming.markFrame(cursor: 1, age: .nan, inputLatency: -.infinity, ioBuffer: 2), 44_100)
    }

    func testScheduledDownbeatKeepsFirstFrameAndSubtractsOnlyOutput() throws {
        for op: UInt8 in [5, 8, 11, 16, 17, 18, 20, 21, 25] {
            XCTAssertNil(ahead(packet(op, tag: 1), 300))
        }
        XCTAssertEqual(ahead(packet(4), 600)?.leadMS, 600)
        for ms in [0, 601] { XCTAssertNil(ahead(packet(4), ms)) }
        let plain = try XCTUnwrap(ahead(packet(4), 300))
        let locked = try XCTUnwrap(ahead(packet(19, tag: 2, mode: 4, grid: [1200, 0, 2047]), 300))
        XCTAssertEqual(plain.leadMS, 300)
        XCTAssertFalse(plain.followsTempo)
        XCTAssertEqual(locked.lockedTake, 2)
        XCTAssertEqual(locked.playbackRate(at: 1800), 1.5)
        var queue = ClipLaunchQueue()
        func verify(_ cue: ClipCommand, now: Double, beat: Double?, tempo: Int = 1200) throws {
            let render = ClipTiming.renderTime(cue, tempo: tempo, now: now,
                presentation: 0.01, outputLatency: 0.004, ioBuffer: 0.006,
                stretchLatency: 0.02, lane: nil, correction: 6174 - 441 - 512)
            XCTAssertEqual(cue.spliceOffset(after: nil, head: 0, previousFrames: 0, frames: 220), 0)
            if let beat {
                let at = try XCTUnwrap(render)
                XCTAssertEqual(at + 0.140 + (tempo == 1200 ? 0 : 0.020), beat, accuracy: 1.0 / 44100)
            } else { XCTAssertNil(render) }
        }
        queue.receive(plain, received: 1)
        let first = try XCTUnwrap(queue.take(for: plain))
        try verify(first, now: 1.001, beat: 1.3)
        try verify(first, now: 1.145, beat: 1.3) // cold decode, same downbeat
        try verify(first, now: 1.180, beat: nil) // late: start now, not 20 ms into the note
        queue.receive(locked, received: 2)
        queue.receive(try XCTUnwrap(ClipCommand(packet(22))), received: 2.05)
        XCTAssertNil(queue.take(for: locked))
        queue.receive(try XCTUnwrap(ClipCommand(packet(23))), received: 4.05)
        try verify(XCTUnwrap(queue.take(for: locked)), now: 4.06, beat: 4.3, tempo: 1800)
        queue.receive(plain, received: 8)
        queue.receive(try XCTUnwrap(ClipCommand(packet(5, lane: 0))))
        XCTAssertNil(queue.take(for: plain))
    }

    func testRollingQueueKeepsElevenDenseLanesAcrossColdReadPauseAndMix() throws {
        var launches = ClipLaunchQueue()
        for n in 1...20 {
            for lane in UInt8(0)..<11 {
                let hit = try XCTUnwrap(ahead(packet(4, lane: lane), n * 25))
                launches.receive(hit, received: 3)
            }
        }
        launches.receive(try XCTUnwrap(ClipCommand(packet(22))), received: 3.01)
        let kit = try XCTUnwrap(ClipCommand(packet(10)))
        launches.receive(kit)
        launches.receive(try XCTUnwrap(ClipCommand(packet(8, gain: 0))))
        launches.receive(try XCTUnwrap(ClipCommand(packet(24, lane: 10))))
        XCTAssertNil(launches.take(for: kit))
        launches.receive(try XCTUnwrap(ClipCommand(packet(23))), received: 5.01)
        for lane in UInt8(0)..<10 {
            let ready = try XCTUnwrap(ClipCommand(packet(10, lane: lane)))
            for n in 1...20 {
                let hit = try XCTUnwrap(launches.take(for: ready))
                XCTAssertEqual(hit.volume == 0, lane == 2)
                let at = try XCTUnwrap(ClipTiming.renderTime(hit, tempo: 3000, now: 5.011,
                    presentation: 0, outputLatency: 0, ioBuffer: 0, stretchLatency: 0, lane: nil))
                XCTAssertEqual(at + 512.0 / 44100, 5 + Double(n) / 40, accuracy: 0.00001)
            }
        }
        XCTAssertTrue(launches.pending.isEmpty)
    }

    func testBatchedDuplicateDoesNotReplaceEarlierRollingStarts() throws {
        var launches = ClipLaunchQueue()
        let kit = try XCTUnwrap(ClipCommand(packet(10)))
        // USB can deliver several packets with the same CoreMIDI timestamp.
        for ms in [125, 250, 375, 375, 250, 500] {
            launches.receive(try XCTUnwrap(ahead(packet(4), ms)), received: 1)
        }
        XCTAssertEqual((0..<6).compactMap { _ in launches.take(for: kit)?.leadMS }, [125, 250, 375, 500])
    }

    func testRollingForecastCannotResurrectAfterSeekStopOrChangeOfKit() throws {
        let hit = try XCTUnwrap(ahead(packet(4), 500))
        var launches = ClipLaunchQueue()
        for control: UInt8 in [5, 13, 20, 21, 24, 10] {
            for n in 0..<40 { launches.receive(hit, received: 1 + Double(n) * 0.001) }
            XCTAssertEqual(launches.first(2)?.launchTime, 1)
            let command = try XCTUnwrap(ClipCommand(packet(control, mode: 2, gain: 1, ms: 160)))
            launches.receive(command)
            if command.op.isPositioned { XCTAssertEqual(launches.take(for: command)?.offsetMS, 160) }
            XCTAssertNil(launches.take(for: hit))
        }
        for n in 0..<40 { launches.receive(hit, received: 2 + Double(n) * 0.001) }
        XCTAssertEqual((0..<40).compactMap { _ in launches.take(for: hit) }.count, 32)
    }

    func testSelectedPCMPreemptsAlternatesAndEnforcesLaneBudget() throws {
        var reads = ClipReadOrder()
        let group = try XCTUnwrap(ClipGroup([42, 51, 52, 53]))
        for i in UInt8(0)..<11 {
            reads.select(try XCTUnwrap(ClipCommand(packet(10, lane: i))), budget: 100)
        }
        for lane in 0..<11 {
            let selection = try XCTUnwrap(reads.next { _ in 0 })
            XCTAssertEqual(selection.command.lane, lane)
            XCTAssertNil(selection.alternate)
            reads.preload(group, after: selection, selected: 51, frames: 40)
        }
        let stale = try XCTUnwrap(reads.next { _ in 40 })
        XCTAssertEqual(stale.alternate, 42)
        XCTAssertEqual(stale.remaining, 60)
        let lock = try XCTUnwrap(ClipCommand(packet(19, lane: 0, tag: 3)))
        reads.select(lock, budget: 100)
        XCTAssertFalse(reads.current(stale))
        let chosen = try XCTUnwrap(reads.next { _ in 40 })
        XCTAssertEqual(chosen.command.playbackID(in: group), 52)
        XCTAssertNil(chosen.alternate)
        let next = try XCTUnwrap(reads.next { $0 == 1 ? 100 : 95 })
        XCTAssertEqual(next.command.lane, 2)
        XCTAssertEqual(next.remaining, 5)
        reads.invalidate(2)
        XCTAssertFalse(reads.current(next))
        XCTAssertNil(reads.next { _ in 100 })
    }

    func testUnscheduledCuesKeepTransportPositionEvenWithLatencyAndCalibration() throws {
        let grid = [1200, 0, 2047]
        var queue = ClipLaunchQueue()
        for op: UInt8 in [4, 19, 20] {
            let cue = try XCTUnwrap(ClipCommand(packet(op, tag: 1, mode: 4, grid: grid, ms: 100)))
            queue.receive(cue, received: 1)
            queue.receive(try XCTUnwrap(ClipCommand(packet(8))), received: 1.002)
            let hit = try XCTUnwrap(queue.take(for: cue))
            XCTAssertNil(ClipTiming.renderTime(hit, tempo: 1800, now: 1.12,
                presentation: 0.01, outputLatency: 0.004, ioBuffer: 0.006,
                stretchLatency: 0.02, lane: nil, correction: 5000))
            XCTAssertEqual(hit.spliceOffset(after: nil, head: 0, previousFrames: 0, frames: 44100),
                           op == 20 ? 4410 : 0)
        }
    }

    /// A fresh take read after recording must join the pass in time, not
    /// start late and only line up at the next scheduled loop start.
    func testLateLaunchesJoinAtTheTransportPosition() throws {
        func received(_ cue: ClipCommand, at time: Double) throws -> ClipCommand {
            var queue = ClipLaunchQueue()
            queue.receive(cue, received: time)
            return try XCTUnwrap(queue.take(for: cue))
        }
        func late(_ cue: ClipCommand, now: Double, tempo: Int = 1200) -> Double {
            ClipTiming.catchUp(cue, tempo: tempo, now: now, presentation: 0.01, outputLatency: 0.004,
                               ioBuffer: 0.006, stretchLatency: 0.02, lane: nil)
        }
        let route = (441.0 + 512) / 44100
        // A seek's age was measured at the FM-1; reading took 150 ms.
        let seek = try received(XCTUnwrap(ClipCommand(packet(20, tag: 1, mode: 1, ms: 80))), at: 1)
        XCTAssertEqual(late(seek, now: 1.15), 0.15 + route, accuracy: 1e-9)
        // Following tempo adds the stretch latency, not a different clock.
        let stretched = try received(XCTUnwrap(ClipCommand(packet(20, tag: 1, mode: 4, grid: [1200, 0, 2047], ms: 80))), at: 1)
        XCTAssertEqual(late(stretched, now: 1.15, tempo: 1800), 0.15 + route + 0.02, accuracy: 1e-9)
        // An advance cue in time needs nothing; a missed one skips only its lateness.
        let cue = try received(XCTUnwrap(ahead(packet(4, tag: 1), 300)), at: 1)
        XCTAssertEqual(late(cue, now: 1.2), 0)
        XCTAssertEqual(late(cue, now: 1.35), 0.05 + route, accuracy: 1e-9)
        // Immediate hits, previews and stale cues never jump.
        XCTAssertEqual(late(try received(XCTUnwrap(ClipCommand(packet(4, tag: 1))), at: 1), now: 1.3), 0)
        XCTAssertEqual(late(try received(XCTUnwrap(ClipCommand(packet(21, tag: 1, ms: 80))), at: 1), now: 1.3), 0)
        XCTAssertEqual(late(seek, now: 6), 0)
        XCTAssertEqual(late(seek, now: 0.5), 0)
    }

    func testWetEffectsMoveRenderTimeOnlyForScheduledTakes() throws {
        let start = try XCTUnwrap(ahead(packet(19, tag: 1, mode: 4, grid: [1200, 0, 2047]), 300))
        var queue = ClipLaunchQueue()
        queue.receive(start, received: 1)
        let hit = try XCTUnwrap(queue.take(for: start))
        var rack: [UInt8] = [240, 125, 76, 67, 1, 26, 48, 9] + Array(repeating: 0, count: 96) + [247]
        for (i, id) in [28, 31, 29, 17].enumerated() {
            let p = 24 + i * 20
            rack[p] = UInt8(id)
            rack[p + 4] = i == 2 ? 64 : 127 // parallel harmony retains the dry attack
        }
        let lane = try XCTUnwrap(ClipFX(rack)?.lanes.first)
        let render = try XCTUnwrap(ClipTiming.renderTime(hit, tempo: 1200, now: 1.01,
            presentation: 0.01, outputLatency: 0.004, ioBuffer: 0.006, stretchLatency: 0.02, lane: lane))
        XCTAssertEqual((1.3 - render) * 44100, 441 + 512 + 882 + 768, accuracy: 0.001)
    }

    func testProcessedTakeLandsOnBeatAndKeepsOffbeatPhrasing() throws {
        // A synthetic mic file: the second hit was played 317 frames late.
        let start = try XCTUnwrap(ahead(packet(4, mode: 4, grid: [1200, 0, 2047]), 300))
        var queue = ClipLaunchQueue()
        queue.receive(start, received: 3)
        let cue = try XCTUnwrap(queue.take(for: start))
        var rack: [UInt8] = [240, 125, 76, 67, 1, 26, 48, 9] + Array(repeating: 0, count: 96) + [247]
        rack[24] = 31 // Fully wet Formant, unity envelope
        rack[28] = 127
        let lane = try XCTUnwrap(ClipFX(rack)?.lanes.first)
        let mark = ClipTiming.markFrame(cursor: 1.031, age: 0.04, inputLatency: 0.004, ioBuffer: 0.005)
        var recording = [Float](repeating: 0, count: 100_000)
        recording[44_100 + 22_050] = 0.7
        recording[44_100 + 44_100 + 317] = 0.7
        let render = try XCTUnwrap(ClipTiming.renderTime(cue, tempo: 1200, now: 3.01,
            presentation: 0.01, outputLatency: 0.004, ioBuffer: 0.006, stretchLatency: 0, lane: lane))
        var left = Array(recording[mark...]), right = left
        let fx = try XCTUnwrap(loom_insert_create())
        defer { loom_insert_free(fx) }
        lane.applyInserts(to: fx)
        let count = UInt32(left.count)
        XCTAssertEqual(loom_insert_run(fx, &left, &right, count), 1)
        let lead = Int(((3.3 - render) * 44100).rounded())
        let arrival = left.indices.filter { abs(left[$0]) > 0.2 }.map { $0 - lead + 441 + 512 }
        XCTAssertEqual(arrival, [22_050, 44_100 + 317])
    }

    func testSingleHandshake() throws {
        XCTAssertEqual(ClipCommand(packet(16, gain: 123))?.helloAcknowledgement, [0xf0, 0x7d, 0x4c, 0x43, 1, 82, 0xf7])
        for gain: UInt8 in [124, 126, 127] { XCTAssertNil(ClipCommand(packet(16, gain: gain))?.helloAcknowledgement) }
        XCTAssertNil(ClipCommand(packet(8, gain: 123))?.helloAcknowledgement)
        XCTAssertNil(ClipCommand(packet(16, gain: 126))?.reply(.ready))
        XCTAssertEqual(ClipCommand(packet(1))?.reply(.ready)?.count, 112)
        XCTAssertEqual(ClipCommand(packet(4, tag: 127))?.offsetMS, 0)
    }

    func testPartnerResolvesGridOrLiveTempoAtSamplePrecision() throws {
        func cue(_ op: UInt8, _ halves: Int, _ tempo: Int, grid: [Int]? = nil) -> [UInt8] {
            var bytes = Array(packet(op, tag: 2, grid: grid).prefix(23))
            bytes += Frame.encode(halves, width: 2)
            bytes += Frame.encode(tempo, width: 2)
            return bytes + [0xf7]
        }
        var wire = cue(20, 1, 1800, grid: [1200, 1, 5])
        wire[16] = 4 // follows tempo
        var framer = FM1Framer()
        XCTAssertTrue(framer.receive(Array(wire.prefix(26))).isEmpty)
        let frames = framer.receive(Array(wire.suffix(2)) + cue(21, 1, 1800)).compactMap(ClipCommand.init)
        let seek = try XCTUnwrap(frames.first)
        XCTAssertEqual(seek.lockedTake, 2)
        XCTAssertEqual(seek.playbackRate(at: 1800), 1.5)
        // 62.5 ms at 120 BPM is 3000 samples, not 63 ms rounded to 3024.
        XCTAssertEqual(seek.playbackOffset(frames: 48000, rate: 48000), 3000)
        XCTAssertNil(seek.playbackOffset(frames: 3000, rate: 48000))
        let preview = try XCTUnwrap(frames.last)
        XCTAssertEqual(preview.op, .preview)
        XCTAssertEqual(preview.playbackOffset(frames: 48000, rate: 48000), 2000)
        XCTAssertNotNil(ClipCommand(cue(20, 8191, 200)))
        XCTAssertNil(ClipCommand(cue(21, 8192, 1200)))
        XCTAssertNil(ClipCommand(cue(20, 1, 4001)))
        XCTAssertNil(ClipCommand(cue(20, 1, 0, grid: [1200, 1, 5])))
    }

    func testLatchedAutoRequiresFirstAlignmentAndConsecutiveMarks() throws {
        let arm = try XCTUnwrap(ClipCommand(packet(12, gain: 125, grid: [1200, 1, 2047])))
        let old = try XCTUnwrap(ClipCommand(packet(12, gain: 126)))
        let start = try XCTUnwrap(ClipCommand(packet(13, gain: 1, grid: [1200, 12, 16])))
        let second = try XCTUnwrap(ClipCommand(packet(13, gain: 2)))
        var passes = ClipPasses()
        XCTAssertFalse(passes.mark(try XCTUnwrap(ClipCommand(packet(13, gain: 1))), capture: arm, frame: 0))
        XCTAssertFalse(passes.mark(second, capture: arm, frame: 0))
        XCTAssertTrue(passes.mark(start, capture: arm, frame: 0))
        for invalid in [packet(13, gain: 3), packet(13, tag: 1, gain: 2), packet(13, gain: 2, grid: [1200, 4, 16])] {
            XCTAssertFalse(passes.mark(try XCTUnwrap(ClipCommand(invalid)), capture: arm, frame: 16))
        }
        XCTAssertFalse(passes.mark(second, capture: old, frame: 16))
        XCTAssertTrue(passes.mark(second, capture: arm, frame: 16))
        // One sixteenth of pre-trim = two 32nd-note frames at this rate.
        XCTAssertEqual(try passes.chunks(for: 16..<18, rate: 16).map(\.count), [2, 12, 2, 2])
        var legacy = ClipPasses()
        XCTAssertTrue(legacy.mark(start, capture: old, frame: 0))
        XCTAssertFalse(legacy.mark(second, capture: old, frame: 16))
    }

    func testPositionedWireOrderFragmentationAndGrid() throws {
        let wire: [UInt8] = [0xf0, 0x7d, 0x4c, 0x43, 1, 20, 2, 16, 42, 0, 0, 0, 10, 110, 0, 127, 2,
                             48, 9, 1, 0, 5, 0, 3, 2, 1, 0xf7]
        var framer = FM1Framer()
        XCTAssertTrue(framer.receive(Array(wire.prefix(24))).isEmpty)
        let frames = framer.receive([0xf8] + Array(wire.suffix(3)) + packet(21, ms: (1 << 21) - 1))
        let decoded = frames.compactMap(ClipCommand.init)
        XCTAssertEqual(decoded.map(\.op), [.seek, .preview])
        XCTAssertEqual(decoded.map(\.offsetMS), [3 + 2 * 128 + 16_384, 2_097_151])
        let seek = try XCTUnwrap(decoded.first)
        XCTAssertEqual(seek.mode, .reverse)
        XCTAssertEqual(seek.lockedTake, 16)
        XCTAssertEqual(seek.volume, 0)
        XCTAssertEqual(seek.pan, 1)
        XCTAssertEqual(seek.trim(frames: 48_000, rate: 48_000), 6_000..<30_000)
        XCTAssertTrue(seek.sharesSlice(with: try XCTUnwrap(ClipCommand(packet(10, mode: 2, grid: [1200, 1, 5])))))
        let preview = try XCTUnwrap(decoded.last)
        XCTAssertNil(preview.lockedTake)
        XCTAssertEqual(preview.trim(frames: 1270), 100..<1100)
        XCTAssertTrue(preview.sharesSlice(with: try XCTUnwrap(ClipCommand(packet(4)))))
        XCTAssertTrue(decoded.allSatisfy { $0.reply(.ready) == nil })
    }

    func testStrictPacketShapesAndTagBounds() throws {
        for op: UInt8 in [20, 21] {
            let wire = packet(op)
            XCTAssertEqual(wire.count, 27)
            for count in [18, 24, 25, 26, 28] {
                var wrong = Array((wire + [0]).prefix(count))
                wrong[count - 1] = 0xf7
                XCTAssertNil(ClipCommand(wrong))
            }
            for tag: UInt8 in [0, 1, 16] { XCTAssertNotNil(ClipCommand(packet(op, tag: tag))) }
            for tag: UInt8 in [17, 127] { XCTAssertNil(ClipCommand(packet(op, tag: tag))) }
            for grid in [[0, 0, 1], [199, 1, 2], [4001, 1, 2], [1200, 2, 2], [1200, 1, 2048]] {
                XCTAssertNil(ClipCommand(packet(op, grid: grid)))
            }
            for i in [8, 23, 24, 25, 26] {
                var bad = wire
                bad[i] = i == 8 ? 0 : 128
                XCTAssertNil(ClipCommand(bad))
            }
        }
        for op: ClipCommand.Op in [.pause, .resume, .laneStop, .transport] {
            let event = try XCTUnwrap(ClipCommand(packet(op.rawValue, tag: 127)))
            XCTAssertEqual(event.op, op)
            XCTAssertNil(event.reply(.error))
            XCTAssertEqual(event.offsetMS, 0)
            XCTAssertNil(ClipCommand(packet(op.rawValue, grid: [1200, 1, 5])))
        }
        for op: UInt8 in [4, 8, 16, 18, 19, 22, 23, 24, 25] {
            var wrong = packet(20, tag: 1, grid: [1200, 1, 5])
            wrong[5] = op
            XCTAssertNil(ClipCommand(wrong))
        }
        XCTAssertNil(ClipCommand(packet(4, grid: [0, 0, 0])))
        XCTAssertNil(ClipCommand(packet(26)))
    }

    func testTakeResolutionKeepsElapsedTimeEvenOnMissingMember() throws {
        let family = try XCTUnwrap(ClipGroup([10, 42, 80]))
        for op: UInt8 in [20, 21] {
            let standard = try XCTUnwrap(ClipCommand(packet(op, ms: 125)))
            XCTAssertEqual(standard.playbackID(in: family), 42)
            let selected = try XCTUnwrap(ClipCommand(packet(op, tag: 1, ms: 125)))
            XCTAssertEqual(selected.playbackID(in: family), 10)
            XCTAssertEqual(selected.playbackID(in: nil), 42)
            XCTAssertEqual(selected.playbackID(in: ClipGroup([99])), 42)
            let missing = try XCTUnwrap(ClipCommand(packet(op, tag: 4, ms: 125)))
            XCTAssertEqual(missing.playbackID(in: family), 42)
            XCTAssertEqual(missing.spliceOffset(after: nil, head: 0, previousFrames: 0, frames: 8_000), 5_513)
            XCTAssertNil(missing.spliceOffset(after: nil, head: 0, previousFrames: 0, frames: 5_513))
        }
    }

    func testOffsetsAreInTrimmedPlaybackOrderAndOnlyLoopsWrap() throws {
        for mode: UInt8 in [0, 2, 3] {
            let hit = try XCTUnwrap(ClipCommand(packet(20, mode: mode, grid: [1200, 1, 5], ms: 250)))
            let trim = hit.trim(frames: 48_000, rate: 48_000)
            XCTAssertEqual(hit.playbackOffset(frames: trim.count, rate: 48_000), 12_000)
            XCTAssertNil(hit.playbackOffset(frames: 12_000, rate: 48_000))
            XCTAssertNil(hit.playbackOffset(frames: 100, rate: 48_000))
        }
        let loop = try XCTUnwrap(ClipCommand(packet(20, mode: 1, ms: 2_250)))
        XCTAssertEqual(loop.spliceOffset(after: nil, head: 0, previousFrames: 0, frames: 44_100), 11_025)
        XCTAssertEqual(loop.playbackOffset(frames: 11_025), 0)
        XCTAssertNil(loop.playbackOffset(frames: 0))
    }

    func testScrubIsBoundedAndCannotBecomeALoopingLock() throws {
        let once = try XCTUnwrap(ClipCommand(packet(21, ms: 100)))
        XCTAssertEqual(once.previewLength(from: 4410, frames: 44_100), 7_938)
        XCTAssertEqual(once.previewLength(from: 4410, frames: 5000), 590)
        let loop = try XCTUnwrap(ClipCommand(packet(21, mode: 1, ms: 100)))
        XCTAssertEqual(loop.previewLength(from: 9, frames: 10), 7_938)
        let lock = try XCTUnwrap(ClipCommand(packet(18, tag: 2, mode: 1)))
        XCTAssertNil(lock.spliceOffset(after: loop, head: 10, previousFrames: 10, frames: 10))
    }

    func testPauseDuringDecodeAndMixBeforeStartKeepExactCue() throws {
        var queue = ClipLaunchQueue()
        let hit = try XCTUnwrap(ClipCommand(packet(20, tag: 2, mode: 1, grid: [1200, 1, 5], ms: 655)))
        let ready = try XCTUnwrap(ClipCommand(packet(10, mode: 1, grid: [1200, 1, 5])))
        queue.receive(hit)
        queue.receive(try XCTUnwrap(ClipCommand(packet(22))))
        queue.receive(try XCTUnwrap(ClipCommand(packet(8, gain: 0, pan: 0))))
        queue.receive(ready)
        queue.receive(try XCTUnwrap(ClipCommand(packet(25))))
        XCTAssertTrue(queue.paused)
        XCTAssertNil(queue.take(for: ready))
        queue.receive(try XCTUnwrap(ClipCommand(packet(23))))
        let fired = try XCTUnwrap(queue.take(for: ready))
        XCTAssertEqual(fired.volume, 0)
        XCTAssertEqual(fired.pan, -1)
        XCTAssertEqual(fired.lockedTake, 2)
        XCTAssertEqual(fired.offsetMS, 655)
        XCTAssertTrue(fired.sharesSlice(with: hit))
        XCTAssertNil(queue.take(for: ready))
    }

    func testNewestPreviewCanReplacePausedPendingHitWithoutResumingOtherLanes() throws {
        var queue = ClipLaunchQueue()
        let other = try XCTUnwrap(ClipCommand(packet(4, lane: 1)))
        queue.receive(other)
        queue.receive(try XCTUnwrap(ClipCommand(packet(4))))
        queue.receive(try XCTUnwrap(ClipCommand(packet(22))))
        let first = try XCTUnwrap(ClipCommand(packet(21, ms: 100)))
        let last = try XCTUnwrap(ClipCommand(packet(21, ms: 200)))
        queue.receive(first)
        queue.receive(last)
        XCTAssertEqual(queue.take(for: first)?.offsetMS, 200)
        XCTAssertNil(queue.take(for: other))
        XCTAssertTrue(queue.paused)
        queue.receive(try XCTUnwrap(ClipCommand(packet(23))))
        XCTAssertNil(queue.take(for: last))
        XCTAssertEqual(queue.take(for: other)?.op, .trigger)
    }

    func testLaneStopCutsOnlyTargetAndOrdinaryStopClearsPauseAndLateStarts() throws {
        var queue = ClipLaunchQueue()
        let verse = try XCTUnwrap(ClipCommand(packet(20, lane: 1, mode: 3)))
        let hit = try XCTUnwrap(ClipCommand(packet(4)))
        let cut = try XCTUnwrap(ClipCommand(packet(24, lane: 1)))
        let scene = try XCTUnwrap(ClipCommand(packet(5, lane: 1)))
        let stop = try XCTUnwrap(ClipCommand(packet(5, lane: 0)))
        XCTAssertTrue(cut.stops(verse))
        XCTAssertFalse(cut.stops(hit))
        XCTAssertFalse(scene.stops(verse))
        queue.receive(verse)
        queue.receive(hit)
        queue.receive(try XCTUnwrap(ClipCommand(packet(22))))
        queue.receive(cut)
        XCTAssertTrue(queue.paused)
        XCTAssertNil(queue.pending[1])
        XCTAssertNotNil(queue.pending[2])
        queue.receive(verse)
        queue.receive(scene)
        XCTAssertNil(queue.pending[2])
        XCTAssertNotNil(queue.pending[1])
        queue.receive(try XCTUnwrap(ClipCommand(packet(22))))
        queue.receive(stop)
        XCTAssertFalse(queue.paused)
        XCTAssertNil(queue.take(for: verse))
        XCTAssertNil(queue.take(for: hit))
    }

    func testResumeBeforeDecodeUsesLatestTakeAndPosition() throws {
        var queue = ClipLaunchQueue()
        let first = try XCTUnwrap(ClipCommand(packet(21, tag: 1, ms: 100)))
        let selected = try XCTUnwrap(ClipCommand(packet(20, tag: 2, ms: 200)))
        let moved = try XCTUnwrap(ClipCommand(packet(20, tag: 2, ms: 300)))
        XCTAssertFalse(first.sharesDecode(with: selected))
        XCTAssertTrue(selected.sharesDecode(with: moved))
        queue.receive(first)
        queue.receive(try XCTUnwrap(ClipCommand(packet(22))))
        queue.receive(selected)
        queue.receive(moved)
        queue.receive(try XCTUnwrap(ClipCommand(packet(23))))
        queue.receive(try XCTUnwrap(ClipCommand(packet(8, gain: 127, pan: 127))))
        let fired = try XCTUnwrap(queue.take(for: selected))
        XCTAssertEqual(fired.lockedTake, 2)
        XCTAssertEqual(fired.offsetMS, 300)
        XCTAssertEqual(fired.volume, 1)
        XCTAssertEqual(fired.pan, 1)
        XCTAssertNil(queue.take(for: moved))
    }

    func testStaleDecodeDoesNotConsumeNewCueOrInheritPriorMix() throws {
        var queue = ClipLaunchQueue()
        let first = try XCTUnwrap(ClipCommand(packet(4)))
        let next = try XCTUnwrap(ClipCommand(packet(20, mode: 2, ms: 400)))
        queue.receive(first)
        queue.receive(try XCTUnwrap(ClipCommand(packet(8, gain: 0, pan: 0))))
        queue.receive(next)
        XCTAssertNil(queue.take(for: first))
        XCTAssertEqual(queue.take(for: next)?.volume, next.volume)
    }
}
