import Foundation
import RaiunCore
import XCTest

// Foundation excludes protection-class getters/setters on Simulator. Keep its
// filesystem tests active; an observed class must still be exactly Complete.
// https://github.com/swiftlang/swift-foundation/blob/511394753aa873fd390674301594b4bb8460a74b/Sources/FoundationEssentials/FileManager/FileManager%2BFiles.swift#L698
func assertCompleteFileProtectionIfObservable(
  _ attributes: [FileAttributeKey: Any], file: StaticString = #filePath, line: UInt = #line
) throws {
  #if targetEnvironment(simulator)
    if attributes[.protectionKey] == nil { return }
  #endif
  let value = try XCTUnwrap(
    attributes[.protectionKey], "Missing device file protection attribute", file: file, line: line)
  let protection = try XCTUnwrap(
    value as? String, "Expected NSString protection, got \(type(of: value))", file: file, line: line
  )
  XCTAssertEqual(protection, FileProtectionType.complete.rawValue, file: file, line: line)
}

func requirePhysicalFileProtectionTest() throws {
  #if targetEnvironment(simulator)
    throw XCTSkip(
      "Foundation excludes Simulator protection-class observation; physical-device Complete protection remains unverified."
    )
  #endif
}

final class UploadStagingNativeTests: XCTestCase {
  func testImportedCopyHasPrivatePermissionsAndDiscardPreservesPickedSource() async throws {
    try await exerciseImportedCopy()
  }

  func testImportedCopyReportsCompleteProtectionOnPhysicalDevice() async throws {
    try requirePhysicalFileProtectionTest()
    try await exerciseImportedCopy()
  }

  func testIndependentFoundationCompleteProtectionControls() throws {
    let directory = try workspace()
    let bytes = Data("synthetic Foundation protection control".utf8)
    let updated = directory.appendingPathComponent("set-attributes")
    try bytes.write(to: updated)
    try FileManager.default.setAttributes(
      [.protectionKey: FileProtectionType.complete], ofItemAtPath: updated.path)
    let created = directory.appendingPathComponent("create-attributes")
    XCTAssertTrue(
      FileManager.default.createFile(
        atPath: created.path, contents: bytes,
        attributes: [.protectionKey: FileProtectionType.complete]))
    let written = directory.appendingPathComponent("data-writing-option")
    try bytes.write(to: written, options: [.atomic, .completeFileProtection])
    for url in [updated, created, written] {
      XCTAssertEqual(try Data(contentsOf: url), bytes)
      let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
      let observed = attributes[.protectionKey] as? String ?? "absent or unrecognized"
      let evidence = XCTAttachment(string: "\(url.lastPathComponent): protectionKey=\(observed)")
      evidence.lifetime = .keepAlways
      add(evidence)
      try assertCompleteFileProtectionIfObservable(attributes)
    }
    // Success on Simulator establishes API execution and bytes only. It does not
    // establish encryption, class assignment or locked-device access behavior.
  }

  private func exerciseImportedCopy() async throws {
    let directory = try workspace()
    let source = directory.appendingPathComponent("picked-file.txt")
    let bytes = Data("synthetic picked file".utf8)
    try bytes.write(to: source)
    let staging = try UploadStaging(root: directory.appendingPathComponent("Uploads"))
    let copy = try await staging.importFile(
      from: source, accountID: UUID().uuidString, maximumBytes: Int64(bytes.count))
    XCTAssertEqual(try Data(contentsOf: copy.url), bytes)
    let attributes = try FileManager.default.attributesOfItem(atPath: copy.url.path)
    try assertCompleteFileProtectionIfObservable(attributes)
    XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    try staging.discard(copy)
    XCTAssertFalse(FileManager.default.fileExists(atPath: copy.url.path))
    XCTAssertEqual(try Data(contentsOf: source), bytes)
  }

  private func workspace() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("native-upload-\(UUID().uuidString)", isDirectory: true)
      .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    addTeardownBlock { try FileManager.default.removeItem(at: directory) }
    return directory
  }
}
