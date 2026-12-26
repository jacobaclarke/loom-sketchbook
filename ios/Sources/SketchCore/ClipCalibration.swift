import Foundation

extension ClipCommand {
    package var interruptsCalibration: Bool {
        switch op {
        case .transport, .pause, .resume, .record, .armLoop, .armPunch, .trigger, .switchTake,
             .takeStart, .takeLock, .seek, .preview: return true
        default: return false // e.g. loading a kit or refreshing a waveform
        }
    }
}

/// All offsets (including the mic cursor) use the mono take file's 44.1 kHz
/// clock, not the hardware sample rate. No captured audio is persisted here.
package struct ClipCalibration: Codable, Equatable, Sendable {
    package struct Route: Codable, Equatable, Sendable {
        package let output: String
        let sampleRate: Int
        let bufferFrames: Int

        package init?(output: String, sampleRate: Double, buffer: Double) {
            guard !output.isEmpty, (8_000...192_000).contains(sampleRate),
                  (0.0001...0.1).contains(buffer) else { return nil }
            self.output = output
            self.sampleRate = Int(sampleRate.rounded())
            bufferFrames = Int((sampleRate * buffer).rounded())
        }
    }

    package let route: Route
    package let measured: Int
    package let residual: Int
    private static let rate = ListeningPCM.rate
    private static let minimum = rate / 100 // The FM-1 FIFO alone takes ~11.6 ms.
    // Old readings never authorized a large correction. Only a second,
    // independently coded sweep can extend the 125 ms / +50 ms limits.
    private let confirmed: Bool?
    private static let maximum = rate * 180 / 1000
    // Within half of one 17 ms burst, closely spaced replicas can share
    // the same envelope. Never bridge a longer gap by chaining matches.
    private static let cluster = rate / 125 // 8 ms
    // Both copies travel in one player buffer, so their separation is exact
    // even if the main actor or recorder cursor is a buffer late. Change the
    // gap on each launch: a regular metronome or a fixed echo can't substitute.
    private static func makeProbes(_ gaps: [Int]) -> [[Float]] {
        gaps.map { ms in
            click + [Float](repeating: 0, count: ms * rate / 1000 - click.count) + click
        }
    }
    package static let probes = makeProbes([41, 73, 52, 84, 62])
    package static let confirmationProbes = makeProbes([67, 46, 79, 57, 90])
    package static let count = probes.count

    package func correction(for current: Route?) -> Int? {
        let upper = confirmed == true ? Self.maximum : Self.rate / 8
        let extra = confirmed == true ? Self.rate * 150 / 1000 : Self.rate / 20
        guard current == route, (Self.minimum...upper).contains(measured),
              (-Self.rate / 20...extra).contains(residual) else { return nil }
        return residual
    }

    private static let length = 768
    private static func phase(_ i: Int) -> Double {
        let x = Double(i) / Double(length - 1)
        return 2 * .pi * Double(i) / Double(rate) * (900 + 3_000 * x)
    }

    /// A 17 ms sweep, peaking below -12 dBFS. More energy at the earpiece
    /// without touching device volume or the level of any recorded take.
    package static let click: [Float] = (0..<length).map { i in
        let x = Double(i) / Double(length - 1)
        return Float(0.12 * (1 - cos(2 * .pi * x)) * sin(phase(i)))
    }

    // An in-memory candidate, never a saved correction or microphone recording.
    package struct Confirmation: Sendable, Equatable {
        fileprivate let route: Route
        fileprivate let estimated: Int
        fileprivate let delays: [Int]
    }

    package struct Report: Sendable {
        package enum Outcome: Equatable, Sendable {
            case silent, overloaded, unclear, ambiguous, unstable, outsideRange
            case confirm(Confirmation), calibrated(ClipCalibration)
        }
        package let outcome: Outcome
        package let peakDB: Double
        package let heard: Int

        // Milliseconds or a reason for each launch. No mic audio in the report.
        package enum Observation: Equatable, Sendable {
            case delay(Int), quiet, single, gap, echo, shape, edge, clipped
            case paths(Int, Int), disagreement(Int, Int)
        }
        package let observations: [Observation]

        package init(outcome: Outcome, peakDB: Double, heard: Int, observations: [Observation] = []) {
            self.observations = observations
            self.outcome = outcome
            self.peakDB = peakDB
            self.heard = heard
        }

        package var reading: ClipCalibration? {
            if case let .calibrated(value) = outcome { return value }
            return nil
        }
    }

    // Remove rumble before computing the similarity score. Subtract a
    // centered 17-sample mean on both sides of the match so we introduce no
    // phase delay. Keep the raw samples for the meter and overload check.
    private static func highPass(_ input: [Float]) -> [Float] {
        var output = [Float](repeating: 0, count: input.count)
        var sum: Double = 0
        for i in input.indices {
            sum += Double(input[i])
            if i >= 17 { sum -= Double(input[i - 17]) }
            if i >= 16 { output[i - 8] = input[i - 8] - Float(sum / 17) }
        }
        return output
    }
    private static let reference = highPass(click)

    /// Nil means no complete capture. A complete capture reports mic activity
    /// separately from how many clicks matched and whether their timing agrees.
    package static func measure(samples: [Float], cursors: [Int], estimated: Int, route: Route,
                                confirming: Confirmation? = nil) -> Report? {
        let sequence = confirming == nil ? probes : confirmationProbes
        guard cursors.count == sequence.count, samples.count <= rate * 5,
              samples.allSatisfy(\.isFinite) else { return nil }
        // Inspect a wider interval than we can safely correct. Never clamp a
        // late return to a plausible delay. Keep each launch independent.
        let lead = rate / 40, tail = rate / 5
        var previousEnd = 0
        for (cursor, probe) in zip(cursors, sequence) {
            guard cursor >= previousEnd + lead, cursor <= samples.count - tail - probe.count else { return nil }
            previousEnd = cursor + tail + probe.count
        }
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        var delays: [Int] = [], observations: [Report.Observation] = []
        func report(_ outcome: Report.Outcome) -> Report {
            Report(outcome: outcome, peakDB: max(ClipMonitor.micFloor, 20 * log10(Double(peak))),
                   heard: delays.count, observations: observations)
        }
        guard peak > 1.0 / 32768 else { return report(.silent) }
        let filtered = highPass(samples)
        var overloaded = 0, outside = 0, echoes = 0
        for (cursor, probe) in zip(cursors, sequence) {
            let gap = probe.count - length
            let window = (cursor - lead)..<(cursor + tail + gap + length)
            let pair = locatePair(filtered, window: window, gap: gap)
            let match = arrival(filtered, cursor: cursor, gap: gap)
            // Correlation gives sample accuracy on a clean or weak path. A
            // loud, distorted return can instead identify its own second copy.
            let acoustic = pair.start.map { $0 - cursor }
            func ms(_ frames: Int) -> Int { Int((Double(frames) * 1000 / Double(rate)).rounded()) }
            if let direct = match.delay, let other = match.other {
                observations.append(.paths(ms(direct), ms(other)))
                echoes += 1
                continue
            }
            if let direct = match.delay, let center = acoustic, abs(direct - center) > cluster {
                observations.append(.disagreement(ms(direct), ms(center)))
                echoes += 1
                continue
            }
            if pair.ambiguous {
                observations.append(.echo)
                echoes += 1
                continue
            }
            guard let delay = match.delay ?? acoustic else {
                observations.append(pair.note)
                continue
            }
            let start = cursor + delay
            let clipped = [start, start + gap].contains { index in
                samples[index..<(index + length)].contains { abs($0) >= 0.99 }
            }
            if clipped {
                observations.append(.clipped)
                overloaded += 1
            } else {
                observations.append(.delay(ms(delay)))
                if (minimum...maximum).contains(delay) { delays.append(delay) }
                else { outside += 1 }
            }
        }
        guard delays.count >= 3 else {
            if outside + delays.count >= 4 { return report(.outsideRange) }
            if overloaded > 0 { return report(.overloaded) }
            return report(echoes > 0 ? .ambiguous : .unclear)
        }
        guard (minimum...maximum).contains(estimated) else { return report(.outsideRange) }
        delays.sort()
        // Never pick three convenient returns out of five competing times.
        // Three are useful only if the other two were unmeasurable, and
        // cannot authorize a correction without a second set of codes.
        let middle = delays[delays.count / 2]
        let stable = delays.count == 3 ? delays : delays.filter { abs($0 - middle) <= rate / 200 }
        guard stable.count >= min(4, delays.count), stable.last! - stable.first! <= cluster else {
            return report(.unstable)
        }
        func median(_ values: [Int]) -> Int {
            (values[(values.count - 1) / 2] + values[values.count / 2]) / 2
        }
        let measured: Int
        if let prior = confirming {
            let both = (prior.delays + stable).sorted()
            guard prior.route == route, abs(prior.estimated - estimated) <= rate / 200,
                  both.last! - both.first! <= cluster else { return report(.unstable) }
            measured = median(both)
        } else {
            measured = median(stable)
            guard measured - estimated >= -rate / 20, measured - estimated <= rate * 150 / 1000 else {
                return report(.outsideRange)
            }
            if stable.count < 4 || measured > rate / 8 || measured - estimated > rate / 20 {
                return report(.confirm(Confirmation(route: route, estimated: estimated, delays: stable)))
            }
        }
        let result = Self(route: route, measured: measured, residual: measured - estimated,
                          confirmed: confirming != nil)
        return report(result.correction(for: route) == nil ? .outsideRange : .calibrated(result))
    }

    private struct Pair {
        var start: Int?
        var note: Report.Observation = .quiet
        var ambiguous = false
    }

    // Independently find the two loudest isolated bursts, including returns
    // outside the correction window. The energy centroid of our symmetric
    // probe is at its midpoint. Don't anchor to the loudest individual sample.
    private static func locatePair(_ samples: [Float], window: Range<Int>, gap: Int) -> Pair {
        let block = rate / 1000
        let levels = stride(from: window.lowerBound, through: window.upperBound - block, by: block).map { i in
            samples[i..<(i + block)].reduce(Float(0)) { $0 + $1 * $1 }
        }
        let floor = max(Float(0.000001), levels.sorted()[levels.count / 2])
        guard let first = levels.indices.max(by: { levels[$0] < levels[$1] }), levels[first] > 12 * floor else {
            return Pair()
        }
        let separate = levels.indices.filter { abs($0 - first) >= 25 }
        guard let second = separate.max(by: { levels[$0] < levels[$1] }),
              levels[second] > max(12 * floor, levels[first] * 0.03) else { return Pair(note: .single) }
        let a = min(first, second), b = max(first, second)
        let spacing = (b - a) * block
        guard abs(spacing - gap) <= 5 * block else { return Pair(note: .gap) }
        // A loud stray burst alone isn't a second path. Look for a second
        // *pair* with the transmitted spacing, not just any third peak in
        // the entire capture window. Both must be away from the main pair.
        let offset = Int((Double(gap) / Double(block)).rounded())
        func extra(_ i: Int) -> Bool {
            levels.indices.contains(i) && abs(i - a) >= 12 && abs(i - b) >= 12 &&
                levels[i] > 0.48 * levels[second]
        }
        for i in levels.indices where extra(i) {
            if ((i + offset - 2)...(i + offset + 2)).contains(where: extra) {
                return Pair(ambiguous: true)
            }
        }

        func center(_ bin: Int) -> Int? {
            let mid = window.lowerBound + bin * block + block / 2
            var power = 0.0, moment = 0.0, spread = 0.0
            for i in max(window.lowerBound, mid - length / 2)..<min(window.upperBound, mid + length / 2) {
                let energy = Double(samples[i] * samples[i])
                let t = Double(i - mid)
                power += energy
                moment += t * energy
                spread += t * t * energy
            }
            let mean = moment / power
            // Exclude impulses and sustained tones. A clean sweep has an
            // energy standard deviation of about 2.5 ms before filtering.
            let width = sqrt(max(0, spread / power - mean * mean)) / Double(block)
            guard (1.0...4.2).contains(width) else { return nil }
            return mid + Int(mean.rounded())
        }
        guard let x = center(a), let y = center(b), abs(y - x - gap) <= block * 2 else { return Pair(note: .shape) }
        let start = x - length / 2
        guard start >= window.lowerBound, start + gap + length <= window.upperBound else { return Pair(note: .edge) }
        // Compare the recorded copies to ONE ANOTHER, not to the synthesized
        // tone. Allow a few samples for independent USB and microphone clocks.
        let margin = 8
        for slip in -margin...margin {
            var dot: Float = 0, p: Float = 0, q: Float = 0
            for i in (start + margin)..<(start + length - margin) {
                let u = samples[i], v = samples[i + gap + slip]
                dot += u * v
                p += u * u
                q += v * v
            }
            if dot > 0.5 * sqrt(p * q) { return Pair(start: start) }
        }
        // Gain control or resampling can change phase between copies. Only
        // trust the energy profile on a high-contrast path with the correct
        // burst widths, centers within 1 ms of the coded interval and matching
        // 1 ms envelopes. Four different codes must still agree.
        if levels[second] > 100 * floor, abs(y - x - gap) <= block {
            var dot: Float = 0, p: Float = 0, q: Float = 0
            for i in stride(from: start, through: start + length - block, by: block) {
                var u: Float = 0, v: Float = 0
                for j in i..<(i + block) {
                    u += samples[j] * samples[j]
                    v += samples[j + gap] * samples[j + gap]
                }
                dot += u * v
                p += u * u
                q += v * v
            }
            if dot > 0.92 * sqrt(p * q) { return Pair(start: start) }
        }
        return Pair(note: .shape)
    }

    // Use a matched filter for precise timing, including quiet returns that
    // don't stand out above room noise. Score both halves; an isolated chirp
    // or a reflection at a fixed delay is not the transmitted code.
    private static func arrival(_ samples: [Float], cursor: Int, gap: Int) -> (delay: Int?, other: Int?) {
        // Score either side of the legal interval too. Otherwise a louder
        // reflection just inside the interval can hide an early direct sound.
        let search = (minimum - cluster)...(maximum + cluster)
        let energy = reference.reduce(Float(0)) { $0 + $1 * $1 }
        var scores = [Float](repeating: 0, count: search.upperBound + 1)
        var best = 0
        for delay in search {
            let start = cursor + delay
            var a: Float = 0, b: Float = 0, p: Float = 0, q: Float = 0
            for i in click.indices {
                let x = samples[start + i], y = samples[start + i + gap]
                a += x * reference[i]
                b += y * reference[i]
                p += x * x
                q += y * y
            }
            guard min(p, q) > 0.00002 else { continue } // -76 dBFS RMS
            let match = min(abs(a) / sqrt(energy * p), abs(b) / sqrt(energy * q))
            guard match >= 0.20 else { continue }
            scores[delay] = min(abs(a), abs(b))
            if scores[delay] > scores[best] { best = delay }
        }
        guard best != 0 else { return (nil, nil) }
        // Both halves must match at this exact delay. Keep the asymmetric
        // evidence threshold: the later reflection may be louder than the
        // direct arrival. Find the peak (not the threshold crossing) of the
        // first response, allowing 1 ms for lobes of the same correlation.
        var first = best, last = best
        for i in search {
            let limit: Float = i < best ? 0.4 : 0.8
            if scores[i] >= limit * scores[best] {
                first = min(first, i)
                last = max(last, i)
            }
        }
        func peak(_ range: ClosedRange<Int>) -> Int {
            range.max { scores[$0] < scores[$1] }!
        }
        let early = peak(first...min(first + rate / 1000, last))
        if last - first > cluster {
            return (early, peak((last - rate / 1000)...last))
        }
        return (early, nil)
    }
}
