import Foundation
import RaiunCore
import XCTest

final class UploadStagingNativeTests: XCTestCase {
  func testImportedCopyHasCompleteProtectionAndDiscardPreservesPickedSource() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("native-upload-\(UUID().uuidString)", isDirectory: true)
      .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("picked-file.txt")
    let bytes = Data("synthetic picked file".utf8)
    try bytes.write(to: source)
    let staging = try UploadStaging(root: directory.appendingPathComponent("Uploads"))
    let copy = try await staging.importFile(
      from: source, accountID: UUID().uuidString, maximumBytes: Int64(bytes.count))
    XCTAssertEqual(try Data(contentsOf: copy.url), bytes)
    let attributes = try FileManager.default.attributesOfItem(atPath: copy.url.path)
    // FileManager returns an NSString, rather than the Swift protection wrapper.
    let value = try XCTUnwrap(attributes[.protectionKey], "Missing file protection attribute")
    let protection = try XCTUnwrap(
      value as? String, "Expected NSString protection, got \(type(of: value))")
    XCTAssertEqual(protection, FileProtectionType.complete.rawValue)
    XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    try staging.discard(copy)
    XCTAssertFalse(FileManager.default.fileExists(atPath: copy.url.path))
    XCTAssertEqual(try Data(contentsOf: source), bytes)
  }
}
