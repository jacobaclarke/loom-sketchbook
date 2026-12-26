#if os(iOS)
import AVFAudio
import Foundation
import SketchCore

/// One short acoustic loopback. Never open a monitor tap or use the FM-1's
/// digital return: neither measures the path from the headphones to the mic.
@MainActor final class ClipSoundCheck {
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).caf")
    private var recorder: AVAudioRecorder?
    private var engine: ClipVoices?
    private(set) var route: ClipCalibration.Route?

    // Synchronous so a panel REC can claim the session immediately, even
    // while a sleep or the analysis of an earlier run is being cancelled.
    func stop() {
        engine?.stop()
        engine = nil
        recorder?.stop()
        recorder = nil
        try? FileManager.default.removeItem(at: file)
    }

    func run(on route: ClipCalibration.Route, monitor: ClipMonitor,
             valid: () -> Bool) async throws -> ClipCalibration.Report? {
        self.route = route
        guard let first = try await capture(on: route, monitor: monitor, valid: valid, confirming: nil) else {
            return nil
        }
        guard case .confirm(let candidate) = first.outcome else { return first }
        // Repeat automatically, but never restart the mic after a panel REC,
        // cancellation or a route change during off-main analysis.
        try Task.checkCancellation()
        guard valid() else { throw SketchError.interrupted }
        monitor.calibrationNote = "\(first.heard) of \(ClipCalibration.count) pairs in range. Checking again. Keep the earpiece still."
        return try await capture(on: route, monitor: monitor, valid: valid, confirming: candidate)
    }

    private func capture(on route: ClipCalibration.Route, monitor: ClipMonitor, valid: () -> Bool,
                         confirming: ClipCalibration.Confirmation?) async throws -> ClipCalibration.Report? {
        defer { stop() }
        let engine = try ClipVoices(fx: nil, playing: { _, _ in }, idle: {})
        self.engine = engine
        try engine.resume()
        let mic = try AVAudioRecorder(url: file, settings: ClipPCM.recordingSettings)
        recorder = mic
        mic.isMeteringEnabled = true
        guard valid(), mic.record(forDuration: 5) else { throw SketchError.interrupted }
        // Meter the very same recorder, not the USB return or a live monitor.
        // Sampling this independently keeps the UI out of the timing calculation.
        let meter = Task { @MainActor in
            while !Task.isCancelled && mic.isRecording {
                mic.updateMeters()
                monitor.calibrationLiveDB = max(ClipMonitor.micFloor, Double(mic.peakPower(forChannel: 0)))
                try await Task.sleep(for: .milliseconds(60))
            }
        }
        defer { meter.cancel() }
        var cursors: [Int] = []
        // One scheduled buffer per pair. Never time the intra-pair spacing
        // with Task.sleep. Leave separate capture windows between launches.
        let probes = confirming == nil ? ClipCalibration.probes : ClipCalibration.confirmationProbes
        for (index, probe) in probes.enumerated() {
            let length = AVAudioFrameCount(probe.count)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: ClipPCM.pair, frameCapacity: length),
                  let data = buffer.floatChannelData else { throw SketchError.invalid }
            buffer.frameLength = length
            probe.withUnsafeBufferPointer { samples in
                for c in 0..<2 { data[c].update(from: samples.baseAddress!, count: samples.count) }
            }
            try await Task.sleep(for: .milliseconds(350 + 13 * index))
            guard valid() else { throw SketchError.interrupted }
            cursors.append(try engine.playCalibrationClick(buffer, recording: mic))
        }
        try await Task.sleep(for: .milliseconds(380))
        guard valid(), mic.isRecording else { throw SketchError.interrupted }
        let estimated = engine.estimatedRoundTrip
        mic.stop()
        recorder = nil
        let audio = try ClipPCM.read(file)
        guard let channel = audio.floatChannelData?[0] else { throw SketchError.invalid }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(audio.frameLength)))
        stop()
        return await Task.detached(priority: .userInitiated) {
            ClipCalibration.measure(samples: samples, cursors: cursors, estimated: estimated, route: route,
                                    confirming: confirming)
        }.value
    }
}
#endif
