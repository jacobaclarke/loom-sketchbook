import Foundation

/// Only the live USB path has these latencies. Keep them out of the stored
/// trim, free recording, and stopped auditions.
package enum ClipTiming {
    private static let rate = Double(ListeningPCM.rate)

    // Ignore invalid route readings during an audio-session transition.
    private static func latency(_ seconds: Double) -> Double {
        (0...0.1).contains(seconds) ? seconds : 0
    }

    /// The recorder cursor trails the mic by input latency and a delivery
    /// buffer. Project it BACK to the MIDI edge, then FORWARD to the frame
    /// containing that sound. A very recent edge can be in the next buffer;
    /// ClipPasses checks the actual file length after the recorder closes.
    package static func markFrame(cursor: Double, age: Double, inputLatency: Double, ioBuffer: Double) -> Int {
        let elapsed = (0...60).contains(age) ? age : 0
        let seconds = max(0, cursor - elapsed + latency(inputLatency) + latency(ioBuffer))
        return Int((seconds * rate).rounded())
    }

    /// The FM-1 plays USB audio from a two-block FIFO (UO_TGT in usb.c),
    /// downstream of the phone's presentation clock. The output node and the
    /// session estimate the same path; don't charge both.
    package static func outputFrames(presentation: Double, outputLatency: Double, ioBuffer: Double) -> Double {
        max(latency(presentation), latency(outputLatency) + latency(ioBuffer)) * rate + 512
    }

    /// Only advance cues have a future render time. A nil result means play
    /// immediately. Timing never changes the source position chosen by the transport.
    package static func renderTime(_ command: ClipCommand, tempo: Int?, now: Double,
                                   presentation: Double, outputLatency: Double, ioBuffer: Double,
                                   stretchLatency: Double, lane: ClipFX.Lane?, correction: Int = 0) -> Double? {
        guard command.leadMS > 0, let received = command.launchTime,
              received.isFinite, received <= now else { return nil }
        let pipeline = pipelineSeconds(command, tempo: tempo, presentation: presentation, outputLatency: outputLatency,
                                       ioBuffer: ioBuffer, stretchLatency: stretchLatency, lane: lane, correction: correction)
        let at = received + Double(command.leadMS) / 1000 - pipeline
        return at > now ? at : nil
    }

    /// Seconds of the take a launch starting now must skip to sound in time.
    /// A SEEK's position was measured when the FM-1 sent it; a missed advance
    /// cue was due at receipt plus its lead. Reading a fresh take, waking the
    /// engine or a busy decode queue otherwise leaves the whole first pass
    /// late until the next scheduled loop start. Zero for immediate hits.
    package static func catchUp(_ command: ClipCommand, tempo: Int?, now: Double,
                                presentation: Double, outputLatency: Double, ioBuffer: Double,
                                stretchLatency: Double, lane: ClipFX.Lane?, correction: Int = 0) -> Double {
        guard let received = command.launchTime, received.isFinite, received <= now else { return 0 }
        let due: Double
        if command.op == .seek { due = received }
        else if command.leadMS > 0 && (command.op == .trigger || command.op == .takeStart) {
            due = received + Double(command.leadMS) / 1000
        } else { return 0 }
        let pipeline = pipelineSeconds(command, tempo: tempo, presentation: presentation, outputLatency: outputLatency,
                                       ioBuffer: ioBuffer, stretchLatency: stretchLatency, lane: lane, correction: correction)
        let late = now + pipeline - due
        // Past a few seconds the cue itself is stale; never jump that far.
        return late > 0 && late < 4 ? late : 0
    }

    // Capture already accounted for input latency. Adjust the output
    // estimate by the residual once, then add any processing latency.
    private static func pipelineSeconds(_ command: ClipCommand, tempo: Int?, presentation: Double,
                                        outputLatency: Double, ioBuffer: Double, stretchLatency: Double,
                                        lane: ClipFX.Lane?, correction: Int) -> Double {
        let output = outputFrames(presentation: presentation, outputLatency: outputLatency, ioBuffer: ioBuffer)
        let route = max(0, output + Double(correction))
        let stretch = command.playbackRate(at: tempo) == 1 ? 0 : latency(stretchLatency)
        return stretch + (route + Double(lane?.processingFrames ?? 0)) / rate
    }
}

extension ClipFX.Lane {
    /// RackVocal.h: nominal grain center for pitch/harmony, fixed FFT delay
    /// for formant. A parallel dry signal still has an immediate attack.
    package var processingFrames: Int {
        slots.reduce(0) { total, slot in
            guard let slot, slot.mix == 127 else { return total }
            switch slot.id {
            case 28, 29: return total + 882
            case 31: return total + 768
            default: return total
            }
        }
    }
}
