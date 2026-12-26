import Foundation

/// Offline quarter-note tracking from a uniformly sampled onset-strength envelope.
public enum ReferenceDetector {
    /// Seconds from frame zero, starting at the first estimated 4/4 downbeat.
    /// With no consistent accent, the first pulse is treated as beat one.
    public static func beats(onsets: [Float], framesPerSecond: Double) -> [Double] {
        guard framesPerSecond.isFinite, framesPerSecond >= 10,
              Double(onsets.count) >= framesPerSecond * 0.5 else { return [] }

        // Bound the tempo lattice for high-rate input. Keep transients, not averages.
        let hop = Int(ceil(framesPerSecond / 160))
        let rate = framesPerSecond / Double(hop)
        var signal = [Double](repeating: 0, count: (onsets.count - 1) / hop + 1)
        for (i, value) in onsets.enumerated() where value.isFinite && value > 0 {
            signal[i / hop] = max(signal[i / hop], Double(value))
        }
        guard let peak = signal.max(), peak > 0 else { return [] }
        let strength = transientStrength(signal, rate: rate, peak: peak)
        let radius = max(1, Int((rate * 0.04).rounded()))
        let weights = (0...radius).map { exp(-0.5 * pow(Double($0) / (rate * 0.024), 2)) }
        var evidence = strength
        var nearest = Array(strength.indices)
        for i in strength.indices where strength[i] > 0 {
            for j in max(0, i - radius)...min(strength.count - 1, i + radius) {
                let score = strength[i] * weights[abs(j - i)]
                if score > evidence[j] {
                    evidence[j] = score
                    nearest[j] = i
                }
            }
        }

        var path = pulsePath(evidence, rate: rate)
        guard path.count >= 3 else { return [] }
        // Strong eighths or missing backbeats can win the pulse search at double
        // or half time. Switch only for a clearly stronger recurring 4/4 accent.
        var meter = accents(path.map { signal[nearest[$0]] })
        for grid in alternatePulses(path, rate: rate) where grid.count >= 12 {
            let candidate = accents(grid.map { signal[nearest[$0]] })
            if candidate.contrast > meter.contrast + 0.1 {
                path = grid
                meter = candidate
            }
        }
        // Bridge rests on the smooth path but snap real hits to the attack.
        var result = path.dropFirst(meter.phase).map { nearest[$0] }
        // A final weak or missing hit need not end the grid early. Stay in integer
        // frames so a beat exactly at the last sample isn't lost to roundoff.
        let period = path[path.count - 1] - path[path.count - 2]
        while let last = result.last, last + period < signal.count {
            result.append(last + period)
        }
        return result.map { Double($0 * hop) / framesPerSecond }
    }

    private static func transientStrength(_ signal: [Double], rate: Double, peak: Double) -> [Double] {
        // Subtract the local floor, including at the edges of a cropped track.
        let radius = Int((rate * 0.09).rounded())
        let block = Int(rate.rounded())
        var maxima = [Double](repeating: 0, count: (signal.count - 1) / block + 1)
        var strength = signal
        var sum = signal.prefix(radius).reduce(0, +)
        for i in signal.indices {
            if i + radius < signal.count { sum += signal[i + radius] }
            if i > radius { sum -= signal[i - radius - 1] }
            let width = min(i + radius + 1, signal.count) - max(i - radius, 0)
            strength[i] = max(0, signal[i] - 1.1 * sum / Double(width))
            maxima[i / block] = max(maxima[i / block], strength[i])
        }
        // Normalize over several beats, preserving within-bar accent differences.
        for b in maxima.indices {
            let nearby = maxima[max(0, b - 2)...min(b + 2, maxima.count - 1)]
            let rms = sqrt(nearby.reduce(0) { $0 + $1 * $1 } / Double(nearby.count))
            let level = max(rms, peak * 0.02)
            for i in (b * block)..<min((b + 1) * block, strength.count) {
                strength[i] = min(1.8, strength[i] / level)
            }
        }
        return strength
    }

