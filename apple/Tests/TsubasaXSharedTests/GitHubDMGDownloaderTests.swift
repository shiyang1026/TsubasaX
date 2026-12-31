import Foundation
import XCTest
@testable import TsubasaXDesktopCore

final class GitHubDMGDownloaderTests: XCTestCase {
    private static let sampleDMGName = "TsubasaX-1.0.5-b10-macos-arm64.dmg"
    private static let sampleDMGData = Data("mock-dmg-payload-v1.0.5".utf8)

    func testSHA256SumsParserParsesStandardAndBinaryLines() {
        let digestA = String(repeating: "a", count: 64)
        let digestB = String(repeating: "b", count: 64)
        let text = """
        \(digestA)  TsubasaX-1.0.5-b10-macos-arm64.dmg
        \(digestB) *TsubasaX-1.0.5-android-arm64-v8a.apk
        malformed-line
        """
        let parsed = SHA256SumsParser.parse(text)
        XCTAssertEqual(parsed["TsubasaX-1.0.5-b10-macos-arm64.dmg"], digestA)
        XCTAssertEqual(parsed["TsubasaX-1.0.5-android-arm64-v8a.apk"], digestB)
        XCTAssertEqual(parsed.count, 2)
    }

    func testDownloaderVerifiesMatchingSHA256AndHandlesMissingChecksums() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let info = try makeSampleUpdateInfo()

        let fallbackDownloader = GitHubDMGDownloader(
            checksumsFetcher: makeChecksumsFetcher(statusCode: 404, body: ""),
            fileDownloader: makeFileDownloader(data: Self.sampleDMGData)
        )
        let unverified = try await fallbackDownloader.download(
            info: info,
            destinationDirectory: tempDir,
            userAgentVersion: "1.0.2"
        ) { _, _ in }
        XCTAssertFalse(unverified.verifiedAgainstChecksums)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unverified.fileURL.path))
        XCTAssertEqual(unverified.byteCount, Int64(Self.sampleDMGData.count))

        let sumsText = "\(unverified.sha256Hex)  \(Self.sampleDMGName)\n"
        let verifiedDownloader = GitHubDMGDownloader(
            checksumsFetcher: makeChecksumsFetcher(statusCode: 200, body: sumsText),
            fileDownloader: makeFileDownloader(data: Self.sampleDMGData)
        )
        let verified = try await verifiedDownloader.download(
            info: info,
            destinationDirectory: tempDir,
            userAgentVersion: "1.0.2"
        ) { _, _ in }
        XCTAssertTrue(verified.verifiedAgainstChecksums)
        XCTAssertEqual(verified.sha256Hex, unverified.sha256Hex)
    }

    func testDownloaderRejectsChecksumMismatch() async throws {
        let tempDir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let info = try makeSampleUpdateInfo()
        let badSums = "\(String(repeating: "0", count: 64))  \(Self.sampleDMGName)\n"

        let downloader = GitHubDMGDownloader(
            checksumsFetcher: makeChecksumsFetcher(statusCode: 200, body: badSums),
            fileDownloader: makeFileDownloader(data: Self.sampleDMGData)
        )
        do {
            _ = try await downloader.download(
                info: info,
                destinationDirectory: tempDir,
                userAgentVersion: "1.0.2"
            ) { _, _ in }
            XCTFail("Expected checksumMismatch")
        } catch let error as MacDMGDownloadError {
            guard case .checksumMismatch = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
        }
    }

    private func makeTempDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("tsubasax-dmg-test-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeSampleUpdateInfo() throws -> MacAppUpdateInfo {
        let downloadBase = "https://github.com/shiyang1026/TsubasaX/releases/download/v1.0.5"
        let dmgURL = try XCTUnwrap(URL(string: "\(downloadBase)/\(Self.sampleDMGName)"))
        let sumsURL = try XCTUnwrap(URL(string: "\(downloadBase)/SHA256SUMS"))
        let htmlURL = try XCTUnwrap(URL(string: "https://github.com/shiyang1026/TsubasaX/releases/tag/v1.0.5"))
        return MacAppUpdateInfo(
            version: "1.0.5",
            tagName: "v1.0.5",
            publishedAt: "2026-12-31T00:00:00Z",
            releaseNotes: "",
            htmlURL: htmlURL,
            dmgAssetName: Self.sampleDMGName,
            dmgDownloadURL: dmgURL,
            dmgSizeBytes: Int64(Self.sampleDMGData.count),
            sha256SumsURL: sumsURL
        )
    }

    private func makeChecksumsFetcher(
        statusCode: Int,
        body: String
    ) -> GitHubDMGDownloader.ChecksumsFetcher {
        { request in
            let url = try XCTUnwrap(request.url)
            let resp = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: nil)
            )
            return (Data(body.utf8), resp)
        }
    }

    private func makeFileDownloader(data: Data) -> GitHubDMGDownloader.FileDownloader {
        { request, onProgress in
            let url = try XCTUnwrap(request.url)
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("mock-\(UUID().uuidString).part")
            try data.write(to: tmp)
            onProgress(Int64(data.count), Int64(data.count))
            let resp = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            )
            return (tmp, resp)
        }
    }
}
