import Foundation
import XCTest

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

#if canImport(FilesSnapshot)
  @testable import FilesSnapshot
#endif

final class FilesSnapshotTests: XCTestCase {
  func testPublishesAnImmutableFlatSnapshotIncludingAnEmptyFile() throws {
    try withStore { store, root in
      XCTAssertNil(try store.currentDomain())
      let bytes = Data([0x00, 0x01, 0xff, 0x02])
      let domain = try store.publish(files: [("empty.txt", Data()), ("image.bin", bytes)])
      let otherProcess = FilesSnapshot(root: root)
      XCTAssertEqual(try otherProcess.currentDomain(), domain)
      let entries = try otherProcess.entries(domain: domain)
      XCTAssertEqual(entries.map(\.name), ["empty.txt", "image.bin"])
      XCTAssertEqual(entries.map(\.size), [0, 4])
      XCTAssertEqual(Set(entries.map(\.id)).count, 2)
      XCTAssertEqual(entries.map(\.digest.count), [32, 32])
      XCTAssertEqual(try otherProcess.read(domain: domain, id: entries[0].id), Data())
      XCTAssertEqual(try otherProcess.read(domain: domain, id: entries[1].id), bytes)
      XCTAssertThrowsError(try otherProcess.read(domain: UUID(), id: entries[0].id))
      XCTAssertThrowsError(try otherProcess.read(domain: domain, id: UUID()))
    }
  }

  func testRetireRemovesAdmissionAndNeverAffectsNewGeneration() throws {
    try withStore { store, root in
      let first = try store.publish(files: [("example.txt", Data([1]))])
      let item = try XCTUnwrap(store.entries(domain: first).first)
      XCTAssertThrowsError(try store.retire(domain: UUID()))
      XCTAssertThrowsError(try store.publish(files: [("another.txt", Data([2]))])) {
        XCTAssertEqual($0 as? FilesSnapshot.Failure, .occupied)
      }
      let backing = location(root).appendingPathComponent("active").appendingPathComponent(
        item.id.uuidString)
      XCTAssertTrue(FileManager.default.fileExists(atPath: backing.path))
      try store.retire(domain: first)
      XCTAssertFalse(FileManager.default.fileExists(atPath: backing.path))
      XCTAssertNil(try store.currentDomain())
      XCTAssertThrowsError(try store.entries(domain: first))
      XCTAssertThrowsError(try store.read(domain: first, id: item.id))
      let second = try store.publish(files: [("example.txt", Data([2]))])
      XCTAssertNotEqual(second, first)
      XCTAssertThrowsError(try store.retire(domain: first))
      let current = try XCTUnwrap(store.entries(domain: second).first)
      XCTAssertNotEqual(current.id, item.id)
      XCTAssertEqual(try store.read(domain: second, id: current.id), Data([2]))
    }
  }

  func testRejectsSameSizeTamperingAndRetiresWhenManifestIsDamaged() throws {
    try withStore { store, root in
      let domain = try store.publish(files: [("example.txt", Data([1, 2, 3]))])
      let item = try XCTUnwrap(store.entries(domain: domain).first)
      let active = location(root).appendingPathComponent("active", isDirectory: true)
      let handle = try FileHandle(forWritingTo: active.appendingPathComponent(item.id.uuidString))
      try handle.write(contentsOf: Data([3, 2, 1]))
      try handle.close()
      XCTAssertThrowsError(try store.read(domain: domain, id: item.id))
      let manifest = active.appendingPathComponent("manifest.json")
      let writer = try FileHandle(forWritingTo: manifest)
      try writer.write(contentsOf: Data([0]))
      try writer.close()
      XCTAssertThrowsError(try store.entries(domain: domain))
      try store.retire(domain: domain)
      XCTAssertNil(try store.currentDomain())
    }
  }

  func testRetirementRetryCanCleanOnlyItsOwnWithdrawnDomain() throws {
    try withStore { store, root in
      let domain = try store.publish(files: [("example.txt", Data([1, 2, 3]))])
      let folder = location(root)
      let journal = folder.appendingPathComponent("retired", isDirectory: true)
      // Simulate a restart after the retirement rename and before cleanup.
      try FileManager.default.moveItem(
        at: folder.appendingPathComponent("active"), to: journal)
      XCTAssertNil(try store.currentDomain())
      XCTAssertThrowsError(try store.entries(domain: domain))
      XCTAssertThrowsError(try store.retire(domain: UUID()))
      XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
      try store.retire(domain: domain)
      XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    }
  }

  func testHandoffHoldsSharedAdmissionAndCannotDeliverAfterRetirement() throws {
    try withStore { store, root in
      let domain = try store.publish(files: [("example.bin", Data([1]))])
      let item = try XCTUnwrap(store.entries(domain: domain).first)
      let writer = FilesSnapshot(root: root)
      var delivered = false
      try store.deliver(domain: domain) {
        XCTAssertEqual(try store.read(domain: domain, id: item.id), Data([1]))
        XCTAssertThrowsError(try writer.retire(domain: domain)) {
          XCTAssertEqual($0 as? FilesSnapshot.Failure, .busy)
        }
        delivered = true
      }
      XCTAssertTrue(delivered)
      try writer.retire(domain: domain)
      XCTAssertThrowsError(
        try store.deliver(domain: domain) { XCTFail("Delivered retired content") })
    }
  }

