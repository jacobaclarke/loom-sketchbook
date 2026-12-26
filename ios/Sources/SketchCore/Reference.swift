import Foundation

/// A 4/4 map in source audio frames. The song never changes speed. Keep the
/// unedited beats so successive corrections don't accumulate rounding errors.
public struct ReferenceGrid: Sendable {
    public let rate: Double
    public let length: Int64
    public let automatic: Bool
    private let original: [Double]
    public private(set) var marks: [Int: Double] = [:]
    public private(set) var beats: [Int64] = []
    public var duration: Double { Double(length) / rate }
    public var bars: Int { (beats.count - 2) / 4 + 1 }

    public init?(rate: Double, length: Int64, detected: [Double], fallbackBPM: Double = 120) {
        guard (8000...192000).contains(rate), Double(length) >= rate, Double(length) <= rate * 1200,
              (40...240).contains(fallbackBPM) else { return nil }
        self.rate = rate
        self.length = length
        var times = detected
        automatic = times.count >= 2 && times[0] >= 0 && times.last! <= Double(length) / rate &&
            zip(times, times.dropFirst()).allSatisfy { (0.15...2).contains($1 - $0) }
        if !automatic { times = [0, 60 / fallbackBPM] }
        let step = times.last! - times[times.count - 2]
        // Spare beats let an earlier downbeat reveal more of the recording.
        while times.count <= 4096 { times.append(times.last! + step) }
        original = Array(times.prefix(4097))
        guard rebuild() else { return nil }
    }

    public func seconds(bar: Int) -> Double { Double(beats[(bar - 1) * 4]) / rate }
    public func bpm(bar: Int) -> Double {
        let i = (bar - 1) * 4
        return 60 * rate / Double(beats[i + 1] - beats[i])
    }

    /// Pin bar starts, preserving the relative durations of the detected beats
    /// between pins. Outside the marked span, translate rather than stretch.
    @discardableResult public mutating func mark(bar: Int, seconds: Double) -> Bool {
        guard (1...bars).contains(bar), seconds >= 0, seconds < duration else { return false }
        let saved = marks
        marks[bar] = seconds
        // A lone later mark adjusts the interval back to the original first beat.
        if bar != 1, marks[1] == nil { marks[1] = original[0] }
        guard rebuild() else { marks = saved; return false }
        return true
    }

    public mutating func reset() { marks = [:]; _ = rebuild() }

    private mutating func rebuild() -> Bool {
        let anchors = marks.keys.sorted().map { (original[($0 - 1) * 4], marks[$0]!) }
        var next = [Int64]()
        var left = 0
        for t in original {
            var time = t
            if !anchors.isEmpty {
                while left + 1 < anchors.count && t >= anchors[left + 1].0 { left += 1 }
                let (a, x) = anchors[left]
                if left + 1 < anchors.count {
                    let (b, y) = anchors[left + 1]
                    time = x + (t - a) * ((y - x) / (b - a))
                } else { time = x + (t - a) }
            }
            let frame = Int64((time * rate).rounded())
            if let last = next.last, !(0.15...2).contains(Double(frame - last) / rate) { return false }
            next.append(frame)
            if frame >= length { break }
        }
        guard next.count >= 2, next.last! >= length, next[0] < length,
              (marks.keys.max() ?? 1) <= (next.count - 2) / 4 + 1 else { return false }
        beats = next
        return true
    }

    public func position(frame: Int64) -> (bar: Int, sixteenth: Int) {
        var low = 0, high = beats.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if beats[mid] <= frame { low = mid } else { high = mid }
        }
        let fraction = (frame - beats[low]) * 4 / (beats[low + 1] - beats[low])
        return (low / 4 + 1, low % 4 * 4 + min(3, max(0, Int(fraction))))
    }
}

