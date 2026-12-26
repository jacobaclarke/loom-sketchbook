import XCTest
@testable import SketchCore

final class ClipCalibrationTests: XCTestCase {
    private let route = ClipCalibration.Route(output: "FM-1", sampleRate: 44_100, buffer: 256.0 / 44_100)!
    private let cursors = [7000, 23000, 40117, 57532, 75000]
    // 4 ms input + 6 ms buffer + 10 ms presentation + 512 downstream frames.
    private let estimated = ClipTiming.markFrame(cursor: 0, age: 0, inputLatency: 0.004, ioBuffer: 0.006) +
        Int(ClipTiming.outputFrames(presentation: 0.01, outputLatency: 0.004, ioBuffer: 0.006).rounded())

    private func loopback(_ delays: [Int], gain: Float = -0.16, echo: Float = 0.15,
                          probes: [[Float]] = ClipCalibration.probes) -> [Float] {
        var seed: UInt32 = 77
        var file: [Float] = (0..<90000).map { _ in
            seed = seed &* 1664525 &+ 1013904223
            return (Float(seed) / Float(UInt32.max) - 0.5) * 0.002
        }
        for (index, delay) in delays.enumerated() {
            let cursor = cursors[index]
            for (i, sample) in probes[index].enumerated() {
                file[cursor + delay + i] += gain * sample
                file[cursor + delay + i + 712] += gain * sample * echo
            }
        }
        return file
    }

    private func result(_ file: [Float]) -> ClipCalibration? {
        ClipCalibration.measure(samples: file, cursors: cursors, estimated: estimated, route: route)?.reading
    }

    // The two returns are similar to one another but no longer to the
    // original sweep. Check the launch time, not just the acceptance count.
    func testDistortedPairsUseTheirSpacingWithoutADryWaveformMatch() throws {
        var file = loopback([])
        var seed: UInt32 = 131
        let distorted: [Float] = ClipCalibration.click.indices.map { i in
            seed = seed &* 1664525 &+ 1013904223
            let noise = Double(seed) / Double(UInt32.max) * 2 - 1
            let envelope = 0.5 - 0.5 * cos(2 * .pi * Double(i) / 767)
            return Float(0.66 * envelope * noise)
        }
        for (index, cursor) in cursors.enumerated() {
            let gap = ClipCalibration.probes[index].count - ClipCalibration.click.count
            for (i, x) in distorted.enumerated() {
                file[cursor + 1800 + i] += x
                file[cursor + 1800 + gap + i + 1] += 0.65 * x
            }
        }
        let report = try XCTUnwrap(ClipCalibration.measure(samples: file, cursors: cursors,
                                                          estimated: estimated, route: route))
        XCTAssertEqual(report.peakDB, -4, accuracy: 0.3)
        XCTAssertEqual(report.heard, 5)
        XCTAssertEqual(try XCTUnwrap(report.reading).measured, 1800, accuracy: 30)
    }

    func testStrongPairsCanChangePhaseButMustKeepTheirEnvelopeAndSpacing() throws {
        func attempt(slippage: Int) throws -> ClipCalibration.Report {
            var file = loopback([])
            var seed: UInt32 = 8
            for (number, cursor) in cursors.enumerated() {
                let gap = ClipCalibration.probes[number].count - ClipCalibration.click.count
                for offset in [0, gap + slippage] {
                    for i in ClipCalibration.click.indices {
                        seed = seed &* 1664525 &+ 1013904223
                        let noise = Double(seed) / Double(UInt32.max) * 2 - 1
                        let envelope = 0.5 - 0.5 * cos(2 * .pi * Double(i) / 767)
                        file[cursor + 1800 + offset + i] += Float(0.64 * noise * envelope)
                    }
                }
            }
            return try XCTUnwrap(ClipCalibration.measure(samples: file, cursors: cursors,
                                                        estimated: estimated, route: route))
        }
        let good = try attempt(slippage: 3)
        XCTAssertEqual(good.heard, 5)
        XCTAssertEqual(try XCTUnwrap(good.reading).measured, 1800, accuracy: 30)
        let wrong = try attempt(slippage: 570)
        XCTAssertNil(wrong.reading)
        XCTAssertEqual(wrong.observations, Array(repeating: .gap, count: 5))
    }

