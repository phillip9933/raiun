import CryptoKit
import Foundation

struct ProtectedTextDraftDisk {
  let library: URL

  func accountDirectory(_ accountID: String, prefix: String) throws -> URL {
    guard UUID(uuidString: accountID) != nil, library.isFileURL, library.query == nil,
      library.fragment == nil
    else { throw TextDraftError.invalidScope }
    return library.appendingPathComponent(prefix + digest(accountID), isDirectory: true)
  }

  func createDirectory(_ directory: URL) throws {
    guard try !exists(directory, isDirectory: true) else { return }
    var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
    #if os(iOS)
      attributes[.protectionKey] = FileProtectionType.complete
    #endif
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: attributes)
  }

  func write(_ bytes: Data, to file: URL) throws {
    #if os(iOS)
      try bytes.write(to: file, options: [.atomic, .completeFileProtection])
    #else
      try bytes.write(to: file, options: [.atomic])
    #endif
  }

  func removeAccount(_ accountID: String, prefix: String) throws {
    let directory = try accountDirectory(accountID, prefix: prefix)
    guard try exists(library, isDirectory: true), try exists(directory, isDirectory: true)
    else { return }
    try remove(directory)
  }

  func digest(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  func exists(_ url: URL, isDirectory: Bool) throws -> Bool {
    do {
      let values = try url.resourceValues(forKeys: [
        .isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey,
      ])
      guard values.isSymbolicLink == false,
        isDirectory ? values.isDirectory == true : values.isRegularFile == true
      else { throw TextDraftError.invalidRecord }
      return true
    } catch let error as CocoaError
      where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
    { return false } catch let error as TextDraftError { throw error } catch {
      throw TextDraftError.localStorage
    }
  }

  func remove(_ url: URL) throws {
    do { try FileManager.default.removeItem(at: url) } catch let error as CocoaError
      where error.code == .fileNoSuchFile
    {
      // Retry after an already completed removal.
    } catch { throw TextDraftError.localStorage }
  }
}
