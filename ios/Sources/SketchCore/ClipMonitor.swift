import Foundation
import Observation

/// Only choose a buffer when opening the audio session. A running recorder
/// and its backing share the same I/O clock, even if the monitor is muted.
package enum ClipMicUse {
    case sample, calibration, take, monitor, monitorRetry

    package static let normalBuffer = 0.006

    /// Returns whether the shorter preference needs restoring at teardown.
    /// The actual duration is up to iOS; timing must use the active route.
    package func requestBuffer(audible: Bool, sampleRate: Double,
                               set: (Double) throws -> Void) -> Bool {
        if audible, self == .monitor || self == .take, (44_100...96_000).contains(sampleRate) {
            do {
                try set(128 / sampleRate)
                return true
            } catch { /* Keep the normal path available on unsupported routes. */ }
        }
        try? set(Self.normalBuffer)
        return false
    }
}

/// A read-only mirror of the instrument. PREPARE, not the result of a phone
/// library lookup, confirms that an assignment was actually saved on LOOM.
@MainActor @Observable public final class ClipMonitor {
    public struct Slot {
        public private(set) var sound: ClipCommand?
        public private(set) var preview: ClipPreview?
        public private(set) var missing = false
        public var range: Range<Int>? {
            guard let sound, let preview else { return nil }
            return sound.trim(frames: preview.centiseconds, rate: 100)
        }

        fileprivate mutating func update(_ command: ClipCommand, preview: ClipPreview?) {
            if command.takeID != sound?.takeID { self = Slot() }
            sound = command
            if let preview { self.preview = preview; missing = false }
        }

        fileprivate mutating func describe(_ preview: ClipPreview?) {
            self.preview = preview
            missing = preview == nil
        }
    }

    public struct Meter {
        public private(set) var seconds = 0.0
        public private(set) var decibels = -60.0
        public private(set) var peaks = [UInt8](repeating: 0, count: 240)
        public init() {}

        /// The live envelope is a fixed 60-second ruler (four peaks per second).
        /// Keep the meter in dBFS, independent of the normalized saved waveform.
        public mutating func sample(seconds: Double, decibels: Double) {
            guard seconds.isFinite, decibels.isFinite else { return }
            self.seconds = min(60, max(0, seconds))
            self.decibels = min(0, max(-60, decibels))
            let index = min(peaks.count - 1, Int(self.seconds * 4))
            peaks[index] = max(peaks[index], UInt8((self.decibels + 60) * 127 / 60))
        }
    }

    public init() {}
    public var connected = false
    public var usbOutput = false
    public var message: String?
    public private(set) var selected = 0
    public private(set) var lanes = Array(repeating: Slot(), count: ClipCommand.laneCount)
    public private(set) var capturing: Int?
    public private(set) var captureMode: ClipCommand.Op?
    public var pass = 0
    public var groups: [Int: ClipGroup] = [:]
    public private(set) var effects: [Int: ClipThrow] = [:]
    /// Numbered by the family of the audio being played, not the current kit assignment.
    public private(set) var playingTakes: [Int: Int] = [:]

    public func showPlayingTake(_ number: Int?, in lane: Int) {
        guard playingTakes[lane] != number else { return }
        playingTakes[lane] = number
    }

    public func clearPlayingTakes() { playingTakes.removeAll() }
    package private(set) var transportRunning = false
    package var calibration: ClipCalibration?
    package var calibrationMismatch = false
    package private(set) var limitedLanes: Set<Int> = []

    package func reportTiming(lane: Int, limited: Bool) {
        guard limitedLanes.contains(lane) != limited else { return }
        if limited { limitedLanes.insert(lane) } else { limitedLanes.remove(lane) }
    }

    package func clearTiming() { limitedLanes.removeAll() }

    package var calibrationLiveDB: Double?
    package var calibrationReport: ClipCalibration.Report?
    package var calibrationNote: String?
    package var calibrating = false
    public var vocalMonitorEnabled = false
    public var vocalMonitorLevel = 0.35
    public var vocalMonitorError: String?
    public private(set) var vocalMonitorDB: Double?
    public private(set) var receivedMicSignal = false
    nonisolated public static let micFloor = -90.0

    // AVAudioPCMBuffer exposes one pointer per channel, with a shared stride
    // for interleaved samples. Read the original samples without copying them.
    nonisolated public static func inputPeak(_ channels: UnsafePointer<UnsafeMutablePointer<Float>>,
                                            count: Int, frames: Int, stride: Int) -> Float {
        var peak: Float = 0
        for channel in 0..<count {
            let data = channels[channel]
            for frame in 0..<frames {
                let value = abs(data[frame * stride])
                if value.isFinite { peak = max(peak, value) }
            }
        }
        return peak
    }

    // A sound check has the same route requirements as a take, but no recorder.
    // Keep unity as the ceiling; this gain never goes to the recording branch.
    public var vocalMonitorGain: Float? {
        guard connected, usbOutput, vocalMonitorEnabled, vocalMonitorLevel.isFinite,
              vocalMonitorLevel > 0 else { return nil }
        return Float(min(1, vocalMonitorLevel))
    }

    public func monitorPeak(_ peak: Float) {
        guard vocalMonitorGain != nil, peak.isFinite else { return }
        if peak > 0, !receivedMicSignal { receivedMicSignal = true }
        vocalMonitorDB = peak > 0 ? max(Self.micFloor, 20 * log10(min(1, Double(peak)))) : Self.micFloor
    }

    public func resetVocalMonitor(muted: Bool = false, error: String? = nil) {
        vocalMonitorDB = nil
        receivedMicSignal = false
        vocalMonitorError = error
        if !muted { vocalMonitorEnabled = false }
    }

    public var meter: Meter?
    public var playbackPosition: ((Int) -> Double?)?

    public func receive(_ command: ClipCommand, cached: ClipPreview? = nil) {
        if command.op == .transport {
            if !transportRunning { clearTiming() }
            transportRunning = true
        }
        if command.op == .stop && command.lane == 0 { transportRunning = false }
        switch command.op {
        case .record, .armLoop, .armPunch:
            captureMode = command.op
            pass = 0
            capturing = command.lane
            meter = nil
            fallthrough
        case .info, .previous, .next:
            selected = command.lane
            message = nil
        case .prepare, .mix: break
        case .effect:
            effects[command.lane] = command.argument == 0 ? nil : ClipThrow(rawValue: command.argument)
            return
        case .stop, .mark, .laneStop, .trigger, .cancel, .finish, .groups, .pick, .switchTake, .takeLock, .takeStart,
             .seek, .preview, .pause, .resume, .transport, .tempo, .removeTake: return
        }
        lanes[command.lane].update(command, preview: cached)
    }

    public func describe(id: Int, preview: ClipPreview?) {
        guard id != 0 else { return }
        for index in lanes.indices where lanes[index].sound?.takeID == id {
            lanes[index].describe(preview)
        }
    }

    public func endCapture() {
        meter = nil
        capturing = nil
        captureMode = nil
        pass = 0
    }

    public func disconnect() {
        transportRunning = false
        clearTiming()
        calibration = nil
        calibrationMismatch = false
        calibrationLiveDB = nil
        calibrationReport = nil
        calibrationNote = nil
        calibrating = false
        resetVocalMonitor()
        endCapture()
        groups.removeAll()
        effects.removeAll()
        clearPlayingTakes()
        playbackPosition = nil
        lanes = Array(repeating: Slot(), count: ClipCommand.laneCount)
        selected = 0
        connected = false
        usbOutput = false
        message = nil
    }
}
