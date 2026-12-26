import CLoomDSP
import Foundation

/// LOOM-8 firmware sends a track's pattern as stored ("LPI1"). Sketchbook
/// keeps the portable LFAV record and converts in both directions, so the
/// device carries no sequence codec. Older firmware still speaks LFAV.
enum SequenceImage {
    static func isImage(_ bytes: Data) -> Bool { bytes.starts(with: Array("LPI1".utf8)) }

    static func record(from image: Data) throws -> Data {
        try convert(capacity: 16_384) { out, cap, written in
            image.withUnsafeBytes { loom_sequence_from_image(base($0), $0.count, out, cap, written) }
        }
    }

    /// Plan `record` against the device's current image (its hit and trick pool).
    static func image(for record: Data, against device: Data) throws -> Data {
        try convert(capacity: 32_768) { out, cap, written in
            device.withUnsafeBytes { d in
                record.withUnsafeBytes { r in
                    loom_sequence_to_image(base(d), d.count, base(r), r.count, out, cap, written)
                }
            }
        }
    }

    private static func base(_ raw: UnsafeRawBufferPointer) -> UnsafePointer<UInt8>? {
        raw.bindMemory(to: UInt8.self).baseAddress
    }

    private static func convert(capacity: Int,
                                _ body: (UnsafeMutablePointer<UInt8>, Int, UnsafeMutablePointer<Int>) -> loom_result)
        throws -> Data {
        var out = [UInt8](repeating: 0, count: capacity)
        var written = 0
        let rc = out.withUnsafeMutableBufferPointer { body($0.baseAddress!, capacity, &written) }
        switch rc {
        case LOOM_OK: return Data(out.prefix(written))
        case LOOM_FULL: throw SketchError.full
        case LOOM_PATTERN: throw SketchError.target
        default: throw SketchError.invalid
        }
    }
}
