import Foundation

/// Moves the unslotted working project into a numbered slot using only the
/// verified project transactions: name or copy, open, back up & unload, load.
/// Each step is chosen from a fresh LOOM readout, never from stale state.
public struct SlotSave: Equatable {
    public enum Step: Equatable {
        /// Give the working project a song ID; the receipt is its phone copy.
        case name
        /// The working project already has an ID; capture a fresh phone copy.
        case copy
        case open(Int), unload(Int), install(Int)
        /// LOOM is playing, recording or busy. Check again on the next readout.
        case wait
        case done
        case stopped(String)
    }

    private enum Stage: Equatable { case copying, clearing(opened: Bool), installing, installed }

    public let slot: Int
    /// The song saved in the destination when the move started, if any.
    public let replacing: Int?
    public private(set) var song: Int?
    private var stage = Stage.copying

    public init?(slot: Int, slots: FollowProjectSlots) {
        guard slots.supportsLibrary, slots.active == nil, FollowProjectSlots.numbers.contains(slot) else { return nil }
        self.slot = slot
        replacing = slots.isSaved(slot) ? slots.savedSong(in: slot) ?? 0 : nil
        song = slots.loadedSong
    }

    public var replaces: Bool { replacing != nil }

    public func next(_ slots: FollowProjectSlots) -> Step {
        if slots.block != nil, stage != .installed { return .wait }
        switch stage {
        case .copying:
            guard slots.active == nil, song == nil || slots.loadedSong == song else {
                return .stopped("The working project changed on LOOM. Nothing was moved.")
            }
            return slots.loadedSong == nil ? .name : .copy
        case .clearing(let opened):
            if slots.active == slot {
                guard slots.isSaved(slot), replacing == 0 || slots.loadedSong == replacing else {
                    return .stopped("Project \(slot) changed on LOOM. The working project is saved on this iPhone.")
                }
                guard slots.canUnload else {
                    return .stopped(slots.protectsSamples
                        ? "Project \(slot) protects samples that aren’t in its phone copy. The working project is saved on this iPhone."
                        : "Project \(slot) couldn’t be unloaded. The working project is saved on this iPhone.")
                }
                return .unload(slot)
            }
            if !slots.isSaved(slot) { return slots.active == nil ? .install(slot) : moved(slots) }
            guard !opened, slots.active == nil, slots.loadedSong == song else { return moved(slots) }
            return .open(slot)
        case .installing:
            guard slots.active == nil, !slots.isSaved(slot) else { return moved(slots) }
            return .install(slot)
        case .installed:
            return slots.active == slot && slots.loadedSong == song ? .done
                : .stopped("Check Project \(slot) on LOOM. The working project is saved on this iPhone.")
        }
    }

    private func moved(_ slots: FollowProjectSlots) -> Step {
        .stopped("LOOM changed during the move. The working project is saved on this iPhone.")
    }

    /// The phone copy is stored and tagged with `song`.
    public mutating func copied(song: Int, slots: FollowProjectSlots) {
        guard stage == .copying else { return }
        self.song = song
        stage = slots.isSaved(slot) ? .clearing(opened: false) : .installing
    }

    public mutating func opened() {
        if case .clearing = stage { stage = .clearing(opened: true) }
    }

    public mutating func unloaded() {
        if case .clearing = stage { stage = .installing }
    }

    public mutating func installed() {
        if stage == .installing { stage = .installed }
    }
}