    func testLongPathWithTwoOverlapsCountsOnlyTheThreeClearPairs() throws {
        var file = loopback([6615, 6610, 6590, 6595, 6395], gain: 1, echo: 0)
        for index in [2, 3] {
            for (i, sample) in ClipCalibration.probes[index].enumerated() {
                file[cursors[index] + 7302 + i] += sample
            }
        }
        let first = try XCTUnwrap(ClipCalibration.measure(samples: file, cursors: cursors,
                                                          estimated: estimated, route: route))
        XCTAssertEqual(first.heard, 3)
        XCTAssertNil(first.reading)
        XCTAssertEqual(first.observations, [.delay(150), .delay(150), .paths(149, 166),
                                            .paths(150, 166), .delay(145)])
    }

    func testLongPathRequiresFreshCodesAndConsistentRouteAndTiming() throws {
        let first = try XCTUnwrap(ClipCalibration.measure(samples: loopback([6615, 6610, 6395]),
                                                         cursors: cursors, estimated: estimated, route: route))
        guard case .confirm(let candidate) = first.outcome else { return XCTFail("Expected confirmation") }
        XCTAssertNil(first.reading)
        func check(_ delays: [Int], other: Bool = false, replay: Bool = false) throws -> ClipCalibration.Report {
            let file = loopback(delays, probes: replay ? ClipCalibration.probes : ClipCalibration.confirmationProbes)
            let output = other ? ClipCalibration.Route(output: "other", sampleRate: 44_100, buffer: 0.006)! : route
            return try XCTUnwrap(ClipCalibration.measure(samples: file, cursors: cursors, estimated: estimated,
                                                          route: output, confirming: candidate))
        }
        let second = [6525, 6610, 6600]
        let reading = try XCTUnwrap(check(second).reading)
        XCTAssertEqual(reading.measured, 6605)
        let saved = try JSONDecoder().decode(ClipCalibration.self, from: JSONEncoder().encode(reading))
        XCTAssertEqual(saved.correction(for: route), 6605 - estimated)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        legacy.removeValue(forKey: "confirmed")
        let old = try JSONDecoder().decode(ClipCalibration.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(old.correction(for: route))
        XCTAssertNil(try check(second, other: true).reading)
        XCTAssertNil(try check(second, replay: true).reading)
        XCTAssertNil(try check([6615, 6600]).reading)
        XCTAssertNil(try check([5700, 5700, 5700, 5700]).reading)
        XCTAssertNil(try check([6600, 6600, 6600, 5700, 5700]).reading)
    }

    func testProbeTimingAndFailureDetails() throws {
        func report(_ file: [Float]) throws -> ClipCalibration.Report {
            try XCTUnwrap(ClipCalibration.measure(samples: file, cursors: cursors, estimated: estimated, route: route))
        }
        let probe = ClipCalibration.click
        let gaps = ClipCalibration.probes.map { $0.count - probe.count }
        XCTAssertEqual(gaps, [41, 73, 52, 84, 62].map { $0 * 44100 / 1000 })
        for pair in ClipCalibration.probes {
            XCTAssertEqual(pair.prefix(probe.count), probe[...])
            XCTAssertEqual(pair.suffix(probe.count), probe[...])
            XCTAssertTrue(pair.dropFirst(probe.count).dropLast(probe.count).allSatisfy { $0 == 0 })
        }
        for delay in [-440, 100, 8200] {
            let missed = try report(loopback(Array(repeating: delay, count: 5), gain: 2.6, echo: 0))
            XCTAssertEqual(missed.outcome, .outsideRange)
            XCTAssertEqual(missed.heard, 0)
            XCTAssertEqual(missed.observations.count, 5)
            XCTAssertNil(missed.reading)
        }
        let normal = Array(repeating: 1800, count: 5)
        let good = try report(loopback(normal))
        XCTAssertEqual(good.observations, Array(repeating: .delay(41), count: 5))
        let echo = try report(loopback(normal, echo: 0.96))
        XCTAssertEqual(echo.outcome, .ambiguous)
        XCTAssertNil(echo.reading)
        XCTAssertEqual(echo.observations, Array(repeating: .paths(41, 57), count: 5))
        var clipped = loopback(normal)
        for (cursor, gap) in zip(cursors, gaps) { clipped[cursor + 1800 + gap + 384] = 1 }
        XCTAssertEqual(try report(clipped).outcome, .overloaded)
    }

    private func reflected(_ lag: Int, gain: Float, both: Bool = true, delay: Int = 1800) throws -> ClipCalibration.Report {
        var file = loopback([])
        for (cursor, probe) in zip(cursors, ClipCalibration.probes) {
            for (i, x) in probe.enumerated() {
                let start = cursor + delay + i
                file[start] += x
                if both || i < ClipCalibration.click.count { file[start + lag] += x * gain }
            }
        }
        // Normalize to the strong but unclipped mic peak reported on device.
        let scale: Float = 0.63 / file.map(abs).max()!
        return try XCTUnwrap(ClipCalibration.measure(samples: file.map { $0 * scale }, cursors: cursors,
                                                     estimated: estimated, route: route))
    }

    func testFirstArrivalSurvivesStrongCloseReflections() throws {
        for (lag, gain) in [(110, Float(0.95)), (190, -1.35), (265, 1.35), (326, 0.95)] {
            let report = try reflected(lag, gain: gain)
            XCTAssertEqual(report.heard, 5, "lag \(lag): \(report.observations)")
            XCTAssertEqual(try XCTUnwrap(report.reading).measured, 1800, accuracy: 3)
        }
    }

    func testOneUnpairedBurstIsNotASecondCodedReturn() throws {
        let report = try reflected(712, gain: 0.90, both: false)
        XCTAssertEqual(report.heard, 5)
        XCTAssertEqual(try XCTUnwrap(report.reading).measured, 1800, accuracy: 3)
    }

    func testSeparateStrongReturnsGiveBothTimesAndNoCorrection() throws {
        for gain: Float in [0.91, -1.35] {
            let report = try reflected(712, gain: gain)
            XCTAssertEqual(report.heard, 0)
            XCTAssertNil(report.reading)
            XCTAssertEqual(report.observations, Array(repeating: .paths(41, 57), count: 5))
        }
    }

    func testDoNotSubstituteALouderInRangeEchoForAnEarlyArrival() throws {
        let report = try reflected(260, gain: 1.35, delay: 350)
        XCTAssertNil(report.reading)
        XCTAssertEqual(report.heard, 0)
    }

    func testOneClickFixedRepeatAndWrongCodesCannotSetTiming() throws {
        for code in [[], [0], [0, 2100], [0, 2600, 5200]] {
            var file = loopback([])
            for cursor in cursors {
                for offset in code {
                    for (i, x) in ClipCalibration.click.enumerated() { file[cursor + 1700 + offset + i] += 2.6 * x }
                }
            }
            let report = try XCTUnwrap(ClipCalibration.measure(samples: file, cursors: cursors, estimated: estimated, route: route))
            XCTAssertNil(report.reading)
            if code == [0] { XCTAssertEqual(report.observations, Array(repeating: .single, count: 5)) }
        }
    }

    func testSignedResidualWithNoiseInversionWeakEchoAndOneBadLaunch() throws {
        XCTAssertEqual(estimated, 1394)
        let late = try XCTUnwrap(result(loopback([1800, 1798, 1802, 1800, 2700])))
        XCTAssertEqual(late.measured, 1800)
        XCTAssertEqual(late.correction(for: route), 406)
        let early = try XCTUnwrap(result(loopback([1160, 1150, 1140, 1150], gain: 0.3)))
        XCTAssertEqual(early.correction(for: route), -244)
        XCTAssertEqual(result(loopback(Array(repeating: estimated, count: 5)))?.correction(for: route), 0)
    }

    func testQuietEarpieceAgainstRoomRumble() throws {
        // A weak acoustic path, with a much louder fan and a 16-bit mic.
        var file = loopback([1640, 1640, 1640, 1640, 1640], gain: -0.004)
        for i in file.indices {
            let fan = 0.006 * sin(2 * Double.pi * 120 * Double(i) / 44100)
            file[i] = Float(Int16((file[i] + Float(fan)) * 32767)) / 32767
        }
        XCTAssertEqual(try XCTUnwrap(result(file)).measured, 1640, accuracy: 2)
    }

    // A resonant earpiece smears the sweep: the mic peaks at -4 dBFS but
    // no single phase of the dry waveform explains the recorded burst.
    private func ringingReturn(_ delays: [Int], echo: Float = 0) -> [Float] {
        let frequency = 2 * Double.pi * 3100 / 44100
        let decay = exp(-frequency / (2 * 36))
        var a = 0.0, b = 0.0
        let ring = (ClipCalibration.click + [Float](repeating: 0, count: 512)).map { x -> Float in
            let y = Double(x) + 2 * decay * cos(frequency) * a - decay * decay * b
            b = a
            a = y
            return Float(y)
        }
        var file = loopback([])
        let scale: Float = 0.63 / ring.map(abs).max()!
        for (index, delay) in delays.enumerated() {
            for offset in [0, ClipCalibration.probes[index].count - ClipCalibration.click.count] {
                let start = cursors[index] + delay + offset
                for (i, x) in ring.enumerated() {
                    file[start + i] += x * scale
                    file[start + i + 712] += x * scale * echo
                }
            }
        }
        return file
    }

    func testLoudResonantEarpiece() throws {
        let file = ringingReturn([1800, 1804, 1796, 1801, 1799])
        let report = try XCTUnwrap(ClipCalibration.measure(samples: file, cursors: cursors,
                                                          estimated: estimated, route: route))
        XCTAssertEqual(report.peakDB, -4, accuracy: 0.1)
        XCTAssertEqual(report.heard, 5)
        XCTAssertEqual(try XCTUnwrap(report.reading).measured, 1800, accuracy: 44)
    }

    func testResonanceCannotOverrideEchoOrTimingChecks() throws {
        let all = [1800, 1800, 1800, 1800, 1800]
        XCTAssertNil(result(ringingReturn(all, echo: 0.95)))
        XCTAssertNil(result(ringingReturn(all, echo: 1.7)))
        XCTAssertNil(result(ringingReturn([1800, 1810, 1820])))
        XCTAssertNil(result(ringingReturn([1300, 1700, 2100, 2500, 2900])))
        XCTAssertEqual(try XCTUnwrap(result(ringingReturn([1800, 1801, 1798, 1800]))).measured, 1800, accuracy: 44)
    }

    func testLoudSynchronizedNonProbesDoNotCalibrate() {
        // Even repeated exactly on cue, these sounds aren't our rising chirp.
        func tone(_ frames: Int, hz: Double = 3900) -> [Float] {
            (0..<frames).map { i -> Float in
                let x = Double(i)
                let envelope = 1 - cos(2 * .pi * x / Double(frames - 1))
                return Float(0.315 * envelope * sin(2 * .pi * hz * x / 44100))
            }
        }
        let bursts = [[Float(0.63)], tone(768), tone(132), tone(132, hz: 3000),
                      tone(132, hz: 4800), Array(ClipCalibration.click.reversed())]
        for burst in bursts {
            var file = loopback([])
            for cursor in cursors {
                for (i, sample) in burst.enumerated() { file[cursor + 1800 + i] += sample }
            }
            XCTAssertNil(result(file))
        }
    }

    func testMicAndClickDiagnosticsAreIndependentOfTimingAcceptance() throws {
        func report(_ file: [Float]) throws -> ClipCalibration.Report {
            try XCTUnwrap(ClipCalibration.measure(samples: file, cursors: cursors, estimated: estimated, route: route))
        }
        let silence = try report(Array(repeating: 0, count: 90000))
        XCTAssertEqual(silence.outcome, .silent)
        XCTAssertEqual(silence.peakDB, ClipMonitor.micFloor)
        let noise = try report(loopback([]))
        XCTAssertEqual(noise.outcome, .unclear)
        XCTAssertGreaterThan(noise.peakDB, -61)
        XCTAssertEqual(noise.heard, 0)
        let few = try report(loopback([1500, 1500]))
        XCTAssertEqual(few.outcome, .unclear)
        XCTAssertEqual(few.heard, 2)
        let jitter = try report(loopback([1500, 1520, 2500, 2520, 4000]))
        XCTAssertEqual(jitter.heard, 5)
        XCTAssertEqual(jitter.outcome, .unstable)
        XCTAssertEqual(try report(loopback(Array(repeating: 1600, count: 5), gain: 10)).outcome, .overloaded)
        for delay in [4200, 6615, 6800] {
            let extra = try report(loopback(Array(repeating: delay, count: 5)))
            XCTAssertEqual(extra.heard, 5)
            guard case .confirm = extra.outcome else { return XCTFail("Unconfirmed delay: \(delay)") }
            XCTAssertNil(extra.reading)
        }
        let largeError = ClipCalibration.measure(samples: loopback(Array(repeating: 7800, count: 5)),
                                                 cursors: cursors, estimated: 900, route: route)
        XCTAssertEqual(largeError?.outcome, .outsideRange)
        let ok = try report(loopback(Array(repeating: 1600, count: 4)))
        XCTAssertEqual(ok.heard, 4)
        XCTAssertEqual(ok.reading?.measured, 1600)
        XCTAssertLessThanOrEqual(ClipCalibration.click.map(abs).max()!, 0.24)
    }

    func testUnreliableOrIncompleteRunsAreNotApplied() {
        XCTAssertNil(result([Float](repeating: 0, count: 90000)))
        XCTAssertNil(result(loopback([])))
        XCTAssertNil(result(loopback([1500, 1500, 1500])))
        XCTAssertNil(result(loopback([1500, 1520, 2500, 2520, 4000])))
        XCTAssertNil(result(loopback(Array(repeating: 1600, count: 5), echo: 0.95)))
        XCTAssertNil(result(loopback(Array(repeating: 1600, count: 5), echo: 1.7)))
        XCTAssertNil(result(loopback(Array(repeating: 1600, count: 5), gain: 10)))
        XCTAssertNil(result(loopback(Array(repeating: 4200, count: 5))))
        XCTAssertNil(result(loopback(Array(repeating: 1600, count: 5)).dropLast(5000).map { $0 }))
        let valid = loopback(Array(repeating: 1600, count: 5))
        for bad in [[Int.max], [1, 2, 3, 4, 5], Array(cursors.prefix(4)) + [Int.max]] {
            XCTAssertNil(ClipCalibration.measure(samples: valid, cursors: bad, estimated: estimated, route: route))
        }
    }

    func testSavedReadingRequiresTheMeasuredRouteAndBuffer() throws {
        let measured = try XCTUnwrap(result(loopback(Array(repeating: 1600, count: 5))))
        let saved = try JSONDecoder().decode(ClipCalibration.self, from: JSONEncoder().encode(measured))
        XCTAssertEqual(saved.correction(for: route), 206)
        XCTAssertNil(saved.correction(for: nil))
        XCTAssertNil(saved.correction(for: .init(output: "Other", sampleRate: 44_100, buffer: 256.0 / 44_100)))
        XCTAssertNil(saved.correction(for: .init(output: "FM-1", sampleRate: 48_000, buffer: 256.0 / 48_000)))
        XCTAssertNil(saved.correction(for: .init(output: "FM-1", sampleRate: 44_100, buffer: 512.0 / 44_100)))
        XCTAssertNil(ClipCalibration.Route(output: "FM-1", sampleRate: .nan, buffer: 0))
    }

    @MainActor func testPanelCommandsPreemptCalibrationAndDisconnectClearsTheDisplay() throws {
        func command(_ op: ClipCommand.Op, lane: UInt8 = 0) throws -> ClipCommand {
            try XCTUnwrap(ClipCommand([240, 125, 76, 67, 1, op.rawValue, lane, 0, 42, 0, 0, 0, 10, 110, 100, 64, 0, 247]))
        }
        for op: ClipCommand.Op in [.record, .armLoop, .armPunch, .trigger, .transport, .resume] {
            XCTAssertTrue(try command(op).interruptsCalibration)
        }
        for op: ClipCommand.Op in [.groups, .prepare, .info, .mix] {
            XCTAssertFalse(try command(op).interruptsCalibration)
        }
        let monitor = ClipMonitor()
        monitor.reportTiming(lane: 0, limited: true)
        monitor.receive(try command(.transport))
        XCTAssertTrue(monitor.limitedLanes.isEmpty)
        monitor.reportTiming(lane: 2, limited: true)
        monitor.reportTiming(lane: 1, limited: true)
        monitor.reportTiming(lane: 2, limited: false)
        XCTAssertEqual(monitor.limitedLanes, [1])
        monitor.receive(try command(.stop, lane: 1)) // scene boundary, not a transport stop
        XCTAssertTrue(monitor.transportRunning)
        monitor.receive(try command(.stop))
        XCTAssertFalse(monitor.transportRunning)
        monitor.calibration = try XCTUnwrap(result(loopback(Array(repeating: 1600, count: 5))))
        monitor.calibrating = true
        monitor.calibrationMismatch = true
        monitor.calibrationNote = "Test"
        monitor.calibrationLiveDB = -36
        monitor.calibrationReport = .init(outcome: .unclear, peakDB: -30, heard: 2)
        monitor.disconnect()
        XCTAssertFalse(monitor.calibrating)
        XCTAssertFalse(monitor.calibrationMismatch)
        XCTAssertTrue(monitor.limitedLanes.isEmpty)
        XCTAssertNil(monitor.calibration)
        XCTAssertNil(monitor.calibrationNote)
        XCTAssertNil(monitor.calibrationLiveDB)
        XCTAssertNil(monitor.calibrationReport)
    }

    func testBandLimitedClickSurvivesPCMQuantizationAndRecorderBlockJitter() throws {
        let file = loopback([1500, 1560, 1620, 1680, 1740], gain: 0.07)
        var filtered = [Float](repeating: 0, count: file.count)
        var last: Float = 0
        for i in file.indices {
            last += 0.35 * (file[i] - last)
            filtered[i] = Float(Int16(last * 32767)) / 32767
        }
        let reading = try XCTUnwrap(result(filtered))
        XCTAssertEqual(reading.measured, 1620, accuracy: 3)
    }

    func testColdLaunchUsesRemainingLeadOrPlaysImmediately() throws {
        let reading = try XCTUnwrap(result(loopback(Array(repeating: 1800, count: 5))))
        let start = try XCTUnwrap(ClipCommand([240, 125, 76, 67, 1, 4, 0, 0, 42, 0, 0, 0, 10, 110, 100, 64,
                                              4, 48, 9, 0, 0, 127, 15, 44, 2, 247]))
        func render(_ cue: ClipCommand, age: Double) -> Double? {
            ClipTiming.renderTime(cue, tempo: 1200, now: 1 + age,
                presentation: 0.01, outputLatency: 0.004, ioBuffer: 0.006, stretchLatency: 0, lane: nil,
                correction: reading.residual)
        }
        XCTAssertNil(render(start, age: 0)) // missing timestamp
        var queue = ClipLaunchQueue()
        queue.receive(start, received: 1)
        let cue = try XCTUnwrap(queue.take(for: start))
        XCTAssertEqual(try XCTUnwrap(render(cue, age: 0.12)), 1.3 - 1359.0 / 44100, accuracy: 1.0 / 44100)
        XCTAssertNil(render(cue, age: 0.29)) // deadline already passed
    }

    func testRoundTripErrorAppliedOnlyOnceAndOnlyToAdvanceCues() throws {
        func renderLead(_ delay: Int, scheduled: Bool = true) throws -> Int? {
            let times = Array(repeating: delay, count: 5)
            var report = try XCTUnwrap(ClipCalibration.measure(samples: loopback(times), cursors: cursors,
                                                              estimated: estimated, route: route))
            if case .confirm(let pending) = report.outcome {
                let file = loopback(times, probes: ClipCalibration.confirmationProbes)
                report = try XCTUnwrap(ClipCalibration.measure(samples: file, cursors: cursors, estimated: estimated,
                                                              route: route, confirming: pending))
            }
            let calibration = try XCTUnwrap(report.reading)
            var bytes: [UInt8] = [240, 125, 76, 67, 1, 4, 0, 0, 42, 0, 0, 0, 10, 110, 100, 64, 4, 48, 9, 0, 0, 127, 15]
            if scheduled { bytes += Frame.encode(300, width: 2) }
            let start = try XCTUnwrap(ClipCommand(bytes + [247]))
            var queue = ClipLaunchQueue()
            queue.receive(start, received: 1)
            let cue = try XCTUnwrap(queue.take(for: start))
            let render = ClipTiming.renderTime(cue, tempo: 1200, now: 1,
                presentation: 0.01, outputLatency: 0.004, ioBuffer: 0.006, stretchLatency: 0, lane: nil,
                correction: try XCTUnwrap(calibration.correction(for: route)))
            return render.map { Int(((1.3 - $0) * 44100).rounded()) }
        }
        // Actual return after a cut made with the 441-frame mic estimate.
        for delay in [1800, 1150, 6615] {
            XCTAssertEqual(try renderLead(delay), delay - 441)
        }
        XCTAssertNil(try renderLead(1800, scheduled: false))
    }
}
