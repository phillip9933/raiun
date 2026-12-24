import Combine
import CryptoKit
import Foundation

enum GalleryMode: String, Codable, CaseIterable, Hashable {
  case all, current, selected
}

/// Choices are per saved sign-in. This preferences file holds no folder paths.
@MainActor
final class GalleryPreferences: ObservableObject {
  private struct Choices: Codable {
    let mode: GalleryMode
    let includeVideos: Bool
    let selectedIDs: Set<Data>
  }

  @Published var mode: GalleryMode { didSet { save() } }
  @Published var includeVideos: Bool { didSet { save() } }
  @Published var selectedIDs: Set<Data> { didSet { save() } }
  @Published private(set) var failed = false
  private var file: URL?
  private(set) var unavailable = false

  nonisolated static func url(directory: URL, accountID: String) -> URL {
    let key = SHA256.hash(data: Data(accountID.utf8)).map { String(format: "%02x", $0) }.joined()
    return directory.appendingPathComponent("gallery-" + key + ".json")
  }

  init(file: URL? = nil, storageUnavailable: Bool = false) {
    self.file = file
    var choices: Choices?
    var unreadable = storageUnavailable
    if let file, FileManager.default.fileExists(atPath: file.path) {
      do {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
          let size = attributes[.size] as? NSNumber, size.uint64Value <= 1_048_576
        else { throw CocoaError(.fileReadCorruptFile) }
        let data = try Data(contentsOf: file)
        guard data.count <= 1_048_576 else { throw CocoaError(.fileReadTooLarge) }
        choices = try JSONDecoder().decode(Choices.self, from: data)
      } catch {
        unreadable = true
        self.file = nil
      }
    }
    mode = choices?.mode ?? (unreadable ? .selected : .all)
    includeVideos = choices?.includeVideos ?? false
    selectedIDs = choices?.selectedIDs ?? []
    unavailable = unreadable
    failed = unreadable
  }

  func detach() {
    file = nil
  }

  private func save() {
    guard let file else { return }
    do {
      let choices = Choices(mode: mode, includeVideos: includeVideos, selectedIDs: selectedIDs)
      let data = try JSONEncoder().encode(choices)
      guard data.count <= 1_048_576 else { throw CocoaError(.fileWriteOutOfSpace) }
      try data.write(to: file, options: [.atomic, .completeFileProtection])
      failed = false
    } catch {
      failed = true
    }
  }
}

/// A disposable projection of ordinary media. The enclosing Application
/// Support directory is protected and excluded from backup.
struct GalleryCatalogFile: Sendable {
  let url: URL

  init(preferences: URL) {
    url = preferences.appendingPathExtension("listings")
  }

  func read() throws -> Data {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard attributes[.type] as? FileAttributeType == .typeRegular,
      let size = attributes[.size] as? NSNumber,
      size.uint64Value <= GalleryListings.maximumSnapshotBytes
    else { throw CocoaError(.fileReadCorruptFile) }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    guard let bytes = try handle.read(upToCount: GalleryListings.maximumSnapshotBytes + 1),
      bytes.count == size.intValue
    else { throw CocoaError(.fileReadCorruptFile) }
    return bytes
  }

  func save(_ data: Data) throws {
    guard data.count <= GalleryListings.maximumSnapshotBytes else {
      throw CocoaError(.fileWriteOutOfSpace)
    }
    try data.write(to: url, options: [.atomic, .completeFileProtection])
  }

  func remove() throws {
    do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile {}
  }
}
