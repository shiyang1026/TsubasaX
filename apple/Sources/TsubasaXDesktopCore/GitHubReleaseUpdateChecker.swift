import Foundation

public struct GitHubReleaseAssetRecord: Decodable, Sendable, Equatable {
    public let name: String
    public let browserDownloadURL: String
    public let size: Int64

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
        case size
    }

    public init(name: String, browserDownloadURL: String, size: Int64 = 0) {
        self.name = name
        self.browserDownloadURL = browserDownloadURL
        self.size = size
    }
}

public struct GitHubReleaseRecord: Decodable, Sendable, Equatable {
    public let tagName: String
    public let name: String?
    public let draft: Bool
    public let prerelease: Bool
    public let htmlURL: String
    public let publishedAt: String?
    public let body: String?
    public let assets: [GitHubReleaseAssetRecord]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case draft
        case prerelease
        case htmlURL = "html_url"
        case publishedAt = "published_at"
        case body
        case assets
    }

    public init(
        tagName: String,
        name: String? = nil,
        draft: Bool = false,
        prerelease: Bool = false,
        htmlURL: String,
        publishedAt: String? = nil,
        body: String? = nil,
        assets: [GitHubReleaseAssetRecord] = []
    ) {
        self.tagName = tagName
        self.name = name
        self.draft = draft
        self.prerelease = prerelease
        self.htmlURL = htmlURL
        self.publishedAt = publishedAt
        self.body = body
        self.assets = assets
    }
}

public struct MacAppUpdateInfo: Sendable, Equatable {
    public let version: String
    public let tagName: String
    public let publishedAt: String?
    public let releaseNotes: String
    public let htmlURL: URL
    public let dmgAssetName: String?
    public let dmgDownloadURL: URL?
    public let dmgSizeBytes: Int64?
    public let sha256SumsURL: URL?

    public var preferredDownloadURL: URL {
        dmgDownloadURL ?? htmlURL
    }

    public init(
        version: String,
        tagName: String,
        publishedAt: String?,
        releaseNotes: String,
        htmlURL: URL,
        dmgAssetName: String?,
        dmgDownloadURL: URL?,
        dmgSizeBytes: Int64?,
        sha256SumsURL: URL? = nil
    ) {
        self.version = version
        self.tagName = tagName
        self.publishedAt = publishedAt
        self.releaseNotes = releaseNotes
        self.htmlURL = htmlURL
        self.dmgAssetName = dmgAssetName
        self.dmgDownloadURL = dmgDownloadURL
        self.dmgSizeBytes = dmgSizeBytes
        self.sha256SumsURL = sha256SumsURL
    }
}

public enum MacAppUpdateCheckResult: Sendable, Equatable {
    case upToDate(currentVersion: String)
    case updateAvailable(MacAppUpdateInfo)
}

public enum MacAppUpdateCheckError: LocalizedError, Sendable, Equatable {
    case invalidCurrentVersion(String)
    case invalidEndpointURL(String)
    case networkError(String)
    case httpError(statusCode: Int)
    case responseTooLarge(maxBytes: Int)
    case decodeFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidCurrentVersion(version):
            return "当前应用版本号无效（\(version)）"
        case let .invalidEndpointURL(url):
            return "不支持的更新检查地址（\(url)）"
        case let .networkError(reason):
            return "网络请求失败：\(reason)"
        case let .httpError(statusCode):
            return "GitHub Releases 返回 HTTP \(statusCode)"
        case let .responseTooLarge(maxBytes):
            return "更新接口响应超过上限（\(maxBytes) 字节）"
        case let .decodeFailed(reason):
            return "解析版本清单失败：\(reason)"
        }
    }
}

public enum GitHubReleaseUpdateSelector {
    public static let defaultReleasesURLString =
        "https://api.github.com/repos/shiyang1026/TsubasaX/releases?per_page=20"
    public static let allowedHosts: Set<String> = ["api.github.com", "github.com"]
    public static let allowedDownloadRedirectHosts: Set<String> = [
        "api.github.com",
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    ]

    public static func isAllowedGitHubURL(_ url: URL) -> Bool {
        isAllowedURL(url, hosts: allowedHosts)
    }

    public static func isAllowedDownloadRedirectURL(_ url: URL) -> Bool {
        isAllowedURL(url, hosts: allowedDownloadRedirectHosts)
    }

