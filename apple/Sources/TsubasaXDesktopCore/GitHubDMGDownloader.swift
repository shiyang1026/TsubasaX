import CryptoKit
import Foundation

public enum SHA256SumsParser {
    public static func parse(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.count >= 66 else { continue }
            let hashEnd = line.index(line.startIndex, offsetBy: 64)
            let digest = String(line[..<hashEnd]).lowercased()
            guard isValidSHA256Hex(digest) else { continue }
            let rest = line[hashEnd...]
            guard rest.first == " " || rest.first == "\t" else { continue }
            var fileName = String(rest.drop(while: { $0 == " " || $0 == "\t" }))
            if fileName.hasPrefix("*") {
                fileName = String(fileName.dropFirst())
            }
            let trimmedName = fileName.trimmingCharacters(in: .whitespaces)
            guard !trimmedName.isEmpty else { continue }
            result[trimmedName] = digest
        }
        return result
    }

    public static func isValidSHA256Hex(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
        }
    }
}

public struct DownloadedMacDMG: Sendable, Equatable {
    public let fileURL: URL
    public let fileName: String
    public let sha256Hex: String
    public let verifiedAgainstChecksums: Bool
    public let byteCount: Int64

    public init(
        fileURL: URL,
        fileName: String,
        sha256Hex: String,
        verifiedAgainstChecksums: Bool,
        byteCount: Int64
    ) {
        self.fileURL = fileURL
        self.fileName = fileName
        self.sha256Hex = sha256Hex
        self.verifiedAgainstChecksums = verifiedAgainstChecksums
        self.byteCount = byteCount
    }
}

public enum MacDMGDownloadError: LocalizedError, Sendable, Equatable {
    case missingDMGAsset
    case invalidFileName(String)
    case untrustedDownloadURL(String)
    case httpError(statusCode: Int)
    case fileTooLarge(maxBytes: Int64)
    case checksumMismatch(expected: String, actual: String)
    case networkError(String)
    case ioError(String)

    public var errorDescription: String? {
        switch self {
        case .missingDMGAsset:
            return "当前版本未附带 Apple Silicon DMG 安装包"
        case let .invalidFileName(name):
            return "安装包文件名无效（\(name)）"
        case let .untrustedDownloadURL(url):
            return "下载链接不在受信任的 GitHub 域名范围内（\(url)）"
        case let .httpError(statusCode):
            return "下载安装包失败：HTTP \(statusCode)"
        case let .fileTooLarge(maxBytes):
            return "安装包大小超过安全上限（\(maxBytes) 字节）"
        case let .checksumMismatch(expected, actual):
            return "安装包 SHA-256 校验失败（期望 \(expected.prefix(12))…，实际 \(actual.prefix(12))…）"
        case let .networkError(reason):
            return "下载安装包网络失败：\(reason)"
        case let .ioError(reason):
            return "写入安装包文件失败：\(reason)"
        }
    }
}

private final class GitHubRedirectValidatingDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let targetURL = request.url,
              GitHubReleaseUpdateSelector.isAllowedDownloadRedirectURL(targetURL)
        else {
            return nil
        }
        return request
    }
}

public final class GitHubDMGDownloader: Sendable {
    public typealias ChecksumsFetcher = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    public typealias FileDownloader = @Sendable (
        URLRequest,
        @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> (URL, URLResponse)

    public static let maxDMGBytes: Int64 = 512 * 1024 * 1024
    public static let maxChecksumsBytes = 128 * 1024

    private let maxDMGBytes: Int64
    private let checksumsFetcher: ChecksumsFetcher
    private let fileDownloader: FileDownloader

    public init(
        maxDMGBytes: Int64 = GitHubDMGDownloader.maxDMGBytes,
        checksumsFetcher: ChecksumsFetcher? = nil,
        fileDownloader: FileDownloader? = nil
    ) {
        self.maxDMGBytes = maxDMGBytes
        self.checksumsFetcher = checksumsFetcher ?? Self.defaultChecksumsFetcher
        self.fileDownloader = fileDownloader ?? Self.defaultFileDownloader
    }

    public static func defaultUpdatesDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("TsubasaX/Updates", isDirectory: true)
    }

