import Darwin
import Foundation

// Stores node credentials for unsigned / ad-hoc macOS builds in an owner-only (0600) JSON file.
// macOS legacy login Keychain binds ACLs to the binary's CDHash, which changes on every unsigned
// release and breaks upgrades or triggers repeated password prompts.
public final class DesktopSecretFileStore: @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()
    private var loaded: [String: String]?

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func setSecret(_ value: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var map = loadLocked()
        if value.isEmpty {
            guard map.removeValue(forKey: account) != nil else { return }
        } else {
            map[account] = value
        }
        try persistLocked(map)
        loaded = map
    }

    public func getSecret(account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked()[account]
    }

    public func deleteSecret(account: String) {
        lock.lock()
        defer { lock.unlock() }
        var map = loadLocked()
        guard map.removeValue(forKey: account) != nil else { return }
        if (try? persistLocked(map)) != nil {
            loaded = map
        }
    }

    private func loadLocked() -> [String: String] {
        if let loaded {
            return loaded
        }
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else {
            loaded = [:]
            return [:]
        }
        loaded = decoded
        return decoded
    }

    private func persistLocked(_ map: [String: String]) throws {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: dir.path)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(map)

        let tmpURL = dir.appendingPathComponent(".secrets.\(UUID().uuidString).tmp")
        try Self.writeAtomicOwnerOnly(payload, to: fileURL, tempURL: tmpURL)
    }

    private static func writeAtomicOwnerOnly(_ data: Data, to destination: URL, tempURL: URL) throws {
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var closed = false
        defer {
            if !closed {
                Darwin.close(fd)
            }
        }

        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var written = 0
                while written < rawBuffer.count {
                    let step = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                    if step < 0 {
                        if errno == EINTR { continue }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                    written += step
                }
            }
            if Darwin.fsync(fd) != 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            Darwin.close(fd)
            closed = true
            if Darwin.rename(tempURL.path, destination.path) != 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            if !closed {
                Darwin.close(fd)
                closed = true
            }
            Darwin.unlink(tempURL.path)
            throw error
        }
    }
}
