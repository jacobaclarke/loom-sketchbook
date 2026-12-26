import XCTest
@testable import SketchCore

final class ReferenceTests: XCTestCase {
    func testTenAcceleratingFourBarPassesFromBar17() throws {
        let rate = 44100.0
        var beats = [0.23]
        for i in 0..<100 { beats.append(beats.last! + 0.62 - Double(i) * 0.0021) }
        let grid = try XCTUnwrap(ReferenceGrid(rate: rate, length: Int64(60 * rate), detected: beats))
        var region = ReferenceRegion(total: grid.bars)
        region.start(17); region.end(20); region.setLoop(true)
        XCTAssertEqual(region.bar, 17)
        var run = ReferenceRun(grid: grid, region: region)
        let first = grid.beats[64], period = grid.beats[80] - first
        XCTAssertEqual(run.initial, first..<grid.beats[80])
        XCTAssertEqual(run.initial, run.repeated)
        for pass in 0..<10 {
            for tick in 0..<384 {
                let event = try XCTUnwrap(run.nextClock())
                let i = 64 + tick / 24
                let frame = grid.beats[i] + (grid.beats[i + 1] - grid.beats[i]) * Int64(tick % 24) / 24
                XCTAssertEqual(event.frame, period * Int64(pass) + frame - first)
                XCTAssertEqual(event.messages, tick == 0 ? [[0xfc], [0xf2, 0, 2], [0xfb], [0xf8]] : [[0xf8]])
                XCTAssertEqual(run.sourceFrame(elapsed: event.frame), frame)
                XCTAssertEqual(grid.position(frame: frame).bar, 17 + tick / 96)
            }
        }
        XCTAssertEqual(run.nextClock()?.frame, period * 10)
    }

    func testMarkWarpResetAndRejectedCrossing() throws {
        var grid = try XCTUnwrap(ReferenceGrid(rate: 48000, length: 480000, detected: [0.2, 0.8, 1.3, 1.8, 2.2]))
        XCTAssertTrue(grid.automatic)
        XCTAssertTrue(grid.mark(bar: 1, seconds: 0.1))
        XCTAssertTrue(grid.mark(bar: 2, seconds: 2.5))
        XCTAssertEqual(grid.seconds(bar: 1), 0.1)
        XCTAssertEqual(grid.seconds(bar: 2), 2.5)
        XCTAssertEqual(grid.beats[1], 39360) // 100 ms + 600 ms * 1.2
        let saved = grid.beats
        XCTAssertFalse(grid.mark(bar: 1, seconds: 2.6))
        XCTAssertFalse(grid.mark(bar: 3, seconds: .nan))
        XCTAssertEqual(saved, grid.beats)
        XCTAssertEqual(grid.marks[1], 0.1)
        grid.reset()
        XCTAssertTrue(grid.marks.isEmpty)
        XCTAssertEqual(grid.seconds(bar: 1), 0.2)
        XCTAssertEqual(grid.seconds(bar: 2), 2.2)
    }

    func testManualGridFinalPartialBarAndSeekInsideLoop() throws {
        let grid = try XCTUnwrap(ReferenceGrid(rate: 44100, length: 441000 + 1000, detected: []))
        XCTAssertFalse(grid.automatic)
        XCTAssertEqual(grid.bars, 6)
        var r = ReferenceRegion(total: grid.bars)
        r.start(3); r.end(6); r.setLoop(true); r.seek(5)
        var run = ReferenceRun(grid: grid, region: r)
        XCTAssertEqual(run.sourceFrame(elapsed: 0), 352800)
        XCTAssertEqual(run.sourceFrame(elapsed: 89200), 176400)
        for _ in 0..<98 { _ = run.nextClock() }
        let restart = try XCTUnwrap(run.nextClock())
        XCTAssertEqual(restart.frame, 89200)
        XCTAssertEqual(restart.messages[1], [0xf2, 32, 0])
        r.seek(1); XCTAssertFalse(r.looping)
        r.seek(8); XCTAssertEqual(r.bar, 6)
        var last = ReferenceRun(grid: grid, region: r)
        XCTAssertEqual(last.nextClock()?.frame, 0)
        XCTAssertEqual(last.nextClock()?.frame, 918)
        XCTAssertNil(last.nextClock())
        XCTAssertNil(last.sourceFrame(elapsed: 1000))
    }

    func testPanelWireAndSplitPackets() {
        var region = ReferenceRegion(total: 1024)
        region.start(127); region.end(133); region.seek(128); region.setLoop(true)
        XCTAssertEqual(ReferenceRemote.status(region, playing: true, sixteenth: 9),
                       [0xf0, 0x7d, 0x4c, 0x52, 1, 1, 3, 0, 8, 0, 1, 127, 0, 5, 1, 9, 0xf7])
        var framer = FM1Framer()
        XCTAssertTrue(framer.receive(ReferenceRemote.header).isEmpty)
        let frames = framer.receive([0xf8, 4, 63, 0xf7] + ReferenceRemote.header + [3, 64, 0xf7])
        XCTAssertEqual(frames.compactMap(ReferenceRemote.init), [.seek(-1), .retry])
        for (op, byte, command) in [(2, 64, ReferenceRemote.play), (5, 66, .start(2)), (6, 61, .end(-3)),
                                    (7, 64, .toggle), (8, 0, .loop(false)), (8, 1, .loop(true)), (9, 64, .ready)] {
            XCTAssertEqual(ReferenceRemote(ReferenceRemote.header + [UInt8(op), UInt8(byte), 0xf7]), command)
        }
        XCTAssertNil(ReferenceRemote(ReferenceRemote.header + [8, 3, 0xf7]))
        XCTAssertNil(ReferenceRemote(ReferenceRemote.header + [2, 64, 64, 0xf7]))
        XCTAssertNil(ReferenceRemote([0xf0, 0x7d, 0x4c, 0x43, 1, 2, 64, 0xf7]))
    }

    func testStreamingPCMToVariableClock() throws {
        let rate = 44100.0
        var pcm = [Float](repeating: 0, count: Int(rate * 18))
        var seconds = 0.3
        var expected: [Double] = []
        for i in 0..<32 {
            expected.append(seconds)
            let sample = Int((seconds * rate).rounded())
            for k in 0..<450 {
                pcm[sample + k] = (i % 4 == 0 ? 1 : 0.32) * Float(sin(Double(k) * 0.17) * exp(-Double(k) / 130))
            }
            seconds += 0.60 - Double(i) * 0.006
        }
        var stream = ReferenceOnsets(sampleRate: rate)
        pcm.withUnsafeBufferPointer { source in
            for i in stride(from: 0, to: source.count, by: 16384) {
                stream.append(left: .init(rebasing: source[i..<min(i + 16384, source.count)]))
            }
        }
        let beats = ReferenceDetector.beats(onsets: stream.values, framesPerSecond: stream.framesPerSecond)
        XCTAssertGreaterThanOrEqual(beats.count, expected.count)
        for (a, b) in zip(beats, expected) { XCTAssertEqual(a, b, accuracy: 0.015) }
        let grid = try XCTUnwrap(ReferenceGrid(rate: rate, length: Int64(pcm.count), detected: beats))
        XCTAssertTrue(grid.automatic)
        XCTAssertGreaterThan(grid.bars, 7)
        XCTAssertGreaterThan(grid.bpm(bar: 8) - grid.bpm(bar: 1), 30)
    }
}
