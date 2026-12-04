import Darwin
import Foundation
import RaiunCore
import UIKit

struct AppLockPreferences: Equatable, Sendable {
  let enabled: Bool
  let backgroundDelay: AppLockPolicy.BackgroundDelay

  init(enabled: Bool = false, backgroundDelay: AppLockPolicy.BackgroundDelay = .immediate) {
    self.enabled = enabled
    self.backgroundDelay = backgroundDelay
  }
}

enum AppLockPreferencesError: Error, Equatable, LocalizedError {
  case unavailable
  case invalidSettings

  var errorDescription: String? {
    switch self {
    case .unavailable: "App lock settings are unavailable. Access remains blocked."
    case .invalidSettings: "App lock settings could not be validated. Access remains blocked."
    }
  }
}

/// Private settings only. The controller must authorize changes before calling write.
/// Serialized by MainActor; the app owns the parent and assumes no concurrent hostile writer.
@MainActor
struct AppLockPreferencesStore {
  private struct Snapshot: Codable {
    let version: Int
    let enabled: Bool
    let backgroundDelayMinutes: Int
  }

  private static let filename = "settings.json"
  private static let maximumBytes = 4 * 1_024
  #if DEBUG
    // DEV-LIMIT(IOS-014): Private-root/protection overrides do not exist in Release.
    static let testRootMarker = "RaiunAppLockPreferencesTestRoot-v1"
    private let testRoot: URL?
    private let testProtectedDataAvailable: Bool?
    private let testReportsFailureAfterWrite: Bool

    init(
      testRoot: URL, protectedDataAvailable: Bool = true, reportFailureAfterWrite: Bool = false
    ) {
      self.testRoot = testRoot
      testProtectedDataAvailable = protectedDataAvailable
      testReportsFailureAfterWrite = reportFailureAfterWrite
    }
  #endif

  init() {
    #if DEBUG
      testRoot = nil
      testProtectedDataAvailable = nil
      testReportsFailureAfterWrite = false
    #endif
  }

  func read() throws -> AppLockPreferences {
    try withDirectory { directory, _ in
      guard let data = try readLeaf(in: directory) else { return AppLockPreferences() }
      return try decode(data)
    }
  }

  func write(_ preferences: AppLockPreferences) throws {
    try withDirectory { directory, url in
      // A write must not silently turn malformed persisted state into a disabled policy.
      if let original = try readLeaf(in: directory) { _ = try decode(original) }
      let data = try encode(preferences)
      let fileURL = url.appendingPathComponent(Self.filename)
      do {
        try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
        let file = Darwin.openat(
          directory, Self.filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw AppLockPreferencesError.unavailable }
        defer { Darwin.close(file) }
        guard Darwin.fchmod(file, mode_t(0o600)) == 0 else {
          throw AppLockPreferencesError.unavailable
        }
        var excluded = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
        guard Darwin.fsync(file) == 0, Darwin.fsync(directory) == 0,
          try readLeaf(in: directory) == data
        else { throw AppLockPreferencesError.unavailable }
      } catch {
        // Replacement may already have happened. The caller must stay sealed and reread.
        throw AppLockPreferencesError.unavailable
      }
    }
    #if DEBUG
      // IOS-014: Complete the actual private write, then exercise replacement-before-error.
      if testReportsFailureAfterWrite { throw AppLockPreferencesError.unavailable }
    #endif
  }

