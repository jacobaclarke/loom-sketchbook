import Foundation
import Testing
@testable import SketchCore

/// The tracked Info.plist must not name a firmware feed: private builds inject
/// one at build time from the gitignored `ios/Local.config` (or LOOM_FIRMWARE_FEED).
struct InfoPlistTests {
    @Test func trackedPlistCarriesNoFirmwareFeed() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Info.plist")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        let info = try #require(plist as? [String: Any])
        #expect(info["CFBundleIdentifier"] as? String == "com.quartzsoftware.loomsketchbook")
        #expect(info[FirmwareFeedLocation.infoKey] == nil)
    }
}