    private static func pulsePath(_ evidence: [Double], rate: Double) -> [Int] {
        // State = (frame, incoming quarter-note period), roughly 55–205 BPM.
        // A per-beat cost discourages following subdivisions. Weighting by the
        // square root of duration balances dense paths against half-time paths.
        let periods = Int((rate * 0.29).rounded())...Int((rate * 1.09).rounded())
        let width = periods.upperBound + 1
        var reward = [Double](repeating: 0, count: width)
        var cost = reward
        var change = reward
        for p in periods {
            let seconds = Double(p) / rate
            let scale = sqrt(seconds / 0.5)
            reward[p] = scale * (1 - 0.05 * pow(log2(seconds / 0.53), 2))
            cost[p] = scale * 0.23
            change[p] = 3 * log(Double(p) / Double(p - 1))
        }

        // Each row stores the best score for each *next* interval. Keep only a
        // ring of live scores and one byte per state for the reverse walk.
        var scores = [Double](repeating: 0, count: width * width)
        var predecessor = [UInt8](repeating: 0, count: width * evidence.count)
        var best = 0.0, frame = 0, period = 0
        for t in evidence.indices {
            let row = (t % width) * width
            let trace = t * width
            for p in periods {
                let prior = t < p ? 0 : scores[((t - p) % width) * width + p]
                let score = prior + evidence[t] * reward[p] - cost[p]
                scores[row + p] = max(0, score)
                if score > 0 { predecessor[trace + p] = UInt8(p) }
                if score > best {
                    best = score
                    frame = t
                    period = p
                }
            }

            // Maximize score(q) - 3 |log(p/q)| over all incoming periods q.
            // Log differences add, so two linear sweeps replace a quadratic search.
            for p in periods.dropFirst() {
                let candidate = scores[row + p - 1] - change[p]
                if candidate > scores[row + p] {
                    scores[row + p] = candidate
                    predecessor[trace + p] = predecessor[trace + p - 1]
                }
            }
            for p in periods.dropLast().reversed() {
                let candidate = scores[row + p + 1] - change[p + 1]
                if candidate > scores[row + p] {
                    scores[row + p] = candidate
                    predecessor[trace + p] = predecessor[trace + p + 1]
                }
            }
        }

        var path = [Int]()
        while period > 0 {
            path.append(frame)
            frame -= period
            if frame < 0 { break }
            period = Int(predecessor[frame * width + period])
        }
        return path.reversed()
    }

    private static func alternatePulses(_ path: [Int], rate: Double) -> [[Int]] {
        let pairs = zip(path, path.dropFirst())
        if pairs.allSatisfy({ Double($1 - $0) >= 0.58 * rate }) {
            var faster = [path[0]]
            for (a, b) in pairs {
                faster.append((a + b) / 2)
                faster.append(b)
            }
            return [faster]
        }
        if pairs.allSatisfy({ Double($1 - $0) <= 0.545 * rate }) {
            return [0, 1].map { offset in
                stride(from: offset, to: path.count, by: 2).map { path[$0] }
            }
        }
        return []
    }

    private static func accents(_ attacks: [Double]) -> (phase: Int, contrast: Double) {
        // Compare attacks within each group of four, before level normalization.
        // Median relative strength discounts one-off fills and missed accents.
        var groups = [[Double]](repeating: [], count: 4)
        for start in stride(from: 0, through: attacks.count - 4, by: 4) {
            guard let peak = attacks[start..<(start + 4)].max(), peak > 0 else { continue }
            for phase in 0..<4 { groups[phase].append(attacks[start + phase] / peak) }
        }
        let votes = groups.map { $0.isEmpty ? 0 : $0.sorted()[$0.count / 2] }
        let ranked = votes.sorted()
        let phase = votes.firstIndex { $0 >= ranked[3] * 0.95 } ?? 0
        // Favor one distinct downbeat with three supported weaker quarters,
        // not alternating strong/weak pulses or an isolated hit every bar.
        let prominence = ranked[3] - ranked[2]
        let spread = ranked[2] - ranked[0]
        let contrast = ranked[0] < 0.25 ? 0 : max(0, prominence - spread)
        return (phase, contrast)
    }
}
