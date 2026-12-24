import Foundation
import XCTest

@testable import RaiunCore

final class FolderSyncLocalTests: XCTestCase {
  private let largeSize = Int64(FolderSyncReview.maximumFileBytes) + 1

  func testExpiredApprovalRemovesPartialBeforePublication() throws {
    let root = try directory()
    let name = "incoming.txt"
    XCTAssertThrowsError(
      try FolderSyncLocal.create(
        name: name, payload: .bytes(Data([42])), at: root, deadline: .now, requireCurrent: {})
    ) { XCTAssertEqual($0 as? FolderSyncPreview.Failure, .stale) }
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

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
    try sparseFile("large.txt", size: largeSize, at: root)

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
        "large.txt": "1003b1b5dc078189799a1216ce0f9fbcebb94e8b6b83c58c4b03345f07f94ced",
      ])
    XCTAssertEqual(folders, ["nested"])
    XCTAssertEqual(
      unverified,
      [
        ".hidden", ".hidden folder", "provider.icloud", "link.txt", "link folder", "hard link.txt",
      ])
  }

  func testLargeStageCanPublishWhilePreservingAndRehashingALargeOriginal() throws {
    let source = try directory()
    let destination = try directory()
    try sparseFile("source.bin", size: largeSize, at: source)
    try sparseFile("original.bin", size: largeSize + 1, at: destination)
    let expected = try fileVersion(at: source)
    let original = try fileVersion(at: destination)
    XCTAssertEqual(expected.size, largeSize)
    XCTAssertEqual(original.size, largeSize + 1)
    XCTAssertThrowsError(
      try FolderSyncLocal.read(name: "source.bin", expected: expected, at: source)
    ) { XCTAssertEqual($0 as? FolderSyncLocalError, .sourceChanged) }
    let stage = try FolderSyncLocal.stage(
      name: "source.bin", expected: expected, at: source, requireCurrent: {})
    defer { try? stage.discard() }
    XCTAssertEqual(stage.size, largeSize)
    let copy = "Raiun server copy-original.bin"
    try FolderSyncLocal.create(
      name: copy, payload: .stage(stage), at: destination, preserving: ("original.bin", original),
      requireCurrent: {})
    try FolderSyncLocal.verify(
      name: copy, expected: expected, at: destination, requireCurrent: {})
    try FolderSyncLocal.verify(
      name: "original.bin", expected: original, at: destination, requireCurrent: {})

    // Change the tail without changing size. An independent check cannot reuse the stage.
    let handle = try FileHandle(forWritingTo: child("source.bin", at: source))
    try handle.seek(toOffset: UInt64(largeSize - 1))
    try handle.write(contentsOf: Data([9]))
    try handle.close()
    XCTAssertThrowsError(
      try FolderSyncLocal.verify(
        name: "source.bin", expected: expected, at: source, requireCurrent: {})
    ) { XCTAssertEqual($0 as? FolderSyncLocalError, .sourceChanged) }
    XCTAssertEqual(try stage.fingerprint(), expected)
  }

  func testDamagedConflictStageLeavesOriginalAndNoServerCopyOrPartial() throws {
    let root = try directory()
    let originalName = "original.bin"
    let originalURL = child(originalName, at: root)
    let original = Data([1, 2, 3, 4])
    try original.write(to: originalURL)
    let expected = try fileVersion(at: root)

    let scratch = try directory()
    let stage = try FolderSyncStage(expectedSize: 4, directory: scratch)
    defer { try? stage.discard() }
    try stage.append(Data([4, 3, 2, 1]))
    let files = try FileManager.default.contentsOfDirectory(
      at: scratch, includingPropertiesForKeys: nil)
    let handle = try FileHandle(forWritingTo: XCTUnwrap(files.first))
    try handle.write(contentsOf: Data([5, 6, 7, 8]))
    try handle.close()
    try stage.seal()

    XCTAssertThrowsError(
      try FolderSyncLocal.create(
        name: "Raiun server copy-original.bin", payload: .stage(stage), at: root,
        preserving: (originalName, expected), requireCurrent: {})
    ) { XCTAssertEqual($0 as? FileDownloadError, .versionMismatch) }
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [originalName])
    XCTAssertEqual(try Data(contentsOf: originalURL), original)
  }

  func testCancelOrReplaceDuringLargePublicationCleansOnlyThePartial() throws {
    let root = try directory()
    let name = "incoming.bin"
    let originalName = "original.bin"
    let originalURL = child(originalName, at: root)
    let replacement = Data([7, 6, 5])
    try sparseFile(originalName, size: largeSize, at: root)
    let expected = try fileVersion(at: root)
    let stage = try FolderSyncLocal.stage(
      name: originalName, expected: expected, at: root, requireCurrent: {})
    defer { try? stage.discard() }
    XCTAssertThrowsError(
      try FolderSyncLocal.create(name: name, payload: .stage(stage), at: root) {
        if try self.containsWrittenPartial(root) { throw CancellationError() }
      }
    ) { XCTAssertTrue($0 is CancellationError) }
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [originalName])

    var replaced = false
    XCTAssertThrowsError(
      try FolderSyncLocal.create(
        name: name, payload: .stage(stage), at: root, preserving: (originalName, expected)
      ) {
        if !replaced, try self.containsWrittenPartial(root) {
          try replacement.write(to: originalURL, options: .atomic)
          replaced = true
        }
      }
    ) { XCTAssertEqual($0 as? FolderSyncLocalError, .sourceChanged) }
    XCTAssertTrue(replaced)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [originalName])
    XCTAssertEqual(try Data(contentsOf: originalURL), replacement)
  }

  func testLargeStagePublicationKeepsCommittedFileAfterAdmissionIsRevoked() throws {
    let source = try directory()
    let destination = try directory()
    let name = "item.bin"
    try sparseFile(name, size: largeSize, at: source)
    let expected = try fileVersion(at: source)
    let stage = try FolderSyncLocal.stage(
      name: name, expected: expected, at: source, requireCurrent: {})
    defer { try? stage.discard() }
    let published = child(name, at: destination)
    XCTAssertThrowsError(
      try FolderSyncLocal.create(name: name, payload: .stage(stage), at: destination) {
        if FileManager.default.fileExists(atPath: published.path) { throw CancellationError() }
      }
    ) { XCTAssertEqual($0 as? FolderSyncLocalError, .publicationUncertain) }
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [name])
    try FolderSyncLocal.verify(name: name, expected: expected, at: destination, requireCurrent: {})
  }

  func testInventoryRefusesToClaimAbsenceWhenEntryBoundIsExceeded() throws {
    let root = try directory()
    try Data().write(to: child("item", at: root))
    try Data().write(to: child(".hidden", at: root))
    XCTAssertThrowsError(try FolderSyncLocal.inventory(at: root, maximumEntries: 1)) {
      XCTAssertEqual($0 as? FolderSyncLocalError, .inventoryLimit)
    }
  }

  func testAutomaticSourceCannotBeReplacedWithAnIdenticalFile() throws {
    let root = try directory()
    let name = "edit.txt"
    let url = child(name, at: root)
    let bytes = Data("equal contents".utf8)
    try bytes.write(to: url)
    let entries = try FolderSyncLocal.inventory(at: root, observeFileIdentity: true).entries
    guard case .file(let observed) = try XCTUnwrap(entries.first).value else {
      return XCTFail("Expected an ordinary file")
    }
    try FolderSyncLocal.verify(name: name, expected: observed, at: root, requireCurrent: {})
    try bytes.write(to: url, options: .atomic)
    XCTAssertThrowsError(
      try FolderSyncLocal.stage(name: name, expected: observed, at: root, requireCurrent: {})
    ) { XCTAssertEqual($0 as? FolderSyncLocalError, .sourceChanged) }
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

  func testNestedLocationUsesExactFoldersAndRejectsAncestorReplacement() throws {
    let root = try directory()
    let parent = try directory("Parent", in: root)
    let leaf = try directory("Child", in: parent)
    let lineage = try FolderSyncLocal.lineage(of: root)
    let rootPath = FolderSyncPath()
    let parentID = try FolderSyncLocal.childIdentity(
      "Parent", at: root, expectedLineage: lineage, path: rootPath)
    let parentPath = try rootPath.appending(name: "Parent", localID: parentID, remoteID: "server-1")
    let leafID = try FolderSyncLocal.childIdentity(
      "Child", at: root, expectedLineage: lineage, path: parentPath)
    let leafPath = try parentPath.appending(name: "Child", localID: leafID, remoteID: "server-2")
    let target = try FolderSyncLocal.location(at: root, expectedLineage: lineage, path: leafPath)
    XCTAssertEqual(target.lineage.first, leafID)
    try FolderSyncLocal.create(
      name: "nested.txt", bytes: Data([3]), at: target.url, expectedLineage: target.lineage,
      verifyLocation: {
        try FolderSyncLocal.requireLocation(at: root, expectedLineage: lineage, path: leafPath)
      },
      requireCurrent: {})
    XCTAssertEqual(try Data(contentsOf: child("nested.txt", at: leaf)), Data([3]))
    XCTAssertFalse(FileManager.default.fileExists(atPath: child("nested.txt", at: root).path))

    let moved = child("Original parent", at: root)
    try FileManager.default.moveItem(at: parent, to: moved)
    let replacement = try directory("Parent", in: root)
    // Move the actual leaf back to the same lexical path. Its ID still matches, but the
    // ancestor no longer belongs to the reviewed chain.
    try FileManager.default.moveItem(
      at: child("Child", at: moved), to: child("Child", at: replacement))
    XCTAssertThrowsError(
      try FolderSyncLocal.location(at: root, expectedLineage: lineage, path: leafPath)
    ) { XCTAssertEqual($0 as? FolderSyncLocalError, .sourceChanged) }
    XCTAssertThrowsError(
      try FolderSyncLocal.create(
        name: "stale.txt", bytes: Data([8]), at: target.url, expectedLineage: target.lineage,
        verifyLocation: {
          try FolderSyncLocal.requireLocation(at: root, expectedLineage: lineage, path: leafPath)
        },
        requireCurrent: {})
    ) { XCTAssertEqual($0 as? FolderSyncLocalError, .sourceChanged) }
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: leaf.path), ["nested.txt"])
  }

  func testNestedFolderProbeRejectsAliasesAndNonExactNames() throws {
    let root = try directory()
    let original = try directory("Folder", in: root)
    let lineage = try FolderSyncLocal.lineage(of: root)
    let path = FolderSyncPath()
    try FileManager.default.createSymbolicLink(
      at: child("alias", at: root), withDestinationURL: original)
    _ = try directory(".hidden", in: root)
    for name in ["alias", "folder", ".hidden", "../Folder"] {
      XCTAssertThrowsError(
        try FolderSyncLocal.childIdentity(name, at: root, expectedLineage: lineage, path: path))
    }
    try Data().write(to: child(".Folder.icloud", at: root))
    XCTAssertThrowsError(
      try FolderSyncLocal.childIdentity("Folder", at: root, expectedLineage: lineage, path: path)
    ) { XCTAssertEqual($0 as? FolderSyncLocalError, .sourceChanged) }
  }

  func testCreateEmptyFolderReturnsVerifiedIdentityInTheReviewedParent() throws {
    let root = try directory()
    let parent = try directory("Parent", in: root)
    let lineage = try FolderSyncLocal.lineage(of: root)
    let path = try FolderSyncPath().appending(
      name: "Parent", localID: XCTUnwrap(FolderSyncLocal.lineage(of: parent).first),
      remoteID: "server-parent")
    let identity = try FolderSyncLocal.createEmptyFolder(
      name: "New folder", at: root, expectedLineage: lineage, path: path, requireCurrent: {})
    XCTAssertEqual(
      try FolderSyncLocal.childIdentity(
        "New folder", at: root, expectedLineage: lineage, path: path),
      identity)
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(atPath: child("New folder", at: parent).path), [])
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Parent"])

    let moved = child("Moved", at: root)
    try FileManager.default.moveItem(at: parent, to: moved)
    _ = try directory("Parent", in: root)
    XCTAssertThrowsError(
      try FolderSyncLocal.createEmptyFolder(
        name: "Stale folder", at: root, expectedLineage: lineage, path: path, requireCurrent: {})
    ) { XCTAssertEqual($0 as? FolderSyncLocalError, .sourceChanged) }
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), [])
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: moved.path), ["New folder"])
  }

  func testCreateEmptyFolderRefusesExistingAliasesAndInvalidNames() throws {
    let root = try directory()
    let lineage = try FolderSyncLocal.lineage(of: root)
    let existing = try directory("Report", in: root)
    let placeholder = child(".Letter.icloud", at: root)
    try Data([1]).write(to: placeholder)
    let symlink = child("Alias", at: root)
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: existing)
    for name in ["Report", "report", "Ｒeport", "Letter", "Alias"] {
      XCTAssertThrowsError(
        try FolderSyncLocal.createEmptyFolder(
          name: name, at: root, expectedLineage: lineage, path: .init(), requireCurrent: {})
      ) { XCTAssertEqual($0 as? FolderSyncLocalError, .occupied) }
    }
    for name in ["../away", ".hidden", "Raiun server copy-item"] {
      XCTAssertThrowsError(
        try FolderSyncLocal.createEmptyFolder(
          name: name, at: root, expectedLineage: lineage, path: .init(), requireCurrent: {})
      ) { XCTAssertEqual($0 as? FolderSyncLocalError, .invalidName) }
    }
    XCTAssertEqual(
      Set(try FileManager.default.contentsOfDirectory(atPath: root.path)),
      ["Report", ".Letter.icloud", "Alias"])
  }

  func testCreateEmptyFolderChecksAdmissionBeforeAndAfterCreation() throws {
    let root = try directory()
    let lineage = try FolderSyncLocal.lineage(of: root)
    XCTAssertThrowsError(
      try FolderSyncLocal.createEmptyFolder(
        name: "Revoked", at: root, expectedLineage: lineage, path: .init()
      ) { throw CancellationError() }
    ) { XCTAssertTrue($0 is CancellationError) }
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])

    let destination = child("New folder", at: root)
    XCTAssertThrowsError(
      try FolderSyncLocal.createEmptyFolder(
        name: "New folder", at: root, expectedLineage: lineage, path: .init()
      ) {
        if FileManager.default.fileExists(atPath: destination.path) { throw CancellationError() }
      }
    ) { XCTAssertEqual($0 as? FolderSyncLocalError, .publicationUncertain) }
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
  }

  func testCreateEmptyFolderRefusesToVerifyHiddenContentsAndLeavesThemInPlace() throws {
    let root = try directory()
    let lineage = try FolderSyncLocal.lineage(of: root)
    let destination = child("New folder", at: root)
    let marker = child(".marker", at: destination)
    XCTAssertThrowsError(
      try FolderSyncLocal.createEmptyFolder(
        name: "New folder", at: root, expectedLineage: lineage, path: .init()
      ) {
        if FileManager.default.fileExists(atPath: destination.path),
          !FileManager.default.fileExists(atPath: marker.path)
        {
          try Data([7]).write(to: marker, options: .withoutOverwriting)
        }
      }
    ) { XCTAssertEqual($0 as? FolderSyncLocalError, .publicationUncertain) }
    XCTAssertEqual(try Data(contentsOf: marker), Data([7]))
  }

  func testCreateEmptyFolderRefusesAReplacementDirectoryAtTheSameName() throws {
    let root = try directory()
    let lineage = try FolderSyncLocal.lineage(of: root)
    let destination = child("New folder", at: root)
    let moved = child("Moved", at: root)
    XCTAssertThrowsError(
      try FolderSyncLocal.createEmptyFolder(
        name: "New folder", at: root, expectedLineage: lineage, path: .init()
      ) {
        if FileManager.default.fileExists(atPath: destination.path),
          !FileManager.default.fileExists(atPath: moved.path)
        {
          try FileManager.default.moveItem(at: destination, to: moved)
          try FileManager.default.createDirectory(
            at: destination, withIntermediateDirectories: false)
        }
      }
    ) { XCTAssertEqual($0 as? FolderSyncLocalError, .publicationUncertain) }
    XCTAssertEqual(
      Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["New folder", "Moved"])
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
    let stage = try FolderSyncStage(expectedSize: 0)
    defer { try? stage.discard() }
    _ = try stage.seal()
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
      {
        _ = try source.syncStage(
          name: "item", expected: version, account: account, expectedLineage: [], requireCurrent: {}
        )
      },
      {
        try source.syncVerify(
          name: "item", expected: version, account: account, expectedLineage: [], requireCurrent: {}
        )
      },
      {
        try source.syncCreate(
          name: "item", stage: stage, account: account, expectedLineage: [], requireCurrent: {})
      },
      {
        _ = try source.syncCreateEmptyFolder(
          name: "child", account: account, expectedLineage: [], path: .init(), requireCurrent: {})
      },
      { _ = try source.syncFolderLineage(account: account) },
      {
        _ = try source.syncChildIdentity(
          name: "child", account: account, expectedLineage: [], path: .init())
      },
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

  private func sparseFile(_ name: String, size: Int64, at root: URL) throws {
    let url = child(name, at: root)
    try Data().write(to: url)
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.truncate(atOffset: UInt64(size))
  }

  private func containsWrittenPartial(_ root: URL) throws -> Bool {
    for name in try FileManager.default.contentsOfDirectory(atPath: root.path)
    where name.hasPrefix(".pending-raiun-sync-") {
      let attributes = try FileManager.default.attributesOfItem(atPath: child(name, at: root).path)
      if let size = attributes[.size] as? NSNumber, size.int64Value > 0 { return true }
    }
    return false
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