    private static func isAllowedURL(_ url: URL, hosts: Set<String>) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              let host = url.host?.lowercased(),
              hosts.contains(host)
        else {
            return false
        }
        if let port = url.port, port != 443 {
            return false
        }
        return true
    }

    public static func selectMacOSArm64DMG(
        from assets: [GitHubReleaseAssetRecord],
        preferCommercial: Bool = false
    ) -> GitHubReleaseAssetRecord? {
        let candidates = assets.filter { asset in
            let lowered = asset.name.lowercased()
            guard lowered.hasSuffix(".dmg"),
                  lowered.contains("macos"),
                  lowered.contains("arm64"),
                  let url = URL(string: asset.browserDownloadURL),
                  isAllowedGitHubURL(url)
            else {
                return false
            }
            return true
        }
        if let preferred = candidates.first(where: { asset in
            let isCommercial = asset.name.lowercased().contains("-commercial")
            return isCommercial == preferCommercial
        }) {
            return preferred
        }
        return candidates.first
    }

    private struct CandidateRelease {
        let version: ReleaseSemVer
        let release: GitHubReleaseRecord
        let htmlURL: URL
    }

    public static func evaluate(
        releases: [GitHubReleaseRecord],
        currentVersion: String,
        allowPrerelease: Bool = false,
        preferCommercial: Bool = false
    ) throws -> MacAppUpdateCheckResult {
        let normalizedCurrent = currentVersion.hasPrefix("v")
            ? String(currentVersion.dropFirst())
            : currentVersion
        guard let currentSemVer = ReleaseSemVer.parse(normalizedCurrent) else {
            throw MacAppUpdateCheckError.invalidCurrentVersion(currentVersion)
        }

        let effectiveAllowPre = allowPrerelease || currentSemVer.isPrerelease
        var best: CandidateRelease?

        for release in releases {
            guard !release.draft,
                  let semver = ReleaseSemVer.parseReleaseTag(release.tagName),
                  let htmlURL = URL(string: release.htmlURL),
                  isAllowedGitHubURL(htmlURL)
            else {
                continue
            }
            if !effectiveAllowPre, release.prerelease || semver.isPrerelease {
                continue
            }
            if shouldReplace(currentBest: best, candidateVersion: semver, candidateTag: release.tagName) {
                best = CandidateRelease(version: semver, release: release, htmlURL: htmlURL)
            }
        }

        guard let best, best.version > currentSemVer else {
            return .upToDate(currentVersion: currentSemVer.description)
        }

        let dmgAsset = selectMacOSArm64DMG(
            from: best.release.assets,
            preferCommercial: preferCommercial
        )
        let dmgURL = dmgAsset.flatMap { URL(string: $0.browserDownloadURL) }
        let sha256SumsURL = best.release.assets
            .first(where: { $0.name == "SHA256SUMS" })
            .flatMap { URL(string: $0.browserDownloadURL) }
            .flatMap { isAllowedGitHubURL($0) ? $0 : nil }
        let info = MacAppUpdateInfo(
            version: best.version.description,
            tagName: best.release.tagName,
            publishedAt: best.release.publishedAt,
            releaseNotes: best.release.body ?? "",
            htmlURL: best.htmlURL,
            dmgAssetName: dmgAsset?.name,
            dmgDownloadURL: dmgURL,
            dmgSizeBytes: dmgAsset.map(\.size),
            sha256SumsURL: sha256SumsURL
        )
        return .updateAvailable(info)
    }

    private static func shouldReplace(
        currentBest: CandidateRelease?,
        candidateVersion: ReleaseSemVer,
        candidateTag: String
    ) -> Bool {
        guard let currentBest else { return true }
        if candidateVersion > currentBest.version {
            return true
        }
        if candidateVersion == currentBest.version {
            let candidateUnified = candidateTag.hasPrefix("v")
            let existingUnified = currentBest.release.tagName.hasPrefix("v")
            return candidateUnified && !existingUnified
        }
        return false
    }
}

public final class GitHubReleaseUpdateClient: Sendable {
    public typealias DataFetcher = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public static let maxResponseBytes = 2 * 1024 * 1024

    private let endpointURL: URL
    private let maxBytes: Int
    private let fetcher: DataFetcher

    public init(
        endpointURLString: String = GitHubReleaseUpdateSelector.defaultReleasesURLString,
        maxBytes: Int = GitHubReleaseUpdateClient.maxResponseBytes,
        fetcher: DataFetcher? = nil
    ) throws {
        guard let url = URL(string: endpointURLString),
              GitHubReleaseUpdateSelector.isAllowedGitHubURL(url)
        else {
            throw MacAppUpdateCheckError.invalidEndpointURL(endpointURLString)
        }
        endpointURL = url
        self.maxBytes = maxBytes
        self.fetcher = fetcher ?? Self.defaultFetcher
    }

    public func checkForUpdates(
        currentVersion: String,
        allowPrerelease: Bool = false
    ) async throws -> MacAppUpdateCheckResult {
        var request = URLRequest(url: endpointURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("TsubasaX-macOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await fetcher(request)
        } catch let err as MacAppUpdateCheckError {
            throw err
        } catch {
            throw MacAppUpdateCheckError.networkError(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw MacAppUpdateCheckError.networkError("无效的 HTTP 响应")
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw MacAppUpdateCheckError.httpError(statusCode: httpResponse.statusCode)
        }
        guard data.count <= maxBytes else {
            throw MacAppUpdateCheckError.responseTooLarge(maxBytes: maxBytes)
        }

        let releases: [GitHubReleaseRecord]
        do {
            releases = try JSONDecoder().decode([GitHubReleaseRecord].self, from: data)
        } catch {
            throw MacAppUpdateCheckError.decodeFailed(error.localizedDescription)
        }

        return try GitHubReleaseUpdateSelector.evaluate(
            releases: releases,
            currentVersion: currentVersion,
            allowPrerelease: allowPrerelease
        )
    }

    private static let defaultFetcher: DataFetcher = { request in
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }
}
