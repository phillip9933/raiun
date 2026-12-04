#if DEBUG
  import Darwin
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class AppLockPreferencesTests: XCTestCase {
    func testPositiveAbsenceAndAllValidatedDelaysRoundTripWithPrivateAttributes() throws {
      let root = try ownedRoot()
      let store = AppLockPreferencesStore(testRoot: root)
      XCTAssertEqual(AppLockPreferencesStore.testRootMarker, "RaiunAppLockPreferencesTestRoot-v1")
      XCTAssertEqual(try store.read(), AppLockPreferences())
      XCTAssertFalse(FileManager.default.fileExists(atPath: file(root).path))
      for delay in AppLockPolicy.BackgroundDelay.allCases {
        for enabled in [false, true] {
          let preferences = AppLockPreferences(enabled: enabled, backgroundDelay: delay)
          try store.write(preferences)
          XCTAssertEqual(try AppLockPreferencesStore(testRoot: root).read(), preferences)
        }
      }
      for url in [root, file(root).deletingLastPathComponent(), file(root)] {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        try assertCompleteFileProtectionIfObservable(attributes)
        XCTAssertEqual(
          (attributes[.posixPermissions] as? NSNumber)?.intValue,
          url == file(root) ? 0o600 : 0o700)
        XCTAssertEqual(
          try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
      }
      let sentinel = root.appendingPathComponent("unrelated.txt")
      try Data("keep".utf8).write(to: sentinel)
      try store.write(AppLockPreferences())
      XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
      let directory = file(root).deletingLastPathComponent()
      XCTAssertEqual(
        try FileManager.default.contentsOfDirectory(atPath: directory.path),
        ["settings.json"])
    }

    func testInvalidUnknownDuplicateAndOversizedSettingsNeverFallBackOrRewrite() throws {
      let root = try ownedRoot()
      let store = AppLockPreferencesStore(testRoot: root)
      try store.write(AppLockPreferences(enabled: true))
      let invalid = [
        "", "null", "[]", "{}", "{",
        "{\"backgroundDelayMinutes\":0,\"enabled\":true,\"version\":2}",
        "{\"backgroundDelayMinutes\":2,\"enabled\":true,\"version\":1}",
        "{\"backgroundDelayMinutes\":-1,\"enabled\":true,\"version\":1}",
        "{\"backgroundDelayMinutes\":0,\"enabled\":1,\"version\":1}",
        "{\"backgroundDelayMinutes\":0,\"enabled\":\"false\",\"version\":1}",
        "{\"backgroundDelayMinutes\":0,\"version\":1}",
        "{\"backgroundDelayMinutes\":0,\"enabled\":false,\"extra\":true,\"version\":1}",
        "{\"backgroundDelayMinutes\":0,\"enabled\":true,\"enabled\":false,\"version\":1}",
        "{\"backgroundDelayMinutes\":0,\"enabled\":false,\"version\":1.0}",
        String(repeating: "x", count: 4 * 1_024 + 1),
      ]
      for value in invalid {
        let original = Data(value.utf8)
        try raw(original, at: file(root))
        XCTAssertThrowsError(try store.read()) {
          XCTAssertEqual($0 as? AppLockPreferencesError, .invalidSettings)
        }
        XCTAssertThrowsError(try store.write(AppLockPreferences()))
        XCTAssertEqual(try Data(contentsOf: file(root)), original)
      }
    }

    func testNonregularSymlinkHardlinkAndUnreadableLeavesCannotBecomeFirstAbsence() throws {
      for kind in ["directory", "symlink", "hardlink", "fifo", "unreadable"] {
        let root = try ownedRoot()
        let store = AppLockPreferencesStore(testRoot: root)
        try store.write(AppLockPreferences(enabled: true))
        let original = try Data(contentsOf: file(root))
        let sentinel = root.deletingLastPathComponent().appendingPathComponent("external")
        try raw(original, at: sentinel)
        try FileManager.default.removeItem(at: file(root))
        switch kind {
        case "directory":
          try FileManager.default.createDirectory(
            at: file(root), withIntermediateDirectories: false)
        case "symlink":
          try FileManager.default.createSymbolicLink(at: file(root), withDestinationURL: sentinel)
        case "hardlink":
          try FileManager.default.linkItem(at: sentinel, to: file(root))
        case "fifo":
          XCTAssertEqual(Darwin.mkfifo(file(root).path, mode_t(0o600)), 0)
        default:
          try raw(original, at: file(root))
          XCTAssertEqual(Darwin.chmod(file(root).path, mode_t(0o400)), 0)
        }
        XCTAssertThrowsError(try store.read()) {
          XCTAssertEqual($0 as? AppLockPreferencesError, .unavailable)
        }
        XCTAssertThrowsError(try store.write(AppLockPreferences()))
        XCTAssertEqual(try Data(contentsOf: sentinel), original)
        if kind == "unreadable" {
          XCTAssertEqual(Darwin.chmod(file(root).path, mode_t(0o600)), 0)
          XCTAssertTrue(try store.read().enabled)
        }
      }
    }

    func testOwnedRootAndNestedDirectoryLinksAreRejectedBeforeChangingExternalData() throws {
      for component in ["root", "AppLock"] {
        let root = try ownedRoot()
        let outside = root.deletingLastPathComponent().appendingPathComponent(
          "outside", isDirectory: true)
        try FileManager.default.createDirectory(
          at: outside, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        try FileManager.default.setAttributes(
          [.posixPermissions: 0o755], ofItemAtPath: outside.path)
        let sentinel = outside.appendingPathComponent("sentinel")
        try Data("unchanged".utf8).write(to: sentinel)
        let link: URL
        if component == "root" {
          link = root
        } else {
          try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
          link = root.appendingPathComponent("AppLock", isDirectory: true)
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let store = AppLockPreferencesStore(testRoot: root)
        XCTAssertThrowsError(try store.read())
        XCTAssertThrowsError(try store.write(AppLockPreferences()))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("unchanged".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: outside.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o755)
        let outsideSettings = outside.appendingPathComponent("settings.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: outsideSettings.path))
      }
      let root = try ownedRoot()
      try Data("not a directory".utf8).write(to: root)
      XCTAssertThrowsError(try AppLockPreferencesStore(testRoot: root).read())
      let missingParent = root.deletingLastPathComponent().appendingPathComponent("missing/Raiun")
      XCTAssertThrowsError(try AppLockPreferencesStore(testRoot: missingParent).read())
    }

    func testProtectedDataDenialDoesNotCreateAbsentStateOrOverwriteEnabledSettings() throws {
      let root = try ownedRoot()
      let blocked = AppLockPreferencesStore(testRoot: root, protectedDataAvailable: false)
      XCTAssertThrowsError(try blocked.read()) {
        XCTAssertEqual($0 as? AppLockPreferencesError, .unavailable)
      }
      XCTAssertThrowsError(try blocked.write(AppLockPreferences()))
      XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
      let available = AppLockPreferencesStore(testRoot: root)
      let enabled = AppLockPreferences(enabled: true, backgroundDelay: .fiveMinutes)
      try available.write(enabled)
      let original = try Data(contentsOf: file(root))
      XCTAssertThrowsError(try blocked.read())
      XCTAssertThrowsError(try blocked.write(AppLockPreferences()))
      XCTAssertEqual(try Data(contentsOf: file(root)), original)
      XCTAssertEqual(try available.read(), enabled)
    }

    func testImmutableEnabledFileRejectsRealAtomicReplacementWithoutChangingSettings() throws {
      let root = try ownedRoot()
      let store = AppLockPreferencesStore(testRoot: root)
      let enabled = AppLockPreferences(enabled: true, backgroundDelay: .oneMinute)
      try store.write(enabled)
      let original = try Data(contentsOf: file(root))
      var information = stat()
      XCTAssertEqual(Darwin.lstat(file(root).path, &information), 0)
      let flags = information.st_flags
      guard Darwin.chflags(file(root).path, flags | UInt32(UF_IMMUTABLE)) == 0 else {
        XCTFail("The private settings fixture could not establish filesystem write denial.")
        return
      }
      defer { XCTAssertEqual(Darwin.chflags(file(root).path, flags), 0) }
      // Reading still succeeds, so this reaches the actual Foundation replacement attempt.
      XCTAssertEqual(try store.read(), enabled)
      XCTAssertThrowsError(try store.write(AppLockPreferences())) {
        XCTAssertEqual($0 as? AppLockPreferencesError, .unavailable)
      }
      XCTAssertEqual(try Data(contentsOf: file(root)), original)
      XCTAssertEqual(try store.read(), enabled)
    }

    private func ownedRoot() throws -> URL {
      let parent = FileManager.default.temporaryDirectory.appendingPathComponent(
        "raiun-lock-settings-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
      addTeardownBlock { try FileManager.default.removeItem(at: parent) }
      return parent.appendingPathComponent("Raiun", isDirectory: true)
    }

    private func file(_ root: URL) -> URL {
      root.appendingPathComponent("AppLock", isDirectory: true)
        .appendingPathComponent("settings.json")
    }

    private func raw(_ data: Data, at url: URL) throws {
      try data.write(to: url, options: [.atomic, .completeFileProtection])
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
  }
#endif
