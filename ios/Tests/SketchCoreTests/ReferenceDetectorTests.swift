import XCTest
import SketchCore

final class ReferenceDetectorTests: XCTestCase {
    func testNoPulse() {
        let silence = [Float](repeating: 0, count: 1_000)
        let flat = [Float](repeating: 0.3, count: 1_000)
        for signal in [[], silence, flat, [1] + silence, [.nan, .infinity, -1] + silence] {
            XCTAssertTrue(ReferenceDetector.beats(onsets: signal, framesPerSecond: 100).isEmpty)
        }
        for rate: Double in [0, -1, .nan, .infinity] {
            XCTAssertTrue(ReferenceDetector.beats(onsets: [1, 0, 1], framesPerSecond: rate).isEmpty)
        }
    }

    func testDownbeatAfterPickupAndSilentLeadIn() {
        var signal = [Float](repeating: 0, count: 1_800)
        // Two pickup quarters, then six complete bars starting at 2.30 s.
        for i in -2..<24 {
            signal[230 + i * 64] = i % 4 == 0 ? 1 : 0.55
            signal[230 + i * 64 + 32] = 0.25
        }
        let expected = (0..<25).map { 2.3 + Double($0) * 0.64 }
        assertGrid(signal, rate: 100, expected: expected, tolerance: 0.001)
    }

    func testAccelerandoWithMissingHitsAndSubdivisions() {
        let rate = 44_100.0 / 512
        var times = [0.37]
        for i in 0..<64 {
            times.append(times[i] + 60 / (78 + 84 * Double(i) / 63))
        }
        var signal = [Float](repeating: 0.04, count: Int((times.last! + 0.2) * rate))
        for (i, time) in times.enumerated() {
            if ![7, 18, 27, 41, 42, 53].contains(i) {
                let frame = Int((time * rate).rounded())
                signal[frame - 1] += 0.15
                signal[frame] += i % 4 == 0 ? 1.25 : 0.8
                signal[frame + 1] += 0.3
            }
            if i + 1 < times.count {
                signal[Int(((time + times[i + 1]) * 0.5 * rate).rounded())] += 0.32
            }
        }
        assertGrid(signal, rate: rate, expected: times, tolerance: 0.035)
    }

    func testRitardandoThroughQuietPassageAndOneBarRest() {
        var frames = [21]
        for i in 0..<48 { frames.append(frames[i] + 34 + i) }
        var signal = [Float](repeating: 0, count: frames.last! + 45)
        for (i, frame) in frames.enumerated() where !(20..<24).contains(i) {
            let gain: Float = i < 20 ? 1 : 0.15
            let jitter = [0, -1, 1, 0, 1][i % 5]
            signal[frame + jitter] = gain * (i % 4 == 0 ? 1 : 0.7)
            signal[frame + (34 + i) / 2] = gain * 0.28
        }
        assertGrid(signal, rate: 100, expected: frames.map { Double($0) / 100 }, tolerance: 0.04)
    }

    func testRecurringAccentsResolveHalfAndDoubleTime() {
        for period in [40, 100] {
            var signal = [Float](repeating: 0, count: 48 * period + 1)
            for i in 0...48 {
                if ![3, 9, 15, 18, 21, 29, 33, 47].contains(i) {
                    signal[i * period] = i % 4 == 0 ? 1 : (period == 40 ? 0.5 : 0.7)
                }
                if i < 48 { signal[i * period + period / 2] = period == 40 ? 0.25 : 0.4 }
            }
            let expected = (0...48).map { Double($0 * period) / 100 }
            assertGrid(signal, rate: 100, expected: expected, tolerance: 0.01)
        }
    }

    func testStepChangesInTempoKeepBeatNumbers() {
        var frames = [40]
        for period in [50, 38, 65] {
            for _ in 0..<16 { frames.append(frames.last! + period) }
        }
        var signal = [Float](repeating: 0, count: frames.last! + 1)
        for (i, frame) in frames.enumerated() { signal[frame] = i % 4 == 0 ? 1 : 0.65 }
        assertGrid(signal, rate: 100, expected: frames.map { Double($0) / 100 }, tolerance: 0.01)
    }

    func testUnaccentedPulseAtFrameZeroExtendsOnlyThroughTrack() {
        var signal = [Float](repeating: 0, count: 1_000)
        for i in 0..<17 { signal[i * 50] = 0.8 }
        assertGrid(signal, rate: 100, expected: (0..<20).map { Double($0) * 0.5 }, tolerance: 0.001)
    }

    private func assertGrid(_ signal: [Float], rate: Double, expected: [Double], tolerance: Double,
                            file: StaticString = #filePath, line: UInt = #line) {
        let actual = ReferenceDetector.beats(onsets: signal, framesPerSecond: rate)
        XCTAssertEqual(actual.count, expected.count, "Detected: \(actual)", file: file, line: line)
        XCTAssertLessThanOrEqual(actual.last ?? .infinity, Double(signal.count - 1) / rate, file: file, line: line)
        for (i, pair) in zip(actual, expected).enumerated() where abs(pair.0 - pair.1) > tolerance {
            XCTFail("First timing error at quarter \(i): \(pair.0) vs \(pair.1) s", file: file, line: line)
            break
        }
    }
}
