import Darwin
import Foundation

public enum AtomicFileStore {
    public static func writeAtomic(_ data: Data, to destination: URL, fileManager: FileManager = .default) throws {
        let parent = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)

        let tmpURL = parent.appendingPathComponent(".\(destination.lastPathComponent).tmp.\(UUID().uuidString)")
        do {
            try data.write(to: tmpURL, options: [.withoutOverwriting])
            fsyncFile(at: tmpURL)
            // POSIX rename atomically replaces existing files or creates new ones without TOCTOU races.
            guard rename(tmpURL.path, destination.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            try? fileManager.removeItem(at: tmpURL)
            throw error
        }
    }

    public static func encodeAndWriteAtomic(
        _ value: some Encodable,
        to destination: URL,
        encoder: JSONEncoder = makeDefaultEncoder(),
        fileManager: FileManager = .default
    ) throws {
        let data = try encoder.encode(value)
        try writeAtomic(data, to: destination, fileManager: fileManager)
    }

    public static func readAndDecode<T: Decodable>(
        _ type: T.Type,
        from source: URL,
        decoder: JSONDecoder = makeDefaultDecoder()
    ) throws -> T {
        let data = try Data(contentsOf: source)
        return try decoder.decode(type, from: data)
    }

    public static func makeDefaultEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }

    public static func makeDefaultDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        // Accept both whole-second ISO-8601 and Go time.Time RFC3339Nano fractional-second timestamps.
        dec.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw) {
                return date
            }
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 date: \(raw)"
            )
        }
        return dec
    }

    private static func fsyncFile(at url: URL) {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return }
        _ = fsync(fd)
        close(fd)
    }
}

public struct AppConfigLoadResult: Sendable {
    public let config: AppConfig
    public let recoveredFromBackup: Bool
    public let warningMessage: String?

    public init(config: AppConfig, recoveredFromBackup: Bool = false, warningMessage: String? = nil) {
        self.config = config
        self.recoveredFromBackup = recoveredFromBackup
        self.warningMessage = warningMessage
    }
}

public final class AppConfigStore: @unchecked Sendable {
    private let configURL: URL
    private let lastGoodURL: URL
    private let fileManager: FileManager
    private let defaultConfigFactory: @Sendable () -> AppConfig

    public init(
        configURL: URL,
        lastGoodURL: URL,
        fileManager: FileManager = .default,
        defaultConfig: @escaping @Sendable () -> AppConfig = { AppConfig() }
    ) {
        self.configURL = configURL
        self.lastGoodURL = lastGoodURL
        self.fileManager = fileManager
        defaultConfigFactory = defaultConfig
    }

    public func load() -> AppConfigLoadResult {
        if let primary = try? AtomicFileStore.readAndDecode(AppConfig.self, from: configURL) {
            let result = primary.migrated()
            if result.didMigrate {
                try? save(result.config)
            }
            return AppConfigLoadResult(config: result.config)
        }
        if fileManager.fileExists(atPath: lastGoodURL.path),
           let backup = try? AtomicFileStore.readAndDecode(AppConfig.self, from: lastGoodURL)
        {
            let migrated = backup.migrated().config
            try? save(migrated)
            return AppConfigLoadResult(
                config: migrated,
                recoveredFromBackup: true,
                warningMessage: "主配置文件损坏，已自动回滚至上一次可用的备份配置"
            )
        }
        if fileManager.fileExists(atPath: configURL.path) {
            return AppConfigLoadResult(
                config: defaultConfigFactory(),
                recoveredFromBackup: false,
                warningMessage: "本地配置文件损坏且无可用备份，已重置为默认配置"
            )
        }
        return AppConfigLoadResult(config: defaultConfigFactory())
    }

    public func save(_ config: AppConfig) throws {
        try AtomicFileStore.encodeAndWriteAtomic(config, to: configURL, fileManager: fileManager)
    }

    public func markLastGood(_ config: AppConfig) throws {
        try AtomicFileStore.encodeAndWriteAtomic(config, to: lastGoodURL, fileManager: fileManager)
    }

    public func removeAll() {
        try? fileManager.removeItem(at: configURL)
        try? fileManager.removeItem(at: lastGoodURL)
    }
}