  private func encode(_ preferences: AppLockPreferences) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(
      Snapshot(
        version: 1, enabled: preferences.enabled,
        backgroundDelayMinutes: preferences.backgroundDelay.rawValue))
  }

  private func decode(_ data: Data) throws -> AppLockPreferences {
    do {
      let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
      guard snapshot.version == 1,
        let delay = AppLockPolicy.BackgroundDelay(rawValue: snapshot.backgroundDelayMinutes)
      else { throw AppLockPreferencesError.invalidSettings }
      let preferences = AppLockPreferences(enabled: snapshot.enabled, backgroundDelay: delay)
      // This private single-writer format is canonical. Unknown/duplicate keys and coerced
      // numbers must not change a security setting through permissive JSON decoding.
      guard try encode(preferences) == data else { throw AppLockPreferencesError.invalidSettings }
      return preferences
    } catch {
      throw AppLockPreferencesError.invalidSettings
    }
  }

  private var protectedDataAvailable: Bool {
    #if DEBUG
      if let testProtectedDataAvailable { return testProtectedDataAvailable }
    #endif
    return UIApplication.shared.isProtectedDataAvailable
  }

  private func root() throws -> URL {
    #if DEBUG
      if let testRoot { return testRoot }
    #endif
    // AccountStorage.directory() applies attributes before validating existing nodes.
    // Use the same location, but open each owned component without following links.
    let base = try FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    return base.resolvingSymlinksInPath().appendingPathComponent("Raiun", isDirectory: true)
  }

  private func withDirectory<Value>(_ body: (Int32, URL) throws -> Value) throws -> Value {
    guard protectedDataAvailable else { throw AppLockPreferencesError.unavailable }
    do {
      let root = try root()
      guard root.isFileURL, root.query == nil, root.fragment == nil,
        root.host == nil || root.host == "" || root.host == "localhost",
        root.path != "/", !root.lastPathComponent.isEmpty,
        root.lastPathComponent != ".", root.lastPathComponent != ".."
      else { throw AppLockPreferencesError.unavailable }
      let parent = Darwin.open(
        root.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard parent >= 0 else { throw AppLockPreferencesError.unavailable }
      defer { Darwin.close(parent) }
      let owned = try openDirectory(root.lastPathComponent, in: parent, url: root)
      defer { Darwin.close(owned) }
      let url = root.appendingPathComponent("AppLock", isDirectory: true)
      let directory = try openDirectory("AppLock", in: owned, url: url)
      defer { Darwin.close(directory) }
      return try body(directory, url)
    } catch let error as AppLockPreferencesError {
      throw error
    } catch {
      throw AppLockPreferencesError.unavailable
    }
  }

  private func openDirectory(_ name: String, in parent: Int32, url: URL) throws -> Int32 {
    guard Darwin.mkdirat(parent, name, mode_t(0o700)) == 0 || errno == EEXIST else {
      throw AppLockPreferencesError.unavailable
    }
    let directory = Darwin.openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directory >= 0 else { throw AppLockPreferencesError.unavailable }
    do {
      guard Darwin.fchmod(directory, mode_t(0o700)) == 0 else {
        throw AppLockPreferencesError.unavailable
      }
      try FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
      var excluded = url
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try excluded.setResourceValues(values)
      return directory
    } catch {
      Darwin.close(directory)
      throw AppLockPreferencesError.unavailable
    }
  }

  private func information(in directory: Int32) throws -> stat? {
    var value = stat()
    guard Darwin.fstatat(directory, Self.filename, &value, AT_SYMLINK_NOFOLLOW) == 0 else {
      if errno == ENOENT { return nil }
      throw AppLockPreferencesError.unavailable
    }
    guard value.st_mode & S_IFMT == S_IFREG, value.st_nlink == 1,
      value.st_mode & 0o777 == 0o600, value.st_size >= 0
    else { throw AppLockPreferencesError.unavailable }
    guard value.st_size <= Self.maximumBytes else { throw AppLockPreferencesError.invalidSettings }
    return value
  }

  private func readLeaf(in directory: Int32) throws -> Data? {
    guard let original = try information(in: directory) else { return nil }
    let file = Darwin.openat(
      directory, Self.filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard file >= 0 else { throw AppLockPreferencesError.unavailable }
    defer { Darwin.close(file) }
    var opened = stat()
    guard Darwin.fstat(file, &opened) == 0, sameFile(original, opened) else {
      throw AppLockPreferencesError.unavailable
    }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: Self.maximumBytes + 1)
    while true {
      let count = buffer.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress!, $0.count) }
      if count < 0 {
        if errno == EINTR { continue }
        throw AppLockPreferencesError.unavailable
      }
      if count == 0 { break }
      guard data.count <= Self.maximumBytes - count else {
        throw AppLockPreferencesError.invalidSettings
      }
      data.append(contentsOf: buffer.prefix(count))
    }
    guard let named = try information(in: directory), Darwin.fstat(file, &opened) == 0,
      sameFile(original, opened), sameFile(original, named), Int64(data.count) == original.st_size
    else { throw AppLockPreferencesError.unavailable }
    return data
  }

  private func sameFile(_ lhs: stat, _ rhs: stat) -> Bool {
    lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_size == rhs.st_size
      && rhs.st_mode & S_IFMT == S_IFREG && rhs.st_nlink == 1
      && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
      && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
      && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
      && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
  }
}
