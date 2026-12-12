import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class BrowserFolderPreferencesTests: XCTestCase {
  @MainActor
  func testLayoutAndSortPersistIndependentlyAndResetOnlyThatFolder() async throws {
    try withDefaults { defaults in
      let first = try scope(folderID: "documents")
      let second = try scope(folderID: "photos")
      let size = BrowserFolderSort(criterion: .size, ascending: false)
      defaults.set(BrowserFileLayout.condensed.rawValue, forKey: BrowserFileLayout.storageKey)

      let settings = BrowserFolderPreferences(defaults: defaults)
      settings.set(BrowserFolderDisplayOverrides(layout: .tiles), for: first)
      XCTAssertEqual(settings.overrides(for: first).layout, .tiles)
      XCTAssertNil(settings.overrides(for: first).sort)

      settings.set(BrowserFolderDisplayOverrides(layout: .tiles, sort: size), for: first)
      settings.set(BrowserFolderDisplayOverrides(sort: size), for: second)
      let reopened = BrowserFolderPreferences(defaults: defaults)
      XCTAssertEqual(
        reopened.overrides(for: first), BrowserFolderDisplayOverrides(layout: .tiles, sort: size))
      XCTAssertEqual(reopened.overrides(for: second), BrowserFolderDisplayOverrides(sort: size))

      reopened.set(BrowserFolderDisplayOverrides(), for: first)
      let afterReset = BrowserFolderPreferences(defaults: defaults)
      XCTAssertTrue(afterReset.overrides(for: first).isEmpty)
      XCTAssertEqual(afterReset.overrides(for: second).sort, size)
      XCTAssertEqual(
        defaults.string(forKey: BrowserFileLayout.storageKey), BrowserFileLayout.condensed.rawValue)
    }
  }

  @MainActor
  func testAccountInstanceSpaceAndFolderEachIsolateOverrides() async throws {
    try withDefaults { defaults in
      let settings = BrowserFolderPreferences(defaults: defaults)
      let root = try scope(folderID: "root")
      settings.set(BrowserFolderDisplayOverrides(layout: .condensed), for: root)

      let replacement = try scope(accountID: "replacement-account", folderID: "root")
      let otherSpace = try scope(spaceID: "project", folderID: "root")
      let child = try scope(folderID: "child")
      XCTAssertTrue(settings.overrides(for: replacement).isEmpty)
      XCTAssertTrue(settings.overrides(for: otherSpace).isEmpty)
      XCTAssertTrue(settings.overrides(for: child).isEmpty)
      XCTAssertEqual(settings.overrides(for: root).layout, .condensed)
    }
  }

  @MainActor
  func testStoredIdentityOmitsIdentifiersPathsAndNames() async throws {
    try withDefaults { defaults in
      let accountID = "synthetic-account-identifier"
      let space = fixtureSpace(id: "synthetic-space-identifier")
      let folderID = "synthetic-folder-identifier"
      let scope = try XCTUnwrap(
        BrowserFolderPreferenceScope(accountID: accountID, space: space, folderID: folderID))
      let settings = BrowserFolderPreferences(defaults: defaults)
      settings.set(BrowserFolderDisplayOverrides(layout: .tiles), for: scope)
      let records = try XCTUnwrap(
        defaults.array(forKey: BrowserFolderPreferences.storageKey) as? [[String: String]])
      let record = try XCTUnwrap(records.first)
      let key = try XCTUnwrap(record["key"])
      XCTAssertEqual(key.utf8.count, 64)
      let data = try PropertyListSerialization.data(
        fromPropertyList: records, format: .xml, options: 0)
      let serialized = String(decoding: data, as: UTF8.self)
      for privateValue in [accountID, space.id, folderID, space.name, space.davRoot.absoluteString]
      {
        XCTAssertFalse(serialized.contains(privateValue))
      }

      let ambiguousFirst = try self.scope(accountID: "ab", spaceID: "c", folderID: "def")
      let ambiguousSecond = try self.scope(accountID: "a", spaceID: "bc", folderID: "def")
      XCTAssertNotEqual(ambiguousFirst, ambiguousSecond)
    }
  }

  @MainActor
  func testCapacityEvictsLeastRecentlyCustomizedAndResetDoesNotTakeSpace() async throws {
    try withDefaults { defaults in
      let settings = BrowserFolderPreferences(defaults: defaults)
      let scopes = try (0...256).map { try scope(folderID: "folder-\($0)") }
      let override = BrowserFolderDisplayOverrides(layout: .tiles)
      for scope in scopes.dropLast() { settings.set(override, for: scope) }
      settings.set(override, for: scopes[0])
      settings.set(override, for: scopes[256])

      let reopened = BrowserFolderPreferences(defaults: defaults)
      XCTAssertEqual(reopened.overrides(for: scopes[0]), override)
      XCTAssertTrue(reopened.overrides(for: scopes[1]).isEmpty)
      XCTAssertEqual(reopened.overrides(for: scopes[256]), override)
      XCTAssertEqual(defaults.array(forKey: BrowserFolderPreferences.storageKey)?.count, 256)

      reopened.set(BrowserFolderDisplayOverrides(), for: scopes[0])
      XCTAssertEqual(defaults.array(forKey: BrowserFolderPreferences.storageKey)?.count, 255)
    }
  }

  func testOnlyKnownPersonalAndProjectSpacesWithCompleteIdentifiersAreEligible() throws {
    XCTAssertNotNil(try scope(folderID: "folder"))
    XCTAssertNotNil(
      BrowserFolderPreferenceScope(
        accountID: "account",
        space: fixtureSpace(id: "project", isPersonal: false, isProject: true),
        folderID: "folder"))
    XCTAssertNil(
      BrowserFolderPreferenceScope(
        accountID: "account", space: fixtureSpace(id: "unknown", isPersonal: nil),
        folderID: "folder"
      ))
    XCTAssertNil(
      BrowserFolderPreferenceScope(
        accountID: "account", space: fixtureSpace(id: "personal"), folderID: ""))
    XCTAssertNil(
      BrowserFolderPreferenceScope(
        accountID: "", space: fixtureSpace(id: "personal"), folderID: "folder"))
  }

  @MainActor
  private func withDefaults(_ test: (UserDefaults) throws -> Void) throws {
    let name = "raiun.test.browser-folder-preferences.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    try test(defaults)
  }

  private func scope(
    accountID: String = "synthetic-account", spaceID: String = "personal", folderID: String
  ) throws -> BrowserFolderPreferenceScope {
    try XCTUnwrap(
      BrowserFolderPreferenceScope(
        accountID: accountID, space: fixtureSpace(id: spaceID), folderID: folderID))
  }

  private func fixtureSpace(id: String, isPersonal: Bool? = true, isProject: Bool? = nil)
    -> CloudSpace
  {
    CloudSpace(
      id: id, name: "Synthetic Space Name",
      davRoot: URL(string: "https://cloud.example.invalid/private-space-path")!,
      rootItemID: "root", isProject: isProject, isPersonal: isPersonal)
  }
}
