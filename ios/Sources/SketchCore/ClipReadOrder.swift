import Foundation

/// One bounded decode at a time. Reconsider the priority between *members*,
/// not just between kits: no backlog of alternate takes can block a new hit.
package struct ClipReadOrder {
    package struct Read: Sendable {
        fileprivate let generation: Int
        package let command: ClipCommand
        package let alternate: Int?
        package let remaining: Int
    }

    private var serial = 0
    private var selections: [Int: Read] = [:]
    private var extras: [Read] = []
    private var generations: [Int: Int] = [:]

    package init() {}

    package func current(_ read: Read) -> Bool { generations[read.command.lane] == read.generation }

    package mutating func invalidate(_ lane: Int) {
        generations[lane] = nil
        selections[lane] = nil
        extras.removeAll { $0.command.lane == lane }
    }

    package mutating func select(_ command: ClipCommand, budget: Int) {
        let lane = command.lane
        invalidate(lane)
        serial += 1
        generations[lane] = serial
        selections[lane] = Read(generation: serial, command: command, alternate: nil, remaining: budget)
    }

    package mutating func preload(_ group: ClipGroup?, after read: Read, selected: Int, frames: Int) {
        guard current(read), let group, frames < read.remaining else { return }
        let base = read.command.takeID
        let ids = [base] + group.ids.filter { $0 != base }
        for id in ids where id != selected {
            extras.append(Read(generation: read.generation, command: read.command,
                               alternate: id, remaining: read.remaining))
        }
    }

    package mutating func next(used: (Int) -> Int) -> Read? {
        if let first = selections.values.min(by: { $0.generation < $1.generation }) {
            return selections.removeValue(forKey: first.command.lane)
        }
        while !extras.isEmpty {
            let read = extras.removeFirst()
            let left = read.remaining - used(read.command.lane)
            if left > 0 {
                return Read(generation: read.generation, command: read.command, alternate: read.alternate, remaining: left)
            }
        }
        return nil
    }
}
