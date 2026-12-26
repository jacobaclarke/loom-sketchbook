/// CLIPS undo held by Sketchbook (firmware app/clips.c, CL_ROWS).
///
/// The FM-1 mirrors each lane's CLIPS row here (by lane index) and keeps only a
/// hash. At an undo point it asks Sketchbook to copy the mirror. At undo or redo
/// it asks for that copy back, and the device's current rows become the copy
/// for the next swap. Rows are opaque: three key bytes, then 64 values packed
/// in 7-bit groups. The FM-1's keys, screen and undo button stay on the device.
public struct ClipRows: Sendable {
    public static let op: UInt8 = 31
    enum Sub: UInt8 { case row = 0, save, swap, back, done, none }
    static let rowBytes = 3 + 74
    static let laneCount = 96  // firmware NLANE
    private static let prefix: [UInt8] = [0xf0, 0x7d, 0x4c, 0x43, 1, op]

    private var mirror = [[UInt8]?](repeating: nil, count: laneCount)
    private var snapshot = [[UInt8]?](repeating: nil, count: laneCount)
    private var generation: UInt8?

    public init() {}

    /// Whether a complete frame belongs to this protocol.
    public static func matches(_ frame: [UInt8]) -> Bool {
        frame.count >= 9 && frame.starts(with: prefix) && frame.last == 0xf7
    }

    /// Takes one FM-1 frame. Returns the frames to send back, in order.
    public mutating func receive(_ frame: [UInt8]) -> [[UInt8]] {
        guard Self.matches(frame), frame.dropFirst().dropLast().allSatisfy({ $0 < 128 }),
              let sub = Sub(rawValue: frame[6]) else { return [] }
        switch sub {
        case .row:
            let lane = Int(frame[7])
            guard lane < Self.laneCount else { return [] }
            if frame.count == 9 { mirror[lane] = nil }
            else if frame.count == 9 + Self.rowBytes { mirror[lane] = Array(frame[8..<(8 + Self.rowBytes)]) }
            return []
        case .save:
            guard frame.count == 9 else { return [] }
            snapshot = mirror
            generation = frame[7]
            return []
        case .swap:
            guard frame.count == 9 else { return [] }
            let gen = frame[7]
            guard gen == generation else { return [Self.prefix + [Sub.none.rawValue, gen, 0xf7]] }
            var out = [Self.prefix + [Sub.back.rawValue, gen, 0xf7]]
            for (lane, row) in snapshot.enumerated() {
                if let row { out.append(Self.prefix + [Sub.row.rawValue, gen, UInt8(lane)] + row + [0xf7]) }
            }
            out.append(Self.prefix + [Sub.done.rawValue, gen, 0xf7])
            swap(&mirror, &snapshot)  // the device's rows become the redo copy
            return out
        case .back, .done, .none:
            return []
        }
    }

    /// A new link: the FM-1 sends every row again and refuses an old swap.
    public mutating func reset() { self = ClipRows() }
}