  func testCancelledPublicationDoesNotAdmitAGeneration() async throws {
    let root = try makeContainer()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = FilesSnapshot(root: root)
    let writer = Task.detached {
      withUnsafeCurrentTask { $0?.cancel() }
      return try store.publish(files: [("never-visible.txt", Data([1, 2, 3]))])
    }
    do {
      _ = try await writer.value
      XCTFail("A cancelled publisher admitted a snapshot")
    } catch is CancellationError {}
    XCTAssertNil(try store.currentDomain())
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: location(root).appendingPathComponent("staging").path))
  }

  func testRejectsNamesThatAliasAndFilesAboveTheBudgets() throws {
    try withStore { store, _ in
      for names in [
        ["../previous.txt"], ["sub/name"], ["file\\alias"], ["."], [".."],
        ["Report.txt", "report.TXT"], ["café.txt", "cafe\u{301}.txt"], ["bad\0name"],
      ] {
        XCTAssertThrowsError(try store.publish(files: names.map { ($0, Data()) })) {
          XCTAssertEqual($0 as? FilesSnapshot.Failure, .invalidName)
        }
      }
      let maximum = 16 * 1_024 * 1_024
      let maximumBytes = Data(repeating: 0, count: maximum)
      for files in [
        [("over.bin", Data(repeating: 0, count: maximum + 1))],
        (0..<9).map({ ("\($0).bin", maximumBytes) }), (0..<21).map({ ("\($0).bin", Data()) }),
      ] {
        XCTAssertThrowsError(try store.publish(files: files)) {
          XCTAssertEqual($0 as? FilesSnapshot.Failure, .limitExceeded)
        }
      }
      XCTAssertNil(try store.currentDomain())
    }
  }

  func testSymlinkAndHardLinkMembersCannotReadExternalBytes() throws {
    try withStore { store, root in
      let bytes = Data([9, 8, 7])
      let domain = try store.publish(files: [("example.txt", bytes)])
      let item = try XCTUnwrap(store.entries(domain: domain).first)
      let active = location(root).appendingPathComponent("active")
      let blob = active.appendingPathComponent(item.id.uuidString)
      let outside = root.appendingPathComponent("outside")
      try bytes.write(to: outside)
      try FileManager.default.linkItem(at: blob, to: root.appendingPathComponent("hardlink"))
      XCTAssertThrowsError(try store.read(domain: domain, id: item.id))
      try FileManager.default.removeItem(at: blob)
      try FileManager.default.createSymbolicLink(at: blob, withDestinationURL: outside)
      XCTAssertThrowsError(try store.read(domain: domain, id: item.id))
      try store.retire(domain: domain)
      XCTAssertEqual(try Data(contentsOf: outside), bytes)
    }
  }

  func testRejectsASymlinkContainerAndAnAliasedStoreRoot() throws {
    try withStore { store, root in
      let target = root.appendingPathComponent("real", isDirectory: true)
      try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
      let alias = root.appendingPathComponent("alias")
      try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
      XCTAssertThrowsError(try FilesSnapshot(root: alias).publish(files: [("x", Data())]))
      try FileManager.default.createSymbolicLink(at: location(root), withDestinationURL: target)
      XCTAssertThrowsError(try store.publish(files: [("x", Data())]))
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
    }
  }

  func testInterruptedStagingIsRecoveredAndExclusiveLockRefusesReentry() throws {
    try withStore { store, root in
      let original = try store.publish(files: [("before.txt", Data())])
      try store.retire(domain: original)
      let path = location(root)
      let stage = path.appendingPathComponent("staging", isDirectory: true)
      try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
      try Data([9]).write(to: stage.appendingPathComponent(UUID().uuidString))
      let fence = open(path.path, O_RDONLY | O_DIRECTORY)
      XCTAssertGreaterThanOrEqual(fence, 0)
      defer { _ = close(fence) }
      XCTAssertEqual(flock(fence, LOCK_EX | LOCK_NB), 0)
      XCTAssertThrowsError(try store.currentDomain()) {
        XCTAssertEqual($0 as? FilesSnapshot.Failure, .busy)
      }
      XCTAssertThrowsError(try store.publish(files: [("before.txt", Data())])) {
        XCTAssertEqual($0 as? FilesSnapshot.Failure, .busy)
      }
      XCTAssertEqual(flock(fence, LOCK_UN), 0)
      let current = try store.publish(files: [("after.txt", Data())])
      XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
      XCTAssertEqual(try store.entries(domain: current).map(\.name), ["after.txt"])
    }
  }

  private func location(_ root: URL) -> URL {
    root.appendingPathComponent("RaiunFilesSnapshot", isDirectory: true)
  }

  private func withStore(_ body: (FilesSnapshot, URL) throws -> Void) throws {
    let root = try makeContainer()
    defer { try? FileManager.default.removeItem(at: root) }
    try body(FilesSnapshot(root: root), root)
  }

  private func makeContainer() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("files-snapshot-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return root
  }
}
