#if RAIUN_VAULT_LINKED
  import CryptoKit
  import Foundation
  import XCTest

  @testable import Raiun

  @MainActor
  final class OfflineVaultFileStoreTests: XCTestCase {
    func testAccountRemovalIsRepeatableAndPreservesOtherCiphertext() throws {
      let library = try fixtureLibrary()
      defer { try? FileManager.default.removeItem(at: library) }
      let first = UUID().uuidString
      let other = UUID().uuidString
      let removed = try fixtureAccount(first, library: library)
      let preserved = try fixtureAccount(other, library: library)

      let store = OfflineVaultFileStore(library: library, accountID: first)
      try store.removeAccount()
      try store.removeAccount()

      XCTAssertFalse(
        FileManager.default.fileExists(atPath: removed.deletingLastPathComponent().path))
      XCTAssertEqual(try Data(contentsOf: preserved), Data([1, 2, 3]))
    }

    func testAccountRemovalRefusesToFollowASymlink() throws {
      let library = try fixtureLibrary()
      defer { try? FileManager.default.removeItem(at: library) }
      let removedAccount = UUID().uuidString
      let other = try fixtureAccount(UUID().uuidString, library: library)
      let alias = accountDirectory(removedAccount, library: library)
      try FileManager.default.createSymbolicLink(
        at: alias, withDestinationURL: other.deletingLastPathComponent())

      let store = OfflineVaultFileStore(library: library, accountID: removedAccount)
      XCTAssertThrowsError(try store.removeAccount())
      XCTAssertEqual(try Data(contentsOf: other), Data([1, 2, 3]))
    }

    private func fixtureLibrary() throws -> URL {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString, isDirectory: true)
      let directory = root.appendingPathComponent("Offline vault files", isDirectory: true)
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      return root
    }

    private func fixtureAccount(_ account: String, library: URL) throws -> URL {
      let directory = accountDirectory(account, library: library)
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      let file = directory.appendingPathComponent("synthetic.sealed")
      try Data([1, 2, 3]).write(to: file)
      return file
    }

    private func accountDirectory(_ account: String, library: URL) -> URL {
      let digest = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
      return library.appendingPathComponent("Offline vault files", isDirectory: true)
        .appendingPathComponent(digest, isDirectory: true)
    }
  }
#endif
