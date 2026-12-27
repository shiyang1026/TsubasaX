import Foundation
import TsubasaXCoreBridge
import TsubasaXShared

// Invokes the bundled `tsubasax-core` CLI subcommands as the desktop Go Core SSOT provider,
// throwing `CoreBridgeError.runtimeUnavailable` when the binary is absent so callers fall back cleanly.
public struct CoreCLISSOTRuntime: CoreRuntimeProvider {
    public let executableURL: URL
    public let timeoutSeconds: TimeInterval

    public init(executableURL: URL, timeoutSeconds: TimeInterval = 10) {
        self.executableURL = executableURL
        self.timeoutSeconds = timeoutSeconds
    }

    public func version() -> String {
        "tsubasax-core-cli"
    }

    public func coreVersion() -> String {
        "cli"
    }

    public func singBoxVersion() -> String {
        "cli"
    }

    public func deriveTsubasaPSK(password _: String) throws -> String {
        throw CoreBridgeError.runtimeUnavailable
    }

    public func validateSRS(data _: Data) throws {
        throw CoreBridgeError.runtimeUnavailable
    }

    public func ensureBaselineRulesets(directory _: String) throws -> String {
        throw CoreBridgeError.runtimeUnavailable
    }

    public func checkConfig(_: String) throws {
        throw CoreBridgeError.runtimeUnavailable
    }

    public func buildCoreProfileJSON(_ requestJSON: String) throws -> String {
        try runSubcommand("build-profile", input: Data(requestJSON.utf8))
    }

    public func buildDelayProbeProfileJSON(_ requestJSON: String) throws -> String {
        try runSubcommand("build-delay-probe", input: Data(requestJSON.utf8))
    }

    public func parseTsubasaURIJSON(_ raw: String) throws -> String {
        try runSubcommand("parse-uri", input: Data(raw.utf8))
    }

    public func parseTsubasaSubscriptionJSON(_ data: Data) throws -> String {
        try runSubcommand("parse-subscription", input: data)
    }

    public func validateTsubasaNodeJSON(_ nodeJSON: String) throws -> String {
        try runSubcommand("validate-node", input: Data(nodeJSON.utf8))
    }

    public func formatTsubasaURIJSON(_ nodeJSON: String) throws -> String {
        try runSubcommand("format-uri", input: Data(nodeJSON.utf8))
    }

    public func syncRulesetsJSON(_ requestJSON: String) throws -> String {
        try runSubcommand("ruleset-sync", input: Data(requestJSON.utf8), timeoutOverride: 90)
    }

    public func rulesetStatusJSON(_ requestJSON: String) throws -> String {
        try runSubcommand("ruleset-status", input: Data(requestJSON.utf8))
    }

    public func deleteRulesetJSON(_ requestJSON: String) throws -> String {
        try runSubcommand("ruleset-delete", input: Data(requestJSON.utf8))
    }

    public func deleteCustomRuleset(directory: String, tag: String) throws {
        struct DeleteInput: Encodable {
            let dir: String
            let tag: String
        }
        let payload = try JSONEncoder().encode(DeleteInput(dir: directory, tag: tag))
        _ = try runSubcommand("ruleset-delete", input: payload)
    }

    public func exportConfigBackupJSON(_ requestJSON: String) throws -> String {
        try runSubcommand("export-backup", input: Data(requestJSON.utf8))
    }

    public func validateConfigBackupJSON(_ backupJSON: String) throws -> String {
        try runSubcommand("validate-backup", input: Data(backupJSON.utf8))
    }

    public func readMemoryStats() -> MemoryStatsSnapshot {
        MemoryStatsSnapshot()
    }

    public func freeOSMemory() {}

    private func runSubcommand(
        _ subcommand: String,
        input: Data,
        timeoutOverride: TimeInterval? = nil
    ) throws -> String {
        #if os(macOS)
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw CoreBridgeError.runtimeUnavailable
        }
        let result = try executeProcess(
            subcommand: subcommand,
            input: input,
            timeout: timeoutOverride ?? timeoutSeconds
        )
        if result.status != 0 {
            let errText = TsubasaXLogging.redactText(
                String(data: result.stderr, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            )
            if result.status == 2, errText.lowercased().contains("unknown command") {
                throw CoreBridgeError.runtimeUnavailable
            }
            let fallbackMsg = "tsubasax-core \(subcommand) 退出码 \(result.status)"
            throw CoreBridgeError.coreFailure(errText.isEmpty ? fallbackMsg : errText)
        }
        guard let output = String(data: result.stdout, encoding: .utf8) else {
            throw CoreBridgeError.coreFailure("tsubasax-core \(subcommand) 输出非有效 UTF-8")
        }
        return output
        #else
        _ = subcommand
        _ = input
        throw CoreBridgeError.runtimeUnavailable
        #endif
    }

    #if os(macOS)
    private struct ProcessResult {
        let status: Int32
        let stdout: Data
        let stderr: Data
    }

    private func executeProcess(subcommand: String, input: Data, timeout: TimeInterval) throws -> ProcessResult {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = [subcommand]

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exited.signal()
        }

        do {
            try process.run()
        } catch {
            throw CoreBridgeError.runtimeUnavailable
        }

        let stdoutBox = LockedDataBox()
        let stderrBox = LockedDataBox()
        let stdinHandle = UncheckedFileHandle(stdinPipe.fileHandleForWriting)
        let stdoutHandle = UncheckedFileHandle(stdoutPipe.fileHandleForReading)
        let stderrHandle = UncheckedFileHandle(stderrPipe.fileHandleForReading)
        let ioGroup = DispatchGroup()
        let ioQueue = DispatchQueue.global(qos: .userInitiated)

        ioGroup.enter()
        ioQueue.async {
            defer { ioGroup.leave() }
            if !input.isEmpty {
                try? stdinHandle.value.write(contentsOf: input)
            }
            try? stdinHandle.value.close()
        }
        ioGroup.enter()
        ioQueue.async {
            defer { ioGroup.leave() }
            stdoutBox.set(stdoutHandle.value.readDataToEndOfFile())
        }
        ioGroup.enter()
        ioQueue.async {
            defer { ioGroup.leave() }
            stderrBox.set(stderrHandle.value.readDataToEndOfFile())
        }

        if exited.wait(timeout: .now() + max(0.5, timeout)) == .timedOut {
            process.terminate()
            _ = exited.wait(timeout: .now() + 1.0)
            _ = ioGroup.wait(timeout: .now() + 1.0)
            throw CoreBridgeError.coreFailure("tsubasax-core \(subcommand) 执行超时")
        }

        ioGroup.wait()
        return ProcessResult(
            status: process.terminationStatus,
            stdout: stdoutBox.get(),
            stderr: stderrBox.get()
        )
    }
    #endif
}

private struct UncheckedFileHandle: @unchecked Sendable {
    let value: FileHandle

    init(_ value: FileHandle) {
        self.value = value
    }
}

private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func set(_ data: Data) {
        lock.lock()
        storage = data
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
