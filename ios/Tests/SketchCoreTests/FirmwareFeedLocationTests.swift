import Foundation
import Testing
@testable import SketchCore

struct FirmwareFeedLocationTests {
    @Test func keepsAnHTTPSFolder() {
        #expect(FirmwareFeedLocation.parse("https://example.com/loom-firmware")?.absoluteString
                == "https://example.com/loom-firmware/")
        #expect(FirmwareFeedLocation.parse("  example.com/feed/latest.json ")?.absoluteString
                == "https://example.com/feed/")
        #expect(FirmwareFeedLocation.parse("https://Example.com")?.absoluteString == "https://example.com/")
    }

    @Test func rewritesGitHubBranchPagesToRawFiles() {
        #expect(FirmwareFeedLocation.parse("https://github.com/jacobaclarke/fm1-loom/tree/master/feed")?.absoluteString
                == "https://raw.githubusercontent.com/jacobaclarke/fm1-loom/master/feed/")
        #expect(FirmwareFeedLocation.parse("github.com/o/r/blob/main/latest.json")?.absoluteString
                == "https://raw.githubusercontent.com/o/r/main/")
    }

    @Test func followsAGitHubRepositorysReleases() {
        let api = "https://api.github.com/repos/charlesvestal/fm1-loom/releases"
        for text in [FirmwareFeedLocation.upstreamLOOM, "github.com/charlesvestal/fm1-loom",
                     "https://github.com/charlesvestal/fm1-loom/releases/latest", api] {
            let url = FirmwareFeedLocation.parse(text)
            #expect(url?.absoluteString == api, "\(text)")
            #expect(url.map(FirmwareFeedLocation.isReleases) == true)
        }
        #expect(FirmwareFeedLocation.parse(FirmwareFeedLocation.clipsLOOM)?.absoluteString
                == "https://api.github.com/repos/jacobaclarke/fm1-loom/releases")
        #expect(FirmwareFeedLocation.parse("https://github.com/o/r/tree/main/feed").map(FirmwareFeedLocation.isReleases) == false)
        #expect(FirmwareFeedLocation.parse("https://github.com/o/r?x/releases") == nil)
    }

    @Test func rejectsUnsafeOrAmbiguousText() {
        for text in ["", "http://example.com/feed", "ftp://example.com", "https://user:pw@example.com/",
                     "https://example.com/feed?x=1", "https://example.com/#a", "https://example.com/a/../b",
                     String(repeating: "a", count: 600)] {
            #expect(FirmwareFeedLocation.parse(text) == nil, "\(text.prefix(40))")
        }
    }

    @Test func savedChoiceOverridesTheBuildDefault() {
        let bundled = "https://server.example/loom-firmware/"
        #expect(FirmwareFeedLocation.resolve(saved: nil, bundled: bundled)?.host == "server.example")
        #expect(FirmwareFeedLocation.resolve(saved: "https://other.example/f", bundled: bundled)?.host == "other.example")
        #expect(FirmwareFeedLocation.resolve(saved: "", bundled: bundled) == nil)
        #expect(FirmwareFeedLocation.resolve(saved: nil, bundled: nil) == nil)
    }
}

struct GitHubReleasesTests {
    private func release(_ tag: String, draft: Bool = false, pre: Bool = false, assets: String) -> String {
        """
        {"tag_name":"\(tag)","draft":\(draft),"prerelease":\(pre),"published_at":"2026-12-24T07:45:28Z",
         "html_url":"https://github.com/charlesvestal/fm1-loom/releases/tag/\(tag)","body":"Notes for \(tag)","assets":[\(assets)]}
        """
    }
    private func asset(_ name: String, _ digest: String, size: Int = 723220,
                       host: String = "https://github.com/charlesvestal/fm1-loom/releases/download") -> String {
        #"{"name":"\#(name)","size":\#(size),"browser_download_url":"\#(host)/v/\#(name)","digest":"sha256:\#(digest)"}"#
    }

    /// Shaped like upstream LOOM's real v0.43 release: one standard and one card package.
    @Test func picksTheStandardPackageOfEachPublishedRelease() throws {
        let a = "4a5097646e0e6e902aef961c9fe91e83f0d71b92a73169a48b12a32f99ec0956"
        let b = String(repeating: "b", count: 64)
        let json = "[" + [
            release("v0.45", pre: true, assets: asset("loom-0.45.fwsc", a)),
            release("v0.44", draft: true, assets: asset("loom-0.44.fwsc", a)),
            release("v0.42.1", assets: asset("loom-0.42.1.fwsc", b)),
            release("v0.43", assets: [asset("loom-0.43.fwsc", a), asset("loom-card-0.43.fwsc", b, size: 739604),
                                      asset("SHA256SUMS", b, size: 842)].joined(separator: ",")),
            release("v0.41", assets: [asset("loom-0.41.fwsc", a), asset("other.fwsc", b)].joined(separator: ",")),
            release("v0.40", assets: asset("loom-0.40.fwsc", a, host: "https://evil.example")),
        ].joined(separator: ",") + "]"
        let builds = try GitHubReleases.decode(Data(json.utf8))
        #expect(builds.map(\.title) == ["LOOM 0.43", "LOOM 0.42.1"])
        let latest = try #require(builds.first)
        #expect(latest.sha256 == a)
        #expect(latest.size == 723220)
        #expect(latest.package == "https://github.com/charlesvestal/fm1-loom/releases/download/v/loom-0.43.fwsc")
        #expect(!latest.isPrivate)
        #expect(latest.changesLine(from: "FM-1_10900096"))
        #expect(!latest.changesLine(from: "FM-1_10004200"))
        #expect(FirmwareBuild.title(identity: "FM-1_10900096") == "Build 96")
    }
}
