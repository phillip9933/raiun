import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class AccountAccentStorageTests: XCTestCase {
  func testOverridesReloadAndResetIndependentlyByAccount() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let preferences = AccountAccentStorage(directory: directory)

    XCTAssertNil(try preferences.read(for: "account-1"))
    try preferences.write(.amber, for: "account-1")
    try preferences.write(.forest, for: "account-2")
    let reopened = AccountAccentStorage(directory: directory)
    XCTAssertEqual(try reopened.read(for: "account-1"), .amber)
    XCTAssertEqual(try reopened.read(for: "account-2"), .forest)

    try reopened.write(nil, for: "account-1")
    try reopened.write(nil, for: "account-1")
    XCTAssertNil(try preferences.read(for: "account-1"))
    XCTAssertEqual(try preferences.read(for: "account-2"), .forest)
  }

  func testDamagedValueIsReportedAndCanBeReplaced() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let preferences = AccountAccentStorage(directory: directory)
    try preferences.write(.teal, for: "account")
    let entries = try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: [])
    XCTAssertEqual(entries.count, 1)
    try Data("unknown".utf8).write(to: XCTUnwrap(entries.first))

    XCTAssertThrowsError(try preferences.read(for: "account"))
    try preferences.write(.blue, for: "account")
    XCTAssertEqual(try preferences.read(for: "account"), .blue)
  }
}
