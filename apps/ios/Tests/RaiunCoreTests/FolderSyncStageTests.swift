import Foundation
import XCTest

@testable import RaiunCore

final class FolderSyncStageTests: XCTestCase {
  func testStageRequiresCompleteBoundedContentAndCleansUp() throws {
    XCTAssertThrowsError(try FolderSyncStage(expectedSize: -1))
    XCTAssertThrowsError(try FolderSyncStage(expectedSize: .max))
    let stage = try FolderSyncStage(expectedSize: 1)
    defer { try? stage.discard() }
    XCTAssertThrowsError(try stage.uploadURL())
    XCTAssertThrowsError(try stage.seal())
    XCTAssertThrowsError(try stage.append(Data([1, 2])))
    try stage.append(Data([0]))
    let result = try stage.seal()
    XCTAssertEqual(result.size, 1)
    XCTAssertEqual(
      result.sha256, "6e340b9cffb37a989ca544e6bb780a2c78901d3fb33738768511a30617afa01d")
    XCTAssertThrowsError(try stage.append(Data()))
    let url = try stage.uploadURL()
    try stage.discard()
    try stage.discard()
    XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    XCTAssertThrowsError(try stage.fingerprint())
  }

  func testRevocationStopsReadingAndSameSizeMutationCannotPublish() throws {
    let stage = try FolderSyncStage(expectedSize: 65_537)
    defer { try? stage.discard() }
    XCTAssertThrowsError(try stage.append(Data(repeating: 0, count: 65_537)))
    try stage.append(Data(repeating: 0, count: 65_536))
    try stage.append(Data([0]))
    try stage.seal()
    var consumed = 0
    XCTAssertThrowsError(
      try stage.read(
        requireCurrent: {
          if consumed > 0 { throw CancellationError() }
        }, consume: { consumed += $0.count }))
    XCTAssertEqual(consumed, 65_536)
    let writer = try FileHandle(forWritingTo: stage.uploadURL())
    try writer.write(contentsOf: Data([1]))
    try writer.close()
    XCTAssertThrowsError(try stage.uploadURL())
    XCTAssertThrowsError(try stage.read(requireCurrent: {}, consume: { _ in }))
  }

  func testCleanupNeverRemovesAReplacement() throws {
    let stage = try FolderSyncStage(expectedSize: 0)
    try stage.seal()
    let url = try stage.uploadURL()
    try FileManager.default.removeItem(at: url)
    try Data([42]).write(to: url, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: url) }
    XCTAssertThrowsError(try stage.discard())
    XCTAssertThrowsError(try stage.uploadURL())
    XCTAssertEqual(try Data(contentsOf: url), Data([42]))
  }
}
