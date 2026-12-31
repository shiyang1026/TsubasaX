import Foundation
import XCTest
@testable import TsubasaXDesktopCore

final class GitHubReleaseUpdateCheckerTests: XCTestCase {
    func testSemVerParsingAndPrecedence() throws {
        let ordered = [
            "1.0.0-alpha",
            "1.0.0-alpha.1",
            "1.0.0-beta.2",
            "1.0.0-beta.11",
            "1.0.0-rc.1",
            "1.0.0",
            "1.0.2",
            "1.1.0",
            "2.0.0",
        ]
        let parsed = try ordered.map { raw in
            try XCTUnwrap(ReleaseSemVer.parse(raw), "Expected valid SemVer: \(raw)")
        }
        for index in 0..<(parsed.count - 1) {
            XCTAssertLessThan(parsed[index], parsed[index + 1])
        }

        let buildA = try XCTUnwrap(ReleaseSemVer.parse("1.0.2+build.1"))
        let buildB = try XCTUnwrap(ReleaseSemVer.parse("1.0.2+build.99"))
        XCTAssertEqual(buildA, buildB)
        XCTAssertFalse(buildA < buildB)

        for invalid in ["", "v1.0.0", "1.0", "01.0.0", "1.0.0-01", "1.0.0-", "1.0.0+"] {
            XCTAssertNil(ReleaseSemVer.parse(invalid), "Expected invalid SemVer: \(invalid)")
        }
    }

    func testSelectorPicksLatestStableUnifiedReleaseAndArm64DMG() throws {
        let releases = [
            GitHubReleaseRecord(
                tagName: "ios-v9.9.9",
                htmlURL: "https://github.com/shiyang1026/TsubasaX/releases/tag/ios-v9.9.9"
            ),
            GitHubReleaseRecord(
                tagName: "v2.0.0",
                draft: true,
                htmlURL: "https://github.com/shiyang1026/TsubasaX/releases/tag/v2.0.0"
            ),
            GitHubReleaseRecord(
                tagName: "v1.1.0-rc.1",
                prerelease: true,
                htmlURL: "https://github.com/shiyang1026/TsubasaX/releases/tag/v1.1.0-rc.1"
            ),
            GitHubReleaseRecord(
                tagName: "macos-v1.0.2",
                htmlURL: "https://github.com/shiyang1026/TsubasaX/releases/tag/macos-v1.0.2",
                assets: [
                    GitHubReleaseAssetRecord(
                        name: "TsubasaX-1.0.2-b40-macos-arm64.dmg",
                        browserDownloadURL: "https://github.com/shiyang1026/TsubasaX/releases/download/macos-v1.0.2/TsubasaX-1.0.2-b40-macos-arm64.dmg",
                        size: 100
                    ),
                ]
            ),
            GitHubReleaseRecord(
                tagName: "v1.0.3",
                htmlURL: "https://github.com/shiyang1026/TsubasaX/releases/tag/v1.0.3",
                publishedAt: "2026-12-30T10:00:00Z",
                body: "Release notes 1.0.3",
                assets: [
                    GitHubReleaseAssetRecord(
                        name: "TsubasaX-1.0.3-b55-macos-arm64-commercial.dmg",
                        browserDownloadURL: "https://github.com/shiyang1026/TsubasaX/releases/download/v1.0.3/TsubasaX-1.0.3-b55-macos-arm64-commercial.dmg",
                        size: 12_000_000
                    ),
                    GitHubReleaseAssetRecord(
                        name: "TsubasaX-1.0.3-b55-macos-arm64.dmg",
                        browserDownloadURL: "https://github.com/shiyang1026/TsubasaX/releases/download/v1.0.3/TsubasaX-1.0.3-b55-macos-arm64.dmg",
                        size: 15_000_000
                    ),
                ]
            ),
        ]

        let result = try GitHubReleaseUpdateSelector.evaluate(
            releases: releases,
            currentVersion: "1.0.2"
        )
        guard case let .updateAvailable(info) = result else {
            XCTFail("Expected updateAvailable, got \(result)")
            return
        }
        XCTAssertEqual(info.version, "1.0.3")
        XCTAssertEqual(info.tagName, "v1.0.3")
        XCTAssertEqual(info.dmgAssetName, "TsubasaX-1.0.3-b55-macos-arm64.dmg")
        XCTAssertEqual(info.dmgSizeBytes, 15_000_000)
        XCTAssertEqual(info.preferredDownloadURL, info.dmgDownloadURL)
        XCTAssertEqual(info.releaseNotes, "Release notes 1.0.3")

        let upToDate = try GitHubReleaseUpdateSelector.evaluate(
            releases: releases,
            currentVersion: "1.0.3"
        )
        XCTAssertEqual(upToDate, .upToDate(currentVersion: "1.0.3"))
    }

