import CLoomDSP
import Foundation
import Testing

/// Sketchbook ships through TestFlight and the App Store, so no GPL code may be
/// compiled into it: LOOM-8's GPL-3.0-only acid engine and 909 models are
/// replaced by the MPL-2.0 stand-ins in ios/StandIns.
struct LicenceTests {
    static let ios = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    @Test func noSourceCarriesAGPLIdentifier() throws {
        var offenders: [String] = []
        let sources = Self.ios.appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var count = 0
        for case let url as URL in files where !url.hasDirectoryPath {
            guard let text = try? String(contentsOf: url, encoding: .isoLatin1) else { continue }
            count += 1
            // Any SPDX identifier naming the GPL, LGPL or AGPL, or a GPL marker in a file's first line.
            let spdx = text.range(of: #"SPDX-License-Identifier:[^\n]*GPL"#, options: .regularExpression) != nil
            let firstLine = text.prefix { $0 != "\n" }
            if spdx || firstLine.contains("GPL") || firstLine.contains("General Public License") {
                offenders.append(url.path.replacingOccurrences(of: sources.path + "/", with: ""))
            }
        }
        #expect(count > 50)
        #expect(offenders.isEmpty, "GPL-licensed files under ios/Sources: \(offenders)")
    }

    @Test func gplEnginesAreLeftOut() {
        #expect(loom_has_gpl_engines() == 0)
    }
}
