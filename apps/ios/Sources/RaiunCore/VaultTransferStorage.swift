import Foundation

/// Preflight estimates for app-owned private stages. Writes can still fail if free space changes.
public enum VaultTransferStorage {
  private static let reserve: Int64 = 16 * 1_024 * 1_024

  public static func budget(in directory: URL) throws -> Int64 {
    let attributes = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
    guard let value = attributes[.systemFreeSize] as? NSNumber,
      let available = Int64(exactly: value.uint64Value)
    else { throw FileDownloadError.localStorage }
    return max(0, available - reserve)
  }

  public static func requireSpace(for bytes: Int64, in directory: URL) throws {
    guard bytes >= 0, bytes <= (try budget(in: directory)) else {
      throw FileDownloadError.localStorage
    }
  }

  /// A Photos original and its ciphertext coexist until the original descriptor closes.
  public static func fitsOriginalAndCiphertext(_ bytes: Int64, budget: Int64) -> Bool {
    guard bytes >= 0, bytes <= budget,
      let framed = try? RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: bytes)
    else { return false }
    return framed <= budget - bytes
  }
}
