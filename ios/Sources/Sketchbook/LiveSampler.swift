#if os(iOS)
import AVFAudio
import Foundation
import SketchCore

extension LiveSampler {
    /// Read the same mono CAF as CLIPS. Only the selected cut goes into the
    /// Samples library; no separate audio file or CLIPS ID is retained.
    func finish(_ file: URL, interrupted: Bool) {
        finish(interrupted: interrupted) {
            defer { try? FileManager.default.removeItem(at: file) }
            let buffer = try ClipPCM.read(file)
            guard let mono = buffer.floatChannelData?[0] else { throw SketchError.invalid }
            let count = min(Int(buffer.frameLength), MicSample.seconds * ClipPCM.rate)
            return try withExtendedLifetime(buffer) {
                try MicSample(mono: UnsafeBufferPointer(start: mono, count: count), rate: ClipPCM.rate)
            }
        }
    }
}
#endif
