import Foundation
import Observation

/// One foreground preview, independent of LOOM's sequenced voices. Keep only the
/// latest trim while the finger is moving, without waiting for it to lift.
@MainActor @Observable public final class Listening {
    public private(set) var note: Int?
    public private(set) var sampleID: UUID?
    /// A row owns only its own preview. An older finger lifting must not stop a newer request.
    public private(set) var holdID: UUID?
    public var message: String?
    public var position: (() -> Double?)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var lastStart: ContinuousClock.Instant?
    public var rendering: Bool { task != nil }

    public init() {}

    /// Reserve the row during a device read so lifting before the reply
    /// invalidates it just like lifting during an off-thread render.
    public func beginHold(_ owner: UUID, message: String) {
        stop()
        holdID = owner
        self.message = message
    }

    public func request(note: Int, sampleID: UUID? = nil, holdID: UUID? = nil, moving: Bool, render: @escaping @Sendable () throws -> Data,
                        ready: @escaping @MainActor (Result<Data, Error>) -> Void) {
        task?.cancel()
        self.note = note
        self.sampleID = sampleID
        self.holdID = holdID
        message = nil
        let deadline = moving ? lastStart?.advanced(by: .milliseconds(75)) : nil
        task = Task { [weak self] in
            if let deadline { try? await Task.sleep(until: deadline, clock: .continuous) }
            guard !Task.isCancelled else { return }
            self?.lastStart = .now
            let worker = Task.detached(priority: .userInitiated) { try render() }
            let result = await withTaskCancellationHandler {
                await worker.result
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            self.task = nil
            ready(result)
        }
    }

    public func fail(_ message: String) {
        let failedSample = sampleID, failedHold = holdID
        stop()
        sampleID = failedSample
        holdID = failedHold
        self.message = message
    }

    public func stop() {
        task?.cancel()
        task = nil
        note = nil
        sampleID = nil
        holdID = nil
        position = nil
        lastStart = nil
        message = nil
    }
}
