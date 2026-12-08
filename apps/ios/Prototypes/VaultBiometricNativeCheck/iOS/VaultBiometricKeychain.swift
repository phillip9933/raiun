import Darwin
import Foundation
import LocalAuthentication
import Security
import Synchronization

enum VaultBiometricKeychainError: Error, Equatable {
  case invalidPassword, invalidAccessControl, invalidMetadata, reusedAuthorization
  case storage(OSStatus)
}

/// One fresh context is shared only with its single query and with invalidation.
/// Configuration is immutable after initialization. LAContext.invalidate can end its operation.
final class VaultBiometricReadAuthorization: @unchecked Sendable {
  private enum Phase { case idle, reading, revoked }

  fileprivate let context: LAContext
  private let phase = Mutex(Phase.idle)

  init(localizedReason: String) {
    let context = LAContext()
    context.localizedReason = localizedReason
    context.localizedFallbackTitle = ""
    context.touchIDAuthenticationAllowableReuseDuration = 0
    self.context = context
  }

  fileprivate func begin() throws {
    try Task.checkCancellation()
    let admitted = phase.withLock { phase in
      guard phase == .idle else { return false }
      phase = .reading
      return true
    }
    guard admitted else { throw VaultBiometricKeychainError.reusedAuthorization }
  }

  fileprivate func requireReading() throws {
    try Task.checkCancellation()
    guard phase.withLock({ $0 == .reading }) else { throw CancellationError() }
  }

  func invalidate() {
    let wasCurrent = phase.withLock { phase in
      guard phase != .revoked else { return false }
      phase = .revoked
      return true
    }
    if wasCurrent { context.invalidate() }
  }
}

private final class VaultBiometricReadBytes: Sendable {
  private let storage: Mutex<[UInt8]>

  init(_ bytes: Data) { storage = Mutex(Array(bytes)) }

  func take() -> [UInt8] {
    storage.withLock { bytes in
      var result: [UInt8] = []
      swap(&result, &bytes)
      return result
    }
  }

  func wipe() {
    storage.withLock { bytes in
      bytes.withUnsafeMutableBytes { buffer in
        if let address = buffer.baseAddress {
          _ = memset_s(address, buffer.count, 0, buffer.count)
        }
      }
      bytes.removeAll(keepingCapacity: false)
    }
  }

  deinit { wipe() }
}

/// Device-only scoped storage primitives. The owning feature checks durable active metadata
/// and its account, proof and scene both before calling read and before using the bytes.
enum VaultBiometricKeychain {
  private typealias Query = [String: Any]
  private static let maximumPasswordBytes = 4_096

  static func insert(_ password: [UInt8], item: VaultBiometricItem) throws {
    guard (1...maximumPasswordBytes).contains(password.count) else {
      throw VaultBiometricKeychainError.invalidPassword
    }
    guard let protection = SecAccessControlCreateWithFlags(
      nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryCurrentSet, nil)
    else { throw VaultBiometricKeychainError.invalidAccessControl }
    let context = noninteractiveContext()
    defer { context.invalidate() }
    var query = itemQuery(service: item.scope.account.passwordService, account: item.itemAccount)
    query[kSecUseAuthenticationContext as String] = context
    query[kSecAttrAccessControl as String] = protection
    query[kSecValueData as String] = Data(password)
    // An existing secret never becomes an implicit grant or an overwrite.
    try requireSuccess(SecItemAdd(query as CFDictionary, nil))
  }

  static func read(
    _ item: VaultBiometricItem, authorization: VaultBiometricReadAuthorization
  ) async throws -> [UInt8] {
    try authorization.begin()
    defer { authorization.invalidate() }
    let received = try await withTaskCancellationHandler {
      try authorization.requireReading()
      return try await Task.detached(priority: .userInitiated) {
        try authorization.requireReading()
        var query = itemQuery(service: item.scope.account.passwordService, account: item.itemAccount)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        query[kSecUseAuthenticationContext as String] = authorization.context
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        try requireSuccess(status)
        guard let data = result as? Data, (1...maximumPasswordBytes).contains(data.count) else {
          throw VaultBiometricKeychainError.invalidPassword
        }
        let bytes = VaultBiometricReadBytes(data)
        result = nil
        try authorization.requireReading()
        return bytes
      }.value
    } onCancel: {
      authorization.invalidate()
    }
    defer { received.wipe() }
    try authorization.requireReading()
    return received.take()
  }

  static func loadMetadata(for scope: VaultBiometricScope) throws -> Data? {
    let context = noninteractiveContext()
    defer { context.invalidate() }
    var query = itemQuery(service: scope.account.metadataService, account: scope.handleDigest)
    query[kSecUseAuthenticationContext as String] = context
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    try requireSuccess(status)
    guard let data = result as? Data, (try? VaultBiometricRecord(encoded: data)) != nil else {
      throw VaultBiometricKeychainError.invalidMetadata
    }
    return data
  }

  /// The owner serializes metadata updates and supplies only the bounded enrollment record.
  static func storeMetadata(_ data: Data, for scope: VaultBiometricScope) throws {
    guard (try? VaultBiometricRecord(encoded: data)) != nil else {
      throw VaultBiometricKeychainError.invalidMetadata
    }
    let context = noninteractiveContext()
    defer { context.invalidate() }
    var query = itemQuery(service: scope.account.metadataService, account: scope.handleDigest)
    query[kSecUseAuthenticationContext as String] = context
    let changes = [kSecValueData as String: data]
    let status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
    if status == errSecSuccess { return }
    guard status == errSecItemNotFound else { throw VaultBiometricKeychainError.storage(status) }
    query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    query[kSecValueData as String] = data
    try requireSuccess(SecItemAdd(query as CFDictionary, nil))
  }

  static func delete(_ item: VaultBiometricItem) throws {
    try delete(
      matching: itemQuery(service: item.scope.account.passwordService, account: item.itemAccount))
  }

  static func deleteMetadata(for scope: VaultBiometricScope) throws {
    try delete(matching: itemQuery(service: scope.account.metadataService, account: scope.handleDigest))
  }

  static func deleteAll(for account: VaultBiometricAccount) throws {
    for service in account.exactServiceNames {
      try delete(matching: serviceQuery(service))
    }
  }

  private static func serviceQuery(_ service: String) -> Query {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrSynchronizable as String: false,
    ]
  }

  private static func itemQuery(service: String, account: String) -> Query {
    var query = serviceQuery(service)
    query[kSecAttrAccount as String] = account
    return query
  }

  private static func delete(matching query: Query) throws {
    let context = noninteractiveContext()
    defer { context.invalidate() }
    var query = query
    query[kSecUseAuthenticationContext as String] = context
    let status = SecItemDelete(query as CFDictionary)
    if status == errSecItemNotFound { return }
    try requireSuccess(status)
  }

  private static func noninteractiveContext() -> LAContext {
    let context = LAContext()
    context.interactionNotAllowed = true
    return context
  }

  private static func requireSuccess(_ status: OSStatus) throws {
    guard status == errSecSuccess else { throw VaultBiometricKeychainError.storage(status) }
  }
}
