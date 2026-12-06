import CryptoKit
import Foundation
import RaiunCore

/// One protected preference per account, in the backup-excluded app directory.
struct AccountAccentStorage {
  let directory: URL

  func read(for accountID: String) throws -> AccountAccent? {
    do {
      let handle = try FileHandle(forReadingFrom: file(for: accountID))
      defer { try? handle.close() }
      guard let data = try handle.read(upToCount: 16),
        let value = String(data: data, encoding: .utf8), let accent = AccountAccent(rawValue: value)
      else { throw CocoaError(.fileReadCorruptFile) }
      return accent
    } catch let error as CocoaError
      where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
    {
      return nil
    }
  }

  func write(_ accent: AccountAccent?, for accountID: String) throws {
    let url = file(for: accountID)
    if let accent {
      try Data(accent.rawValue.utf8).write(to: url, options: [.atomic, .completeFileProtection])
    } else {
      do {
        try FileManager.default.removeItem(at: url)
      } catch let error as CocoaError where error.code == .fileNoSuchFile {
        // Automatic is already selected when no override exists.
      }
    }
  }

  private func file(for accountID: String) -> URL {
    // Hash the exact bytes so an account ID cannot control the file path.
    let digest = SHA256.hash(data: Data(accountID.utf8))
    let key = digest.map { String(format: "%02x", $0) }.joined()
    return directory.appendingPathComponent("account-accent-\(key)")
  }
}
