import Foundation

/// Commit before acknowledging LOOM, but only publish a history row on the
/// trailing edge. A crash during the quiet period leaves one readable .loom
/// document. Once published, a version is never replaced by later edits.
public struct SoundDebounce {
    private struct Pending {
        let version: Sketch, deadline: TimeInterval
    }
    private var pending = [Pending]()
    public init() {}
    public var nextDeadline: TimeInterval? { pending.map(\.deadline).min() }

    public mutating func stage(_ edit: Sketch, in library: Library,
                               at now: TimeInterval = ProcessInfo.processInfo.systemUptime) throws {
        guard let sound = edit.backup else { throw SketchError.invalid }
        let index = pending.firstIndex {
            let previous = $0.version
            return $0.deadline > now && previous.backup == sound && previous.name == edit.name &&
                previous.project[16] == edit.project[16]
        }
        let id = index.map { pending[$0].version.id } ?? edit.id
        let version = Sketch(id: id, captured: edit.captured, tempo: 0, name: edit.name, favorite: false,
                             project: edit.project, checksum: edit.checksum, type: .preset, automatic: false, backup: sound)
        try library.save(version)
        if let index { pending.remove(at: index) }
        pending.append(Pending(version: version, deadline: now + 4))
    }

    public mutating func ready(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [Sketch] {
        let ready = pending.filter { $0.deadline <= now }.map(\.version)
        pending.removeAll { $0.deadline <= now }
        return ready
    }
}
