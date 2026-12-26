import Foundation

struct PresetTarget: Hashable {
    let generation: Int
    let track: UInt8
    let engine: UInt8

    var wire: [UInt8] { Frame.encode(generation) + [track, engine] }
}

public enum SoundStep: Int { case previous = -1, next = 1 }

struct PresetTrail {
    private(set) var entries: [Sketch] = []
    private var cursor = 0
    private static let limit = 12

    func sound(_ step: SoundStep) -> Sketch? {
        let index = cursor + step.rawValue
        return entries.indices.contains(index) ? entries[index] : nil
    }

    mutating func applied(before: Sketch, after: Sketch, step: SoundStep?) {
        if entries.isEmpty { entries = [before] }
        // Preserve knob edits made since this sound was last auditioned.
        entries[cursor] = before
        if let step, sound(step) != nil {
            cursor += step.rawValue
            entries[cursor] = after
        } else if before.project != after.project {
            entries.removeSubrange((cursor + 1)..<entries.count)
            entries.append(after)
            if entries.count > Self.limit { entries.removeFirst() }
            cursor = entries.count - 1
        }
    }
}
