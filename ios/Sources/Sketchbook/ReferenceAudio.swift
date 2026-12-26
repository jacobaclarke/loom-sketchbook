#if os(iOS)
import AVFAudio
import CoreMIDI
import Foundation
import SketchCore

/// Copy once while the Files grant is live. Analysis only retains the 100 Hz
/// envelope, not a second in-memory PCM copy of the whole song.
struct ReferenceFile: Sendable {
    let url: URL
    let title: String
    let grid: ReferenceGrid
    let peaks: [Float]
    let recorded: Bool

    static func load(_ source: URL, recording: Bool = false) throws -> Self {
        let grant = !recording && source.startAccessingSecurityScopedResource()
        defer { if grant { source.stopAccessingSecurityScopedResource() } }
        // A capture is already a private temporary file. Take ownership instead
        // of doubling the space needed for a 20-minute stereo recording.
        let url = recording ? source : FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(source.pathExtension)
        do {
            if !recording { try FileManager.default.copyItem(at: source, to: url) }
            let file = try AVAudioFile(forReading: url)
            let format = file.processingFormat
            let rate = format.sampleRate
            guard (1...2).contains(format.channelCount), (8000...192000).contains(rate),
                  (1...1200).contains(Double(file.length) / rate),
                  let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16384) else { throw SketchError.interrupted }
            var onsets = ReferenceOnsets(sampleRate: rate)
            var length: Int64 = 0
            while length < file.length {
                try Task.checkCancellation()
                try file.read(into: pcm, frameCount: AVAudioFrameCount(min(file.length - length, Int64(pcm.frameCapacity))))
                guard pcm.frameLength > 0, let channels = pcm.floatChannelData else { break }
                let n = Int(pcm.frameLength)
                onsets.append(left: .init(start: channels[0], count: n),
                              right: format.channelCount == 2 ? .init(start: channels[1], count: n) : nil)
                length += Int64(n)
            }
            let beats = ReferenceDetector.beats(onsets: onsets.values, framesPerSecond: onsets.framesPerSecond)
            guard let grid = ReferenceGrid(rate: rate, length: length, detected: beats) else { throw SketchError.interrupted }
            let width = max(1, onsets.values.count / 240)
            let peaks = stride(from: 0, to: onsets.values.count, by: width).map { i in
                onsets.values[i..<min(i + width, onsets.values.count)].max() ?? 0
            }
            try Task.checkCancellation()
            return Self(url: url, title: recording ? "iPhone recording" : source.deletingPathExtension().lastPathComponent,
                        grid: grid, peaks: peaks, recorded: recording)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}

/// Short horizon of time-stamped CoreMIDI packets. The serial queue owns the
/// cursor; synchronously drain it before a seek so old clocks can't follow Stop.
final class ReferenceClock {
    let port: MIDIPortRef
    let destination: MIDIEndpointRef
    private let queue = DispatchQueue(label: "LOOM reference clock", qos: .userInteractive)
    private var timer: DispatchSourceTimer?

    init(port: MIDIPortRef, destination: MIDIEndpointRef) {
        self.port = port; self.destination = destination
    }

    func start(_ run: ReferenceRun, origin: UInt64, failed: @escaping () -> Void) {
        var cursor = run
        var event = cursor.nextClock()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        self.timer = timer
        timer.schedule(deadline: .now(), repeating: .milliseconds(6), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = mach_absolute_time()
            let until = now + AVAudioTime.hostTime(forSeconds: 0.035)
            while let next = event {
                let deadline = origin + AVAudioTime.hostTime(forSeconds: Double(next.frame) / run.grid.rate)
                if deadline > until { break }
                // Don't dump a backlog of pulses after a stall or suspension.
                if now > deadline + AVAudioTime.hostTime(forSeconds: 0.025) || !self.send(next.messages, at: deadline) {
                    self.timer?.cancel()
                    failed()
                    return
                }
                event = cursor.nextClock()
            }
            if event == nil, until >= origin + AVAudioTime.hostTime(forSeconds: Double(run.initial.count) / run.grid.rate) {
                _ = self.send([[0xfc]], at: origin + AVAudioTime.hostTime(forSeconds: Double(run.initial.count) / run.grid.rate))
                self.timer?.cancel()
            }
        }
        timer.resume()
    }

    private func send(_ messages: [[UInt8]], at time: UInt64) -> Bool {
        let list = MIDIPacketList.Builder(byteSize: 512)
        for message in messages {
            guard list.append(timestamp: time, data: message) != nil else { return false }
        }
        return list.withUnsafePointer { MIDISend(port, destination, $0) } == noErr
    }

    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            MIDIFlushOutput(destination)
            _ = send([[0xfc]], at: 0)
        }
    }
}

@MainActor final class ReferencePlayback {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let file: AVAudioFile
    private let run: ReferenceRun?
    private let clock: ReferenceClock?
    private let initial: Range<Int64>
    private let rate: Double
    private var origin: UInt64 = 0
    private var stopped = false

    init(song: ReferenceFile, run: ReferenceRun?, preview: Double, clock: ReferenceClock?) throws {
        self.file = try AVAudioFile(forReading: song.url)
        self.clock = clock; self.run = run
        rate = song.grid.rate
        initial = run?.initial ?? min(song.grid.length - 1, Int64(preview * song.grid.rate))..<song.grid.length
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
    }

    func start(failed: @escaping () -> Void) throws {
        try engine.start()
        enqueue(initial)
        if let repeated = run?.repeated {
            // Always queue across the next seam; completion is for refilling,
            // never for triggering the next pass or timing a MIDI event.
            enqueue(repeated); enqueue(repeated)
        }
        let start = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.075)
        origin = start + AVAudioTime.hostTime(forSeconds: engine.outputNode.presentationLatency)
        player.play(at: AVAudioTime(hostTime: start))
        if let run { clock?.start(run, origin: origin, failed: failed) }
    }

    private func enqueue(_ range: Range<Int64>) {
        player.scheduleSegment(file, startingFrame: range.lowerBound, frameCount: AVAudioFrameCount(range.count),
                               at: nil, completionCallbackType: .dataRendered) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.stopped, let repeated = self.run?.repeated else { return }
                self.enqueue(repeated)
            }
        }
    }

    var position: Int64? {
        guard engine.isRunning else { return nil }
        let now = mach_absolute_time()
        let elapsed = Int64(AVAudioTime.seconds(forHostTime: max(now, origin) - origin) * rate)
        if let run { return run.sourceFrame(elapsed: elapsed) }
        return elapsed < initial.count ? initial.lowerBound + elapsed : nil
    }

    func stop() {
        stopped = true
        clock?.stop()
        player.stop()
        engine.stop()
    }
}
#endif
