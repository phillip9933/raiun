#if RAIUN_VAULT_LINKED
  import Foundation
  import RaiunCore
  import UIKit

  struct VaultScanCapture {
    let pageCount: Int
    let pageAt: @MainActor (Int) throws -> UIImage
  }

  struct VaultScanReview: Sendable {
    let target: EncryptedVaultScanProposal
    let format: ScanFormat
  }

  enum VaultScanCiphertext {
    @MainActor static func withStage<Result>(
      _ scan: inout EncodedScan, owner: VaultCodecOwner, scope: VaultCodecScope,
      requireCurrent: @MainActor () throws -> Void,
      deliver: @MainActor (URL, Int) async throws -> Result
    ) async throws -> Result {
      try requireCurrent()
      let manager = FileManager.default
      let directory = manager.temporaryDirectory.appendingPathComponent(
        "vault-scan-" + UUID().uuidString, isDirectory: true)
      try manager.createDirectory(
        at: directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
      defer { try? manager.removeItem(at: directory) }
      let file = directory.appendingPathComponent("encrypted", isDirectory: false)
      var plaintext = scan.takeData()
      let count = plaintext.count
      let written = try await owner.encryptScan(&plaintext, to: file, scope: scope)
      try requireCurrent()
      guard written == (try RcloneCryptFileFraming.ciphertextSize(forPlaintextSize: Int64(count)))
      else { throw EncryptedCameraCreateError.invalidStage }
      try manager.setAttributes(
        [.protectionKey: FileProtectionType.complete], ofItemAtPath: file.path)
      return try await deliver(file, count)
    }
  }
#endif
