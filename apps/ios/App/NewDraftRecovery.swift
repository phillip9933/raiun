import CryptoKit
import Foundation
import Security
import SwiftUI

@MainActor
enum NewDraftRecoveryKey {
  private static let query: [CFString: Any] = [
    kSecClass: kSecClassGenericPassword,
    kSecAttrService: "app.raiun.ios.new-draft-recovery.v1",
    kSecAttrAccount: "device",
    kSecAttrSynchronizable: false,
  ]

  static func read() throws -> SymmetricKey? {
    var request = query
    request[kSecMatchLimit] = kSecMatchLimitOne
    request[kSecReturnData] = true
    request[kSecReturnAttributes] = true
    var response: CFTypeRef?
    let status = SecItemCopyMatching(request as CFDictionary, &response)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let item = response as? [String: Any],
      item[kSecAttrAccessible as String] as? String
        == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String,
      let bytes = item[kSecValueData as String] as? Data, bytes.count == 32
    else { throw LocalStorageError.unavailable }
    return SymmetricKey(data: bytes)
  }

  static func loadOrCreate() throws -> SymmetricKey {
    if let stored = try read() { return stored }
    let key = SymmetricKey(size: .bits256)
    var request = query
    request[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    request[kSecValueData] = key.withUnsafeBytes { Data($0) }
    let status = SecItemAdd(request as CFDictionary, nil)
    if status == errSecDuplicateItem, let stored = try read() { return stored }
    guard status == errSecSuccess else { throw LocalStorageError.unavailable }
    return key
  }
}

enum NewDraftRecoveryStatus: Equatable {
  case idle, saving, saved, failed, cleanupFailed
}

struct NewDraftRecoveryFeedback: View {
  let status: NewDraftRecoveryStatus
  var retryEnabled = true
  let retry: () -> Void

  var body: some View {
    switch status {
    case .idle:
      EmptyView()
    case .saving:
      ProgressView("Saving recovery copy…")
        .accessibilityIdentifier("draft-recovery.saving")
    case .saved:
      Text("Recovery copy saved on this device.")
        .accessibilityIdentifier("draft-recovery.saved")
    case .failed:
      Text("Couldn’t save a recovery copy. Keep Raiun open and try again.")
        .accessibilityIdentifier("draft-recovery.failed")
      Button("Retry recovery save", action: retry).disabled(!retryEnabled)
    case .cleanupFailed:
      Text("Draft saved. The earlier recovery copy is still in Drafts.")
        .accessibilityIdentifier("draft-recovery.cleanup-failed")
    }
  }
}
