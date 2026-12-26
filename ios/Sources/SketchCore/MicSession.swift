import Foundation
import Observation

/// The recorder belongs to the foreground session, not to a particular List
/// row or track. A page change must not lose a take or send it to a new track.
@MainActor @Observable package final class LiveSampler {
    package enum Phase { case idle, requesting, recording, preparing, review, saving }
    package private(set) var phase: Phase = .idle
    package private(set) var draft: MicSample?
    package private(set) var savedID: UUID?
    package var message: String?
    package var meter: ClipMonitor.Meter?
    package var previewing = false
    package var trim = 0..<0
    package var capturing: Bool { phase == .requesting || phase == .recording }

    package init() {}

    package func arm() {
        guard phase == .idle else { return }
        reset()
        phase = .requesting
    }

    package func started() {
        guard phase == .requesting else { return }
        meter = ClipMonitor.Meter()
        phase = .recording
    }

    package func reset(_ reason: String? = nil) {
        phase = .idle
        meter = nil
        message = reason
        draft = nil
        trim = 0..<0
        savedID = nil
    }

    @discardableResult
    package func finish(interrupted: Bool, read: @escaping @Sendable () throws -> MicSample) -> Task<Void, Never> {
        meter = nil
        phase = .preparing
        return Task {
            do {
                let take = try await Task.detached(priority: .userInitiated, operation: read).value
                draft = take
                trim = take.frames.indices
                phase = .review
                if interrupted { message = "Recording stopped early. You can still save this part." }
            } catch {
                reset("No usable audio. Check the iPhone mic and record again.")
            }
        }
    }

    /// The full mic take lives only in memory. A second cut is always a new
    /// sample, even if an earlier cut has already been sent to the instrument.
    package func trimAgain() {
        guard phase == .idle, savedID != nil, draft != nil else { return }
        savedID = nil
        phase = .review
    }

    @discardableResult
    package func save(_ persist: @escaping (Sketch) throws -> Void) -> Task<Void, Never>? {
        guard phase == .review, let take = draft else { return nil }
        let selection = trim
        phase = .saving
        // The FM-1 sample knob wraps names at spaces. Keep the name on one line.
        let time = Calendar.current.dateComponents([.hour, .minute, .second], from: .now)
        let name = String(format: "M%02d%02d%02d", time.hour ?? 0, time.minute ?? 0, time.second ?? 0)
        return Task {
            do {
                let item = try await Task.detached(priority: .userInitiated) {
                    try take.sketch(name: name, trim: selection)
                }.value
                try persist(item)
                savedID = item.id
                message = nil
                phase = .idle
            } catch {
                message = "Couldn’t save this sample. Check iPhone storage and try again."
                phase = .review
            }
        }
    }
}
