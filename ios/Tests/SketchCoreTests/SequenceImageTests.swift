import Foundation
import XCTest
@testable import SketchCore

final class SequenceImageTests: XCTestCase {
    // LFAV v1: four sixteenths, one sparse step (as PresetAuditionTests).
    private func melody(kind: UInt8 = 1) -> Data {
        var bytes = Data([76, 70, 65, 86, 1, kind, 52, 0, 65] + Array(repeating: 0, count: 15))
        bytes.append(contentsOf: [4, 1, 0, 100, 100, 0, 0, 0, 1, 0, 0])
        bytes.append(contentsOf: [2, 60, 0, 0, 0, 100, 0, 0, 0, 0, 0, 0, 0])
        var hash = UInt32(Sketch.favoriteHash(bytes)).littleEndian
        withUnsafeBytes(of: &hash) { bytes.append(contentsOf: $0) }
        return bytes
    }

    // An empty track as LOOM-8 sends it: no steps or lanes, an empty pool (48 hits, 7 conditions).
    private func emptyTrack(_ track: UInt8, drum: UInt8 = 0) -> Data {
        let pool = Data(repeating: 0, count: 48 * 5 + 7)
        var crc = Project.checksum(pool).littleEndian
        var bytes = Data("LPI1".utf8) + [drum, track, 0, 0, 0]
        withUnsafeBytes(of: &crc) { bytes.append(contentsOf: $0) }
        return bytes + Data(repeating: 0, count: 8) + pool
    }

    func testRecordRoundTripsThroughDeviceImage() throws {
        let record = melody()
        let image = try SequenceImage.image(for: record, against: emptyTrack(2))
        XCTAssertTrue(SequenceImage.isImage(image))
        XCTAssertEqual(image[5], 2)
        XCTAssertEqual(image[6], 1) // one step
        let back = try SequenceImage.record(from: image)
        XCTAssertEqual(back.label(8, 16), "Track 3")
        XCTAssertEqual(back.dropFirst(24).dropLast(4), record.dropFirst(24).dropLast(4))
        XCTAssertNoThrow(try Sketch.captured(back, as: .sequence))
    }

    func testRefusesWrongTrackKindAndDamagedImages() throws {
        XCTAssertThrowsError(try SequenceImage.image(for: melody(), against: emptyTrack(0, drum: 1))) {
            XCTAssertEqual($0 as? SketchError, .target)
        }
        var damaged = emptyTrack(0)
        damaged[9] ^= 1 // pool CRC
        XCTAssertThrowsError(try SequenceImage.record(from: damaged))
        XCTAssertThrowsError(try SequenceImage.record(from: emptyTrack(0).dropLast()))
    }
}
