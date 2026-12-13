import Foundation
import XCTest

@testable import RaiunCore

final class FolderSyncLocalTests: XCTestCase {
  func testInventoryKeepsOccupiedNamesWithoutEnteringFoldersOrReadingSpecialFiles() throws {
    let root = try directory()
    try Data("abc".utf8).write(to: child("note.txt", at: root))
    try Data().write(to: child("empty.txt", at: root))
    let folder = try directory("nested", in: root)
    _ = try directory(".hidden folder", in: root)
    try Data([7]).write(to: child("inside.txt", at: folder))
    try Data([1]).write(to: child(".hidden", at: root))
    try Data([1]).write(to: child("provider.icloud", at: root))
    let outside = try directory()
    try Data([9]).write(to: child("outside.txt", at: outside))
    try FileManager.default.createSymbolicLink(
      at: child("link.txt", at: root), withDestinationURL: child("outside.txt", at: outside))
    try FileManager.default.createSymbolicLink(
      at: child("link folder", at: root), withDestinationURL: outside)
    try FileManager.default.linkItem(
      at: child("outside.txt", at: outside), to: child("hard link.txt", at: root))
    let oversized = child("large.txt", at: root)
    try Data().write(to: oversized)
    let handle = try FileHandle(forWritingTo: oversized)
    defer { try? handle.close() }
    try handle.truncate(atOffset: UInt64(FolderSyncReview.maximumFileBytes) + 1)

    let inventory = try FolderSyncLocal.inventory(at: root)
    XCTAssertTrue(inventory.complete)
    XCTAssertEqual(inventory.entries.count, 10)
    var files: [String: String] = [:]
    var unverified = Set<String>()
    var folders = Set<String>()
    for entry in inventory.entries {
      switch entry.value {
      case .file(let version): files[entry.name] = version.sha256
      case .unverified: unverified.insert(entry.name)
      case .nonFile: folders.insert(entry.name)
      case .missing: XCTFail("The inventory included a missing name")
      }
    }
    XCTAssertEqual(
      files,
      [
        "note.txt": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        "empty.txt": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
      ])
    XCTAssertEqual(folders, ["nested"])
    XCTAssertEqual(
      unverified,
      [
        ".hidden", ".hidden folder", "provider.icloud", "link.txt", "link folder", "hard link.txt",
        "large.txt",
      ])
  }

  func testInventoryRefusesToClaimAbsenceWhenEntryBoundIsExceeded() throws {
    let root = try directory()
    try Data().write(to: child("item", at: root))
    try Data().write(to: child(".hidden", at: root))
    XCTAssertThrowsError(try FolderSyncLocal.inventory(at: root, maximumEntries: 1)) {
      XCTAssertEqual($0 as? FolderSyncLocalError, .inventoryLimit)
    }
  }

