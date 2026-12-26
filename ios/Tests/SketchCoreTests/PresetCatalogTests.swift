import Foundation
import XCTest
@testable import SketchCore

final class PresetCatalogTests: XCTestCase {
    private func frame(_ preset: CatalogPreset, slot: UInt8 = 0, version: UInt8 = 21) -> Data {
        Data([0xf0, 0x7d, 0x46, 0x4c, 0x1d, slot, version, 0] + Frame.pack(preset.sketch.project.dropFirst(4)) + [0xf7])
    }

    func testBundledCatalogAndSearch() throws {
        let catalog = CatalogPreset.bundled
        XCTAssertEqual(catalog.count, 216)
        XCTAssertEqual(catalog.filter { $0.collection == "Factory" }.count, 174)
        let rayon = catalog.filter { $0.collection == "Rayon Classics" }
        XCTAssertEqual(rayon.count, 32)
        XCTAssertTrue(rayon.allSatisfy { $0.sketch.presetEngine == "Rayon" && $0.note != nil })
        XCTAssertEqual(Set(rayon.map { Data($0.sketch.project.dropFirst(16)) }).count, rayon.count)
        XCTAssertEqual(rayon.filter { $0.matches("slap bass") }.map(\.sketch.name), ["Slap Wire"])
        XCTAssertEqual(Set(catalog.map(\.id)).count, catalog.count)
        XCTAssertEqual(Set(catalog.map(\.sketch.project)).count, catalog.count)
        XCTAssertEqual(Set(catalog.compactMap(\.sketch.presetEngine)).count, 12)
        let piano = try XCTUnwrap(catalog.first { $0.collection == "Steinway B" })
        XCTAssertTrue(piano.matches("steinway keys"))
        XCTAssertTrue(piano.note?.contains("sample") == true)
    }

    func testCachedSoundsAndBundledOverlap() throws {
        let pack = try XCTUnwrap(CatalogPreset.bundled.first { $0.collection == "Rayon Classics" })
        let originals = try JSONSerialization.jsonObject(with: Data(generatedRayonPack.utf8)) as! [[String: Any]]
        let initial = try feed(originals)
        XCTAssertEqual(initial.presets.count, 32)
        XCTAssertTrue(initial.additions(to: CatalogPreset.bundled).isEmpty)
        var extra = row(pack, collection: "Analog FM")
        var payload = pack.sketch.project
        payload[17] ^= 1
        extra["payload"] = payload.base64EncodedString()
        let updated = try feed(originals + [extra], revision: 2)
        let new = try XCTUnwrap(updated.additions(to: CatalogPreset.bundled).first)
        XCTAssertEqual(new.id, "Analog FM/Studio Tine")
        XCTAssertEqual(try new.personalCopy().project, payload)
        XCTAssertEqual(updated.additions(to: CatalogPreset.bundled).count, 1)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(LegacySoundCatalog.catalog(at: url).map(\.id), CatalogPreset.bundled.map(\.id))
        let data = try cache(originals + [extra], schema: 2, revision: 2)
        try data.write(to: url)
        XCTAssertEqual(LegacySoundCatalog.catalog(at: url).map(\.id), CatalogPreset.bundled.map(\.id) + [new.id])
        XCTAssertEqual(try Data(contentsOf: url), data)
        try Data("not a catalog".utf8).write(to: url)
        XCTAssertEqual(LegacySoundCatalog.catalog(at: url).map(\.id), CatalogPreset.bundled.map(\.id))
    }

    func testLegacyCacheDeclinesInvalidSnapshots() throws {
        let preset = try XCTUnwrap(CatalogPreset.bundled.first { $0.collection == "Rayon Classics" })
        let valid = row(preset)
        XCTAssertThrowsError(try feed([valid], schema: 3))
        XCTAssertThrowsError(try feed([valid], revision: 0))
        XCTAssertThrowsError(try feed([]))
        XCTAssertThrowsError(try feed([valid, valid]))
        XCTAssertThrowsError(try feed([valid, row(preset, collection: "Other")]))
        XCTAssertThrowsError(try feed([row(preset, collection: "Factory")]))
        XCTAssertThrowsError(try LegacySoundCatalog(data: Data(repeating: 0, count: LegacySoundCatalog.byteLimit + 1)))
        for (offset, value): (Int, UInt8) in [(0, 20), (4, 0), (4, 255), (16, 8), (16, 255)] {
            var bad = valid, payload = preset.sketch.project
            payload[offset] = value
            bad["payload"] = payload.base64EncodedString()
            XCTAssertThrowsError(try feed([valid, bad]))
            XCTAssertThrowsError(try feed([bad]))
        }
    }

