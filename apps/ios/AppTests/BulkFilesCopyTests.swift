import Foundation
import RaiunCore
import Synchronization
import XCTest

@testable import Raiun

@MainActor
final class BulkFilesCopyTests: XCTestCase {
  func testCopiesExactBinaryAndEmptyBytesWithoutOverwritingOrLeavingAStage() async throws {
    let folder = try fixtureFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let provider = provider()
    let destination = try OCNoteExport.OrdinaryDestination(folder: folder, provider: provider)
    let original = Data([0x00, 0x89, 0xff, 0x00])
    try destination.save(original, name: "Binary.dat", provider: provider, requireCurrent: {})
    try destination.save(Data(), name: "Empty.dat", provider: provider, requireCurrent: {})
    XCTAssertThrowsError(
      try destination.save(Data([1]), name: "Binary.dat", provider: provider, requireCurrent: {})
    ) {
      XCTAssertEqual($0 as? OCNoteExportError, .destinationExists)
    }
    XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("Binary.dat")), original)
    XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("Empty.dat")), Data())
    XCTAssertEqual(try names(in: folder), ["Binary.dat", "Empty.dat"])
  }

  func testAReplacedDestinationCannotReceiveAnyBytes() async throws {
    let parent = try fixtureFolder()
    defer { try? FileManager.default.removeItem(at: parent) }
    let folder = parent.appendingPathComponent("selected", isDirectory: true)
    let moved = parent.appendingPathComponent("moved", isDirectory: true)
    let manager = FileManager.default
    try manager.createDirectory(at: folder, withIntermediateDirectories: false)
    let provider = provider()
    let destination = try OCNoteExport.OrdinaryDestination(folder: folder, provider: provider)
    try manager.moveItem(at: folder, to: moved)
    try manager.createDirectory(at: folder, withIntermediateDirectories: false)
    XCTAssertThrowsError(
      try destination.save(Data([1]), name: "A.txt", provider: provider, requireCurrent: {})
    ) {
      XCTAssertEqual($0 as? OCNoteExportError, .invalidFolder)
    }
    XCTAssertEqual(try names(in: folder), [])
    XCTAssertEqual(try names(in: moved), [])
  }

  func testRevocationDuringProviderWriteCleansTheStageAndDoesNotPublish() async throws {
    let folder = try fixtureFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let provider = provider()
    let destination = try OCNoteExport.OrdinaryDestination(folder: folder, provider: provider)
    let lease = BulkFilesCopyLease()
    let sawStage = Mutex(false)
    XCTAssertThrowsError(
      try destination.save(Data(repeating: 0xaa, count: 65_536), name: "A.bin", provider: provider)
      {
        if try FileManager.default.contentsOfDirectory(atPath: folder.path).contains(where: {
          $0.hasSuffix(".partial")
        }) {
          sawStage.withLock { $0 = true }
          lease.revoke()
        }
        try lease.requireCurrent()
      }
    ) {
      XCTAssertTrue($0 is CancellationError)
    }
    XCTAssertTrue(sawStage.withLock { $0 })
    XCTAssertEqual(try names(in: folder), [])
  }

  func testAChangedCoordinatorResultIsUncertainAndTheBatchDoesNotReplay() async throws {
    let folder = try fixtureFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let normal = provider()
    let uncertain = OCNoteExport.Provider(
      startAccess: { _ in true }, stopAccess: { _ in },
      coordinate: { folder, accessor in
        accessor(folder)
        return false
      })
    let destination = try OCNoteExport.OrdinaryDestination(folder: folder, provider: normal)
    let bytes = Data([0x00, 0xff])
    try bytes.write(to: folder.appendingPathComponent("Existing.bin"))
    let items = ["Existing.bin", "Copied.bin", "Uncertain.bin", "Later.bin"].map(item)
    var reported: [BulkFilesCopyOutcome] = []
    await BulkFilesCopyRun.execute(
      items, requireCurrent: {},
      save: { item in
        do {
          try destination.save(
            bytes, name: item.name, provider: item.name == "Uncertain.bin" ? uncertain : normal,
            requireCurrent: {})
          return .saved
        } catch { return .forExportFailure(error) }
      }, report: { _, outcome in reported.append(outcome) })
    XCTAssertEqual(reported, [.occupied, .saved, .uncertain])
    XCTAssertEqual(try names(in: folder), ["Copied.bin", "Existing.bin", "Uncertain.bin"])
  }

  func testCancelledRunDoesNotBeginAnotherFile() async {
    let items = [item("A.txt"), item("B.txt")]
    let operation = Task {
      var reported: [BulkFilesCopyOutcome] = []
      await BulkFilesCopyRun.execute(
        items, requireCurrent: {},
        save: { item in
          XCTAssertEqual(item.name, "A.txt")
          withUnsafeCurrentTask { $0?.cancel() }
          return .saved
        }, report: { _, outcome in reported.append(outcome) })
      return reported
    }
    let reported = await operation.value
    XCTAssertEqual(reported, [.saved])
  }

  private func names(in folder: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
  }

  private func fixtureFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("files-copy-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    return folder
  }

  private func provider() -> OCNoteExport.Provider {
    OCNoteExport.Provider(
      startAccess: { _ in true }, stopAccess: { _ in },
      coordinate: { folder, accessor in
        accessor(folder)
        return true
      })
  }

  private func item(_ name: String) -> CloudItem {
    let parent = URL(string: "https://cloud.example.test/dav/spaces/source/")!
    return CloudItem(
      id: name, name: name, url: parent.appendingPathComponent(name), isFolder: false,
      size: 2, modifiedAt: nil, etag: "\"test-v1\"")
  }
}