    public static func isSafeDMGFileName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.lowercased().hasSuffix(".dmg"),
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("..")
        else {
            return false
        }
        return true
    }

    public func download(
        info: MacAppUpdateInfo,
        destinationDirectory: URL = GitHubDMGDownloader.defaultUpdatesDirectory(),
        userAgentVersion: String = AppBundleVersion.shortVersion(),
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> DownloadedMacDMG {
        guard let dmgURL = info.dmgDownloadURL, let dmgName = info.dmgAssetName else {
            throw MacDMGDownloadError.missingDMGAsset
        }
        guard Self.isSafeDMGFileName(dmgName) else {
            throw MacDMGDownloadError.invalidFileName(dmgName)
        }
        guard GitHubReleaseUpdateSelector.isAllowedGitHubURL(dmgURL) else {
            throw MacDMGDownloadError.untrustedDownloadURL(dmgURL.absoluteString)
        }

        let expectedSHA256 = try await fetchExpectedSHA256(
            sumsURL: info.sha256SumsURL,
            assetName: dmgName,
            userAgentVersion: userAgentVersion
        )

        var request = URLRequest(url: dmgURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("TsubasaX-macOS/\(userAgentVersion)", forHTTPHeaderField: "User-Agent")

        let tempFileURL: URL
        let response: URLResponse
        do {
            (tempFileURL, response) = try await fileDownloader(request, onProgress)
        } catch let error as MacDMGDownloadError {
            throw error
        } catch {
            throw MacDMGDownloadError.networkError(error.localizedDescription)
        }

        defer { try? FileManager.default.removeItem(at: tempFileURL) }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw MacDMGDownloadError.networkError("无效的下载响应")
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw MacDMGDownloadError.httpError(statusCode: httpResponse.statusCode)
        }

        let (actualSHA256, byteCount) = try hashAndValidateFileSize(at: tempFileURL)
        if let expectedSHA256, actualSHA256 != expectedSHA256 {
            throw MacDMGDownloadError.checksumMismatch(expected: expectedSHA256, actual: actualSHA256)
        }

        let finalURL = try moveToDestination(
            tempFileURL: tempFileURL,
            destinationDirectory: destinationDirectory,
            fileName: dmgName
        )

        return DownloadedMacDMG(
            fileURL: finalURL,
            fileName: dmgName,
            sha256Hex: actualSHA256,
            verifiedAgainstChecksums: expectedSHA256 != nil,
            byteCount: byteCount
        )
    }

    private func fetchExpectedSHA256(
        sumsURL: URL?,
        assetName: String,
        userAgentVersion: String
    ) async throws -> String? {
        guard let sumsURL, GitHubReleaseUpdateSelector.isAllowedGitHubURL(sumsURL) else {
            return nil
        }
        var request = URLRequest(url: sumsURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("TsubasaX-macOS/\(userAgentVersion)", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await checksumsFetcher(request),
              let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode),
              data.count <= Self.maxChecksumsBytes,
              let text = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return SHA256SumsParser.parse(text)[assetName]
    }

    private func hashAndValidateFileSize(at fileURL: URL) throws -> (String, Int64) {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw MacDMGDownloadError.ioError(error.localizedDescription)
        }
        defer { try? handle.close() }

        var hasher = SHA256()
        var totalBytes: Int64 = 0
        let chunkSize = 64 * 1024
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: chunkSize)
            } catch {
                throw MacDMGDownloadError.ioError(error.localizedDescription)
            }
            guard let chunk, !chunk.isEmpty else { break }
            totalBytes += Int64(chunk.count)
            if totalBytes > maxDMGBytes {
                throw MacDMGDownloadError.fileTooLarge(maxBytes: maxDMGBytes)
            }
            hasher.update(data: chunk)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (hex, totalBytes)
    }

    private func moveToDestination(
        tempFileURL: URL,
        destinationDirectory: URL,
        fileName: String
    ) throws -> URL {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
            let finalURL = destinationDirectory.appendingPathComponent(fileName)
            if fm.fileExists(atPath: finalURL.path) {
                try fm.removeItem(at: finalURL)
            }
            try fm.moveItem(at: tempFileURL, to: finalURL)
            return finalURL
        } catch {
            throw MacDMGDownloadError.ioError(error.localizedDescription)
        }
    }

    private static let defaultChecksumsFetcher: ChecksumsFetcher = { request in
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.waitsForConnectivity = false
        let delegate = GitHubRedirectValidatingDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }

    private static let defaultFileDownloader: FileDownloader = { request, onProgress in
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        config.waitsForConnectivity = false
        let delegate = GitHubRedirectValidatingDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let (asyncBytes, response) = try await session.bytes(for: request)
        let expectedLength = response.expectedContentLength > 0 ? response.expectedContentLength : 0
        if expectedLength > maxDMGBytes {
            throw MacDMGDownloadError.fileTooLarge(maxBytes: maxDMGBytes)
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tsubasax-dmg-\(UUID().uuidString).part")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tempURL)
        var received: Int64 = 0
        var lastReported: Int64 = 0
        var buffer = Data()
        buffer.reserveCapacity(64 * 1024)

        do {
            for try await byte in asyncBytes {
                buffer.append(byte)
                if buffer.count >= 64 * 1024 {
                    try handle.write(contentsOf: buffer)
                    received += Int64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)
                    if received > maxDMGBytes {
                        throw MacDMGDownloadError.fileTooLarge(maxBytes: maxDMGBytes)
                    }
                    if received - lastReported >= 256 * 1024 {
                        lastReported = received
                        onProgress(received, expectedLength)
                    }
                }
            }
            if !buffer.isEmpty {
                try handle.write(contentsOf: buffer)
                received += Int64(buffer.count)
            }
            try handle.close()
            onProgress(received, expectedLength > 0 ? expectedLength : received)
            return (tempURL, response)
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }
}
