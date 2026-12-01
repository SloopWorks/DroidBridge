import CryptoKit
import Foundation
import XCTest
@testable import DroidAllyCore

final class CompanionBrokerInstallerTests: XCTestCase {
    private let brokerName = "DroidAllyCompanionBroker"
    private let bytes = Data("Complete source bytes".utf8)

    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func stage(in root: URL, content: Data? = nil, permissions: Int = 0o700) throws -> URL {
        let url = root.appendingPathComponent("staging-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: permissions])
        if let content { try content.write(to: url.appendingPathComponent(brokerName)) }
        return url
    }

    private var resources: [String: ADBPortableRuntime.File] {
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return [brokerName: .init(name: brokerName, sha256: digest, size: Int64(bytes.count))]
    }

    private var deadline: TimeInterval { ProcessInfo.processInfo.systemUptime + 5 }

    func testRecoversEmptyAndExactUnpublishedStages() async throws {
        let root = try root()
        for content in [nil, bytes] {
            let staged = try stage(in: root, content: content)
            let files = content == nil ? [staged] : [staged, staged.appendingPathComponent(brokerName)]
            let removed = await CompanionBrokerInstaller.recoverStage(staged, matching: resources, deadline: deadline) { paths, timeout in
                XCTAssertEqual(paths.map { $0.resolvingSymlinksInPath().path }, files.map { $0.resolvingSymlinksInPath().path })
                XCTAssertGreaterThan(timeout, 0)
                return false
            }
            XCTAssertTrue(removed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        }
    }

    func testPreservesUnknownTruncatedSymlinkHardLinkAndUnsafeStages() async throws {
        let root = try root()
        let truncated = try stage(in: root, content: Data(bytes.dropLast()))
        let unknown = try stage(in: root, content: bytes)
        try Data("foreign data".utf8).write(to: unknown.appendingPathComponent("other"))
        let unsafe = try stage(in: root, content: bytes, permissions: 0o755)
        let symlink = try stage(in: root)
        let hardlink = try stage(in: root)
        let original = root.appendingPathComponent("source")
        try bytes.write(to: original)
        try FileManager.default.createSymbolicLink(at: symlink.appendingPathComponent(brokerName), withDestinationURL: original)
        try FileManager.default.linkItem(at: original, to: hardlink.appendingPathComponent(brokerName))
        for staged in [unknown, truncated, symlink, hardlink, unsafe] {
            let removed = await CompanionBrokerInstaller.recoverStage(staged, matching: resources, deadline: deadline) { _, _ in
                XCTFail("Unsafe bytes must be preserved without inspecting process references")
                return false
            }
            XCTAssertFalse(removed)
            XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
        }
        XCTAssertEqual(try Data(contentsOf: original), bytes)
    }

    func testPreservesReferencedChangedAndExpiredStages() async throws {
        let root = try root()
        let referenced = try stage(in: root, content: bytes)
        let occupied = await CompanionBrokerInstaller.recoverStage(referenced, matching: resources, deadline: deadline) { _, _ in true }
        XCTAssertFalse(occupied)
        XCTAssertEqual(try Data(contentsOf: referenced.appendingPathComponent(brokerName)), bytes)

        let changed = try stage(in: root, content: bytes)
        let replacement = Data("New contents".utf8)
        let result = await CompanionBrokerInstaller.recoverStage(changed, matching: resources, deadline: deadline) { _, _ in
            try replacement.write(to: changed.appendingPathComponent(self.brokerName), options: .atomic)
            return false
        }
        XCTAssertFalse(result)
        XCTAssertEqual(try Data(contentsOf: changed.appendingPathComponent(brokerName)), replacement)

        let expired = try stage(in: root, content: bytes)
        let drained = await CompanionBrokerInstaller.recoverStage(expired, matching: resources, deadline: 0) { _, _ in
            XCTFail("An expired recovery must not inspect process references")
            return false
        }
        XCTAssertFalse(drained)
        XCTAssertEqual(try Data(contentsOf: expired.appendingPathComponent(brokerName)), bytes)
    }
}