    func testLegacySchemasAcceptOnlySupportedSynthsAndStockTables() throws {
        let stock = try XCTUnwrap(CatalogPreset.bundled.first { $0.collection == "Factory" && $0.sketch.presetEngine == "Jacquard" })
        let legacy = try XCTUnwrap(CatalogPreset.bundled.first { $0.collection == "Factory" && $0.sketch.presetEngine == "Bellows" })
        let stockRow = row(stock, collection: "Stock Test")
        let legacyRow = row(legacy, collection: "Organs Test")
        XCTAssertEqual(try feed([legacyRow], revision: 4).presets.count, 1)
        XCTAssertEqual(try feed([legacyRow, stockRow], schema: 2).presets.count, 2)
        XCTAssertThrowsError(try feed([stockRow], schema: 1))
        for (offset, value): (Int, UInt8) in [(18, 9), (18, 255), (17, 6)] {
            var bad = stockRow, payload = stock.sketch.project
            payload[offset] = value
            bad["payload"] = payload.base64EncodedString()
            XCTAssertThrowsError(try feed([bad], schema: 2))
        }
    }

    private func row(_ preset: CatalogPreset, collection: String? = nil) -> [String: Any] {
        ["payload": preset.sketch.project.base64EncodedString(), "name": preset.sketch.name,
         "collection": collection ?? preset.collection]
    }

    private func feed(_ rows: [[String: Any]], schema: Int = 1, revision: Int = 1) throws -> LegacySoundCatalog {
        try LegacySoundCatalog(data: cache(rows, schema: schema, revision: revision))
    }

    private func cache(_ rows: [[String: Any]], schema: Int, revision: Int) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["schema": schema, "revision": revision, "presets": rows])
    }

    func testImportMixedBankDeduplicatesAndSurvivesReload() throws {
        let preset = try XCTUnwrap(CatalogPreset.bundled.first)
        let other = try XCTUnwrap(CatalogPreset.bundled.last)
        let kit = Data([0xf0, 0x7d, 0x46, 0x4c, 0x1f, 0, 21, 0, 0xf7])
        let pack = frame(preset) + kit + frame(other, slot: 63) + frame(preset, slot: 9)
        let read = try PresetPack.decode(pack, source: "My Bank")
        XCTAssertEqual(read.map(\.project), [preset.sketch.project, other.sketch.project, preset.sketch.project])
        let unique = PresetPack.newPresets(read, comparedTo: [])
        XCTAssertEqual(unique.count, 2)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = Library(folder: folder)
        try unique.forEach(library.save)
        let persisted = try library.read().sketches
        XCTAssertTrue(persisted.allSatisfy { $0.presetImportSource == "My Bank" && $0.matches("My Bank") })
        XCTAssertTrue(PresetPack.newPresets(read, comparedTo: persisted).isEmpty)
    }

    func testImportRejectsTruncatedOldMalformedAndNonLOOMMessages() throws {
        let preset = try XCTUnwrap(CatalogPreset.bundled.first)
        let valid = frame(preset)
        XCTAssertThrowsError(try PresetPack.decode(valid + valid.dropLast(), source: "Truncated"))
        XCTAssertThrowsError(try PresetPack.decode(frame(preset, version: 20), source: "Old"))
        XCTAssertThrowsError(try PresetPack.decode(frame(preset, slot: 64), source: "Invalid slot"))
        var malformed = valid
        malformed[112] |= 0x40  // Last mask has only two data bytes.
        XCTAssertThrowsError(try PresetPack.decode(malformed, source: "Invalid mask"))
        XCTAssertThrowsError(try PresetPack.decode(Data([0xf0, 0x41, 0x01, 0xf7]), source: "Juno"))
        XCTAssertThrowsError(try PresetPack.decode(Data(repeating: 0, count: PresetPack.byteLimit), source: "Large"))
    }
}
