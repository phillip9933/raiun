#if RAIUN_VAULT_LINKED
  import Foundation
  import XCTest

  @testable import Raiun

  final class VaultDownloadLeaseTests: XCTestCase {
    func testExclusiveVersionSlotPreservesOnlyMatchingPartialAndUnrelatedFiles() throws {
      let manager = FileManager.default
      let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try manager.createDirectory(
        at: root, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
      defer { try? manager.removeItem(at: root) }
      let key = String(repeating: "a", count: 64)
      let other = String(repeating: "b", count: 64)
      let sentinel = root.appendingPathComponent("unrelated.partial")
      try Data([99]).write(to: sentinel)
      XCTAssertThrowsError(try VaultDownloadLease(directory: root, key: "../bad"))
      let first = try VaultDownloadLease(directory: root, key: key)
      try Data([1, 2, 3]).write(to: first.checkpoint)
      try Data([4]).write(to: first.result)
      XCTAssertThrowsError(try VaultDownloadLease(directory: root, key: other))
      first.release()
      let second = try VaultDownloadLease(directory: root, key: key)
      XCTAssertEqual(try Data(contentsOf: second.checkpoint), Data([1, 2, 3]))
      XCTAssertFalse(manager.fileExists(atPath: second.result.path))
      second.release()
      let third = try VaultDownloadLease(directory: root, key: other)
      XCTAssertFalse(manager.fileExists(atPath: first.checkpoint.path))
      XCTAssertEqual(try Data(contentsOf: sentinel), Data([99]))
      third.release()
      try manager.createSymbolicLink(at: first.checkpoint, withDestinationURL: sentinel)
      XCTAssertThrowsError(try VaultDownloadLease(directory: root, key: other))
      XCTAssertEqual(try Data(contentsOf: sentinel), Data([99]))
    }
  }
#endif