  func testReadRequiresExactCurrentSpellingAndReviewedContent() throws {
    let root = try directory()
    let file = child("file.txt", at: root)
    let original = Data((0..<160_000).map { UInt8(truncatingIfNeeded: $0) })
    try original.write(to: file)
    let version = try fileVersion(at: root)
    XCTAssertEqual(
      try FolderSyncLocal.read(name: "file.txt", expected: version, at: root), original)
    XCTAssertThrowsError(try FolderSyncLocal.read(name: "FILE.txt", expected: version, at: root)) {
      XCTAssertEqual($0 as? FolderSyncLocalError, .sourceChanged)
    }
    try Data(repeating: 42, count: original.count).write(to: file)
    XCTAssertThrowsError(try FolderSyncLocal.read(name: "file.txt", expected: version, at: root)) {
      XCTAssertEqual($0 as? FolderSyncLocalError, .sourceChanged)
    }
    try FileManager.default.removeItem(at: file)
    let outside = try directory()
    let externalFile = child("outside.txt", at: outside)
    try original.write(to: externalFile)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: externalFile)
    XCTAssertThrowsError(try FolderSyncLocal.read(name: "file.txt", expected: version, at: root)) {
      XCTAssertEqual($0 as? FolderSyncLocalError, .sourceChanged)
    }
  }

  func testPublicationIsCreateOnlyAndChecksCompatibleNamesAndTraversal() throws {
    let root = try directory()
    let bytes = Data(repeating: 5, count: 160_000)
    try FolderSyncLocal.create(name: "Report.txt", bytes: bytes, at: root, requireCurrent: {})
    XCTAssertEqual(try Data(contentsOf: child("Report.txt", at: root)), bytes)
    for occupied in ["Report.txt", "report.txt", "Ｒeport.txt"] {
      XCTAssertThrowsError(
        try FolderSyncLocal.create(name: occupied, bytes: Data([1]), at: root, requireCurrent: {})
      ) { XCTAssertEqual($0 as? FolderSyncLocalError, .occupied) }
    }
    for invalid in ["../away", "a/b", "a%2Fb", ".hidden", "file.icloud", "file.vault", "file "] {
      XCTAssertThrowsError(
        try FolderSyncLocal.create(name: invalid, bytes: Data([1]), at: root, requireCurrent: {})
      ) { XCTAssertEqual($0 as? FolderSyncLocalError, .invalidName) }
    }
    let alternate = "Raiun server copy-Report.txt"
    try FolderSyncLocal.create(name: alternate, bytes: Data(), at: root, requireCurrent: {})
    XCTAssertEqual(try Data(contentsOf: child(alternate, at: root)), Data())
    XCTAssertEqual(try Data(contentsOf: child("Report.txt", at: root)), bytes)
    XCTAssertEqual(
      Set(try FileManager.default.contentsOfDirectory(atPath: root.path)),
      ["Report.txt", alternate])
  }

  func testRevokedAdmissionCleansActualPartialBytesAndKeepsOtherFiles() throws {
    let root = try directory()
    let bystander = child(".pending-existing", at: root)
    try Data([1]).write(to: bystander)
    let bytes = Data(repeating: 8, count: 150_000)
    XCTAssertThrowsError(
      try FolderSyncLocal.create(name: "incoming.bin", bytes: bytes, at: root) {
        for name in try FileManager.default.contentsOfDirectory(atPath: root.path)
        where name.hasPrefix(".pending-raiun-sync-") {
          let path = root.appendingPathComponent(name).path
          let attributes = try FileManager.default.attributesOfItem(atPath: path)
          if let size = attributes[.size] as? NSNumber, size.intValue > 0 {
            throw CancellationError()
          }
        }
      }
    ) { XCTAssertTrue($0 is CancellationError) }
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(atPath: root.path), [".pending-existing"])
    XCTAssertEqual(try Data(contentsOf: bystander), Data([1]))
  }

  func testOccupiedNameAppearingDuringWriteKeepsCompetingFile() throws {
    let root = try directory()
    let destination = child("incoming.bin", at: root)
    let competing = Data([3, 7, 1])
    XCTAssertThrowsError(
      try FolderSyncLocal.create(name: "incoming.bin", bytes: Data([1, 2]), at: root) {
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        if names.contains(where: { $0.hasPrefix(".pending-raiun-sync-") }),
          !names.contains("incoming.bin")
        {
          try competing.write(to: destination, options: .withoutOverwriting)
        }
      }
    ) { XCTAssertEqual($0 as? FolderSyncLocalError, .occupied) }
    XCTAssertEqual(try Data(contentsOf: destination), competing)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["incoming.bin"])
  }

  func testLineageRecognizesAncestorAndRejectsSymlinkRoot() throws {
    let root = try directory()
    let nested = try directory("nested", in: root)
    let other = try directory()
    let alias = child("alias", at: other)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
    let parentLineage = try FolderSyncLocal.lineage(of: root)
    let nestedLineage = try FolderSyncLocal.lineage(of: nested)
    XCTAssertNoThrow(try FolderSyncLocal.requireSameURL(root, root))
    XCTAssertThrowsError(try FolderSyncLocal.requireSameURL(root, nested)) {
      XCTAssertEqual($0 as? FolderBackupSourceError, .invalidFolder)
    }
    XCTAssertNotEqual(nestedLineage.first, parentLineage.first)
    XCTAssertTrue(nestedLineage.dropFirst().starts(with: parentLineage.dropFirst()))
    XCTAssertNotEqual(nestedLineage.last, parentLineage.last)
    XCTAssertNotEqual(try FolderSyncLocal.lineage(of: other).last, parentLineage.last)
    XCTAssertEqual(
      try FolderSyncLocal.lineage(of: alias.appendingPathComponent("nested", isDirectory: true)),
      nestedLineage)
    XCTAssertThrowsError(try FolderSyncLocal.lineage(of: alias)) {
      XCTAssertEqual($0 as? FolderBackupSourceError, .invalidFolder)
    }
  }

  func testSavedLineageRejectsReplacementAtSamePathEvenWithIdenticalFileBytes() throws {
    let parent = try directory()
    let root = try directory("Selected", in: parent)
    let moved = child("Moved", at: parent)
    let bytes = Data("reviewed bytes".utf8)
    try bytes.write(to: child("note.txt", at: root))
    let lineage = try FolderSyncLocal.lineage(of: root)
    let version = try fileVersion(at: root)
    XCTAssertEqual(
      try FolderSyncLocal.read(
        name: "note.txt", expected: version, at: root, expectedLineage: lineage),
      bytes)
    XCTAssertThrowsError(
      try FolderSyncLocal.inventory(at: root, expectedLineage: Array(lineage.dropFirst()))
    ) { XCTAssertEqual($0 as? FolderSyncLocalError, .sourceChanged) }

    try FileManager.default.moveItem(at: root, to: moved)
    _ = try directory("Selected", in: parent)
    try bytes.write(to: child("note.txt", at: root))
    let replacementLineage = try FolderSyncLocal.lineage(of: root)
    XCTAssertEqual(replacementLineage.last, lineage.last)
    XCTAssertNotEqual(replacementLineage.first, lineage.first)
    XCTAssertThrowsError(try FolderSyncLocal.inventory(at: root, expectedLineage: lineage)) {
      XCTAssertEqual($0 as? FolderSyncLocalError, .sourceChanged)
    }
    XCTAssertThrowsError(
      try FolderSyncLocal.read(
        name: "note.txt", expected: version, at: root, expectedLineage: lineage)
    ) { XCTAssertEqual($0 as? FolderSyncLocalError, .sourceChanged) }
    XCTAssertThrowsError(
      try FolderSyncLocal.create(
        name: "incoming.bin", bytes: bytes, at: root, expectedLineage: lineage, requireCurrent: {})
    ) { XCTAssertEqual($0 as? FolderSyncLocalError, .sourceChanged) }
    for folder in [root, moved] {
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["note.txt"])
      XCTAssertEqual(try Data(contentsOf: child("note.txt", at: folder)), bytes)
    }
  }

  func testDirectoryReplacedDuringCreateKeepsBothFoldersFreeOfStagedBytes() throws {
    let parent = try directory()
    let root = try directory("Selected", in: parent)
    let moved = child("Moved", at: parent)
    let lineage = try FolderSyncLocal.lineage(of: root)
    let bytes = Data(repeating: 4, count: 150_000)
    var replaced = false
    XCTAssertThrowsError(
      try FolderSyncLocal.create(
        name: "incoming.bin", bytes: bytes, at: root, expectedLineage: lineage
      ) {
        guard !replaced else { return }
        for name in try FileManager.default.contentsOfDirectory(atPath: root.path)
        where name.hasPrefix(".pending-raiun-sync-") {
          let staged = try FileManager.default.attributesOfItem(atPath: child(name, at: root).path)
          if let size = staged[.size] as? NSNumber, size.intValue > 0 {
            try FileManager.default.moveItem(at: root, to: moved)
            _ = try directory("Selected", in: parent)
            replaced = true
          }
        }
      }
    ) { XCTAssertEqual($0 as? FolderBackupSourceError, .invalidFolder) }
    XCTAssertTrue(replaced)
    for folder in [root, moved] {
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }
  }

  func testHiddenProviderPlaceholderBlocksCompareAndCreateUnderLogicalName() throws {
    let root = try directory()
    let placeholder = child(".report.pdf.icloud", at: root)
    let marker = Data([7])
    try marker.write(to: placeholder)
    let remote = try XCTUnwrap(FolderSyncDecision.Remote(resourceID: "report-id", etag: "\"v1\""))
    let inventory = try FolderSyncLocal.inventory(at: root)
    let reviewed = try FolderSyncReview.compare(
      local: inventory,
      remote: .init(
        entries: [.init(name: "report.pdf", value: .file(remote))],
        complete: true), history: [])
    XCTAssertEqual(reviewed.map(\.name), ["report.pdf"])
    XCTAssertEqual(reviewed.map(\.value), [.awaitingVerification])
    for name in ["report.pdf", "Report.pdf"] {
      XCTAssertThrowsError(
        try FolderSyncLocal.create(name: name, bytes: Data([1]), at: root, requireCurrent: {})
      ) { XCTAssertEqual($0 as? FolderSyncLocalError, .occupied) }
    }
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(atPath: root.path), [".report.pdf.icloud"])
    XCTAssertEqual(try Data(contentsOf: placeholder), marker)

    try marker.write(to: child("report.pdf", at: root))
    let occupied = try FolderSyncLocal.inventory(at: root).entries
    XCTAssertEqual(occupied.map(\.name), ["report.pdf"])
    let existing = try XCTUnwrap(occupied.first)
    guard case .unverified = existing.value else {
      return XCTFail("The provider placeholder aliases an existing ordinary filename")
    }
    let version = try XCTUnwrap(
      FolderSyncDecision.Local(
        sha256: "ca358758f6d27e6cf45272937977a748fd88391db679ceda7dc7bf1f005ee879"))
    XCTAssertThrowsError(try FolderSyncLocal.read(name: "report.pdf", expected: version, at: root))
    {
      XCTAssertEqual($0 as? FolderSyncLocalError, .sourceChanged)
    }
  }

  func testEverySyncOperationRejectsBookmarkBoundToDifferentAccount() throws {
    let server = try XCTUnwrap(URL(string: "https://cloud.example.test"))
    let account = CloudAccount(id: "synthetic-account", server: server, displayName: "Synthetic")
    let encoded = try JSONSerialization.data(withJSONObject: [
      "version": 1, "accountID": "other-account", "server": account.server.absoluteString,
      "bookmark": Data([1]).base64EncodedString(),
    ])
    let source = try JSONDecoder().decode(FolderBackupSource.self, from: encoded)
    let version = try XCTUnwrap(FolderSyncDecision.Local(sha256: String(repeating: "0", count: 64)))
    let calls: [() throws -> Void] = [
      { _ = try source.syncInventory(account: account, expectedLineage: []) },
      {
        _ = try source.syncRead(
          name: "item", expected: version, account: account, expectedLineage: [])
      },
      {
        try source.syncCreate(
          name: "item", bytes: Data(), account: account, expectedLineage: [], requireCurrent: {})
      },
      { _ = try source.syncFolderLineage(account: account) },
    ]
    for call in calls {
      XCTAssertThrowsError(try call()) {
        XCTAssertEqual($0 as? FolderBackupSourceError, .wrongAccount)
      }
    }
  }

  private func fileVersion(at root: URL) throws -> FolderSyncDecision.Local {
    let entry = try XCTUnwrap(FolderSyncLocal.inventory(at: root).entries.first)
    guard case .file(let version) = entry.value else { throw FolderSyncLocalError.sourceChanged }
    return version
  }

  private func child(_ name: String, at root: URL) -> URL { root.appendingPathComponent(name) }

  private func directory(_ name: String = UUID().uuidString, in parent: URL? = nil) throws -> URL {
    let url = (parent ?? FileManager.default.temporaryDirectory)
      .appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    if parent == nil { addTeardownBlock { try FileManager.default.removeItem(at: url) } }
    return url
  }
}