/// Panel bar numbers are 1-based and both ends of a loop are inclusive.
public struct ReferenceRegion: Equatable, Sendable {
    public let total: Int
    public private(set) var bar = 1
    public private(set) var first = 1
    public private(set) var last: Int
    public private(set) var looping = false
    public init(total: Int) {
        self.total = min(1024, max(1, total))
        last = min(4, self.total)
    }
    public mutating func seek(_ target: Int) {
        bar = min(total, max(1, target))
        if !(first...last).contains(bar) { looping = false }
    }
    public mutating func setLoop(_ on: Bool) {
        looping = on
        if on && !(first...last).contains(bar) { bar = first }
    }
    public mutating func start(_ target: Int) {
        first = min(total, max(1, target))
        last = max(first, last)
        setLoop(looping)
    }
    public mutating func end(_ target: Int) {
        last = min(total, max(1, target))
        first = min(first, last)
        setLoop(looping)
    }
    public func resized(_ count: Int) -> Self {
        var result = Self(total: count)
        result.start(first); result.end(last); result.seek(bar); result.setLoop(looping)
        return result
    }
}

public enum ReferenceRemote: Equatable, Sendable {
    case play, retry, seek(Int), start(Int), end(Int), toggle, loop(Bool), ready, captureAck(UInt8)
    public static let header: [UInt8] = [0xf0, 0x7d, 0x4c, 0x52, 1]
    public static let unload = header + [0, 0xf7]
    public init?(_ bytes: [UInt8]) {
        guard bytes.count == 8, bytes.starts(with: Self.header), bytes[7] == 0xf7, bytes[6] < 128 else { return nil }
        let delta = Int(bytes[6]) - 64
        switch bytes[5] {
        case 2 where delta == 0: self = .play
        case 3 where delta == 0: self = .retry
        case 4: self = .seek(delta)
        case 5: self = .start(delta)
        case 6: self = .end(delta)
        case 7 where delta == 0: self = .toggle
        case 8 where bytes[6] <= 1: self = .loop(bytes[6] == 1)
        case 9 where delta == 0: self = .ready
        case 11 where bytes[6] != 0: self = .captureAck(bytes[6])
        default: return nil
        }
    }
    public static func status(_ region: ReferenceRegion, playing: Bool, sixteenth: Int) -> [UInt8] {
        let flags: UInt8 = (playing ? 1 : 0) | (region.looping ? 2 : 0)
        var bytes = header + [1, flags]
        for value in [region.total, region.bar, region.first, region.last] {
            bytes += [UInt8(value & 127), UInt8(value >> 7)]
        }
        return bytes + [UInt8(sixteenth & 15), 0xf7]
    }
}

/// The audio queue and MIDI clock share this exact sequence of source ranges.
/// Every clock deadline is relative to the original start, not the last wakeup.
public struct ReferenceRun: Sendable {
    public let grid: ReferenceGrid
    public let initial: Range<Int64>
    public let repeated: Range<Int64>?
    private let region: ReferenceRegion
    private var tick: Int
    private var offset: Int64
    public init(grid: ReferenceGrid, region: ReferenceRegion) {
        precondition(grid.bars == region.total)
        self.grid = grid; self.region = region
        let begin = grid.beats[(region.bar - 1) * 4]
        let end = region.looping && region.last < grid.bars ? grid.beats[region.last * 4] : grid.length
        initial = begin..<end
        repeated = region.looping ? grid.beats[(region.first - 1) * 4]..<end : nil
        tick = (region.bar - 1) * 96
        offset = -begin
    }
    public func sourceFrame(elapsed: Int64) -> Int64? {
        let frame = initial.lowerBound + max(0, elapsed)
        if frame < initial.upperBound { return frame }
        guard let repeated else { return nil }
        return repeated.lowerBound + (frame - initial.upperBound) % Int64(repeated.count)
    }
    public mutating func nextClock() -> (frame: Int64, messages: [[UInt8]])? {
        var frame = tickFrame()
        if frame >= initial.upperBound {
            guard let repeated else { return nil }
            tick = (region.first - 1) * 96
            offset += Int64(repeated.count)
            frame = repeated.lowerBound
        }
        var messages: [[UInt8]] = []
        if frame + offset == 0 || frame == repeated?.lowerBound {
            let spp = tick / 6
            messages = [[0xfc], [0xf2, UInt8(spp & 127), UInt8(spp >> 7)], [0xfb]]
        }
        tick += 1
        messages.append([0xf8])
        return (frame + offset, messages)
    }
    private func tickFrame() -> Int64 {
        let i = tick / 24
        guard i + 1 < grid.beats.count else { return grid.length }
        return grid.beats[i] + (grid.beats[i + 1] - grid.beats[i]) * Int64(tick % 24) / 24
    }
}