    func testSelectorFallsBackToReleasePageWhenDMGIsMissingOrUntrusted() throws {
        let releases = [
            GitHubReleaseRecord(
                tagName: "v1.0.4",
                htmlURL: "https://github.com/shiyang1026/TsubasaX/releases/tag/v1.0.4",
                assets: [
                    GitHubReleaseAssetRecord(
                        name: "TsubasaX-1.0.4-b1-macos-arm64.dmg",
                        browserDownloadURL: "https://evil.example.com/TsubasaX-1.0.4-b1-macos-arm64.dmg",
                        size: 100
                    ),
                ]
            ),
        ]

        let result = try GitHubReleaseUpdateSelector.evaluate(
            releases: releases,
            currentVersion: "1.0.2"
        )
        guard case let .updateAvailable(info) = result else {
            XCTFail("Expected updateAvailable")
            return
        }
        XCTAssertNil(info.dmgAssetName)
        XCTAssertNil(info.dmgDownloadURL)
        XCTAssertEqual(
            info.preferredDownloadURL.absoluteString,
            "https://github.com/shiyang1026/TsubasaX/releases/tag/v1.0.4"
        )
    }

    func testURLAllowlistRejectsNonHTTPSAndForeignHosts() throws {
        let allowed = [
            "https://api.github.com/repos/shiyang1026/TsubasaX/releases?per_page=20",
            "https://github.com/shiyang1026/TsubasaX/releases/tag/v1.0.2",
        ]
        for raw in allowed {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertTrue(GitHubReleaseUpdateSelector.isAllowedGitHubURL(url), "Expected allowed: \(raw)")
        }

        let rejected = [
            "http://github.com/shiyang1026/TsubasaX/releases/tag/v1.0.2",
            "https://evil.example.com/releases",
            "https://github.com@evil.example.com/releases",
            "https://github.com:8443/releases",
            "file:///etc/passwd",
        ]
        for raw in rejected {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertFalse(GitHubReleaseUpdateSelector.isAllowedGitHubURL(url), "Expected rejected: \(raw)")
        }
    }

    func testClientFetchesDecodesAndEnforcesResponseLimits() async throws {
        let payload = """
        [
          {
            "tag_name": "v1.0.5",
            "draft": false,
            "prerelease": false,
            "html_url": "https://github.com/shiyang1026/TsubasaX/releases/tag/v1.0.5",
            "published_at": "2026-12-31T00:00:00Z",
            "body": "Notes",
            "assets": [
              {
                "name": "TsubasaX-1.0.5-b10-macos-arm64.dmg",
                "browser_download_url": "https://github.com/shiyang1026/TsubasaX/releases/download/v1.0.5/TsubasaX-1.0.5-b10-macos-arm64.dmg",
                "size": 20480
              }
            ]
          }
        ]
        """

        let client = try GitHubReleaseUpdateClient { request in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            )
            return (Data(payload.utf8), response)
        }

        let result = try await client.checkForUpdates(currentVersion: "1.0.2")
        guard case let .updateAvailable(info) = result else {
            XCTFail("Expected updateAvailable")
            return
        }
        XCTAssertEqual(info.version, "1.0.5")
        XCTAssertEqual(info.dmgAssetName, "TsubasaX-1.0.5-b10-macos-arm64.dmg")

        let cappedClient = try GitHubReleaseUpdateClient(maxBytes: 16) { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            )
            return (Data(payload.utf8), response)
        }
        do {
            _ = try await cappedClient.checkForUpdates(currentVersion: "1.0.2")
            XCTFail("Expected responseTooLarge")
        } catch let error as MacAppUpdateCheckError {
            XCTAssertEqual(error, .responseTooLarge(maxBytes: 16))
        }
    }

    func testClientRejectsInvalidEndpointAndNon200Status() async throws {
        XCTAssertThrowsError(
            try GitHubReleaseUpdateClient(endpointURLString: "https://evil.example.com/releases")
        )

        let errorClient = try GitHubReleaseUpdateClient { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)
            )
            return (Data(), response)
        }
        do {
            _ = try await errorClient.checkForUpdates(currentVersion: "1.0.2")
            XCTFail("Expected httpError(403)")
        } catch let error as MacAppUpdateCheckError {
            XCTAssertEqual(error, .httpError(statusCode: 403))
        }
    }
}
