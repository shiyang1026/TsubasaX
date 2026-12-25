import Foundation
import XCTest
@testable import TsubasaXDesktopCore

final class DesktopSecretFileStoreTests: XCTestCase {
    func testRoundtripEnforcesOwnerOnlyPermissionsAndHandlesDeletes() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tsubasax-secrets-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("secrets.json")
        let store = DesktopSecretFileStore(fileURL: fileURL)

        XCTAssertNil(store.getSecret(account: "node-a"))
        try store.setSecret("p@ss-1", account: "node-a")
        try store.setSecret("p@ss-2", account: "node-b")

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(mode, 0o600)

        let reopened = DesktopSecretFileStore(fileURL: fileURL)
        XCTAssertEqual(reopened.getSecret(account: "node-a"), "p@ss-1")
        XCTAssertEqual(reopened.getSecret(account: "node-b"), "p@ss-2")

        try reopened.setSecret("", account: "node-a")
        XCTAssertNil(reopened.getSecret(account: "node-a"))

        reopened.deleteSecret(account: "node-b")
        let finalCheck = DesktopSecretFileStore(fileURL: fileURL)
        XCTAssertNil(finalCheck.getSecret(account: "node-b"))
    }

    func testCorruptFileFallsBackWithoutCrashing() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tsubasax-corrupt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let fileURL = dir.appendingPathComponent("secrets.json")
        try Data("{not-valid-json".utf8).write(to: fileURL)

        let store = DesktopSecretFileStore(fileURL: fileURL)
        XCTAssertNil(store.getSecret(account: "any"))
        try store.setSecret("recovered", account: "any")
        XCTAssertEqual(DesktopSecretFileStore(fileURL: fileURL).getSecret(account: "any"), "recovered")
    }
}
