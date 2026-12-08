import CryptoKit
import Foundation
import LocalAuthentication
import Security

enum VaultKeychainRehearsalError: Error, Equatable {
  case invalidScope
  case invalidPassword
  case invalidAccessControl
  case keychain(OSStatus)
}

struct VaultKeychainRehearsalAccount: Equatable {
  let service: String

  init(accountID: String) throws {
    let digest = try vaultScopeDigest(domain: "raiun.vault.account.v1", fields: [accountID])
    service = "app.raiun.rehearsal.vault.password.v1." + digest
  }
}

struct VaultKeychainRehearsalScope: Equatable {
  enum Kind: String {
    case space
    case folder
  }

  let account: VaultKeychainRehearsalAccount
  let handleDigest: String

  /// All inputs come from the verified target and the exact saved account.
  init(accountID: String, savedServer: String, kind: Kind, spaceID: String, rootID: String) throws {
    account = try VaultKeychainRehearsalAccount(accountID: accountID)
    handleDigest = try vaultScopeDigest(
      domain: "raiun.vault.handle.v1",
      fields: [accountID, savedServer, kind.rawValue, spaceID, rootID])
  }
}

private func vaultScopeDigest(domain: String, fields: [String]) throws -> String {
  var encoded = Data(domain.utf8)
  encoded.append(0)
  for field in fields {
    let bytes = field.utf8
    let length = bytes.prefix(4_097).count
    guard (1...4_096).contains(length), !bytes.contains(0) else {
      throw VaultKeychainRehearsalError.invalidScope
    }
    var lengthPrefix = UInt32(length).bigEndian
    withUnsafeBytes(of: &lengthPrefix) { encoded.append(contentsOf: $0) }
    encoded.append(contentsOf: bytes)
  }
  return SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
}

enum VaultKeychainRehearsal {
  typealias Query = [String: Any]

  static func accountQuery(_ account: VaultKeychainRehearsalAccount) -> Query {
    var query: Query = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: account.service,
      kSecAttrSynchronizable as String: false,
    ]
    #if os(macOS)
      // Use the same data-protection Keychain class on the compile/fixture host.
      query[kSecUseDataProtectionKeychain as String] = true
    #endif
    return query
  }

  static func itemQuery(_ scope: VaultKeychainRehearsalScope) -> Query {
    var query = accountQuery(scope.account)
    query[kSecAttrAccount as String] = scope.handleDigest
    return query
  }

  static func metadataQuery(_ scope: VaultKeychainRehearsalScope) -> Query {
    var query = itemQuery(scope)
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    query[kSecReturnAttributes as String] = true
    return query
  }

  static func protectedReadQuery(_ scope: VaultKeychainRehearsalScope) -> Query {
    var query = itemQuery(scope)
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    query[kSecReturnData as String] = true
    return query
  }

  // This is an insert-only storage primitive. Production consent, current-proof
  // admission and activation state must precede exposure to any app caller.
  static func insert(_ password: Data, at scope: VaultKeychainRehearsalScope) throws {
    guard (1...4_096).contains(password.count) else {
      throw VaultKeychainRehearsalError.invalidPassword
    }
    guard let access = SecAccessControlCreateWithFlags(
      nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryCurrentSet, nil)
    else {
      throw VaultKeychainRehearsalError.invalidAccessControl
    }
    var query = itemQuery(scope)
    query[kSecAttrAccessControl as String] = access
    query[kSecValueData as String] = password
    let context = noninteractiveContext()
    defer { context.invalidate() }
    query[kSecUseAuthenticationContext as String] = context
    try requireSuccess(SecItemAdd(query as CFDictionary, nil))
  }

  /// Presence is advisory. A present item may still be unusable or unconsented.
  static func hasAttributes(at scope: VaultKeychainRehearsalScope) throws -> Bool {
    var query = metadataQuery(scope)
    let context = noninteractiveContext()
    defer { context.invalidate() }
    query[kSecUseAuthenticationContext as String] = context
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return false }
    try requireSuccess(status)
    return true
  }

  /// Call only for a current user request. No App Lock context is accepted.
  static func read(at scope: VaultKeychainRehearsalScope, localizedReason: String) throws -> Data {
    var query = protectedReadQuery(scope)
    let context = LAContext()
    defer { context.invalidate() }
    context.localizedReason = localizedReason
    context.localizedFallbackTitle = ""
    context.touchIDAuthenticationAllowableReuseDuration = 0
    query[kSecUseAuthenticationContext as String] = context
    var result: CFTypeRef?
    try requireSuccess(SecItemCopyMatching(query as CFDictionary, &result))
    guard let password = result as? Data, (1...4_096).contains(password.count) else {
      throw VaultKeychainRehearsalError.invalidPassword
    }
    return password
  }

  static func delete(at scope: VaultKeychainRehearsalScope) throws {
    try delete(matching: itemQuery(scope))
  }

  static func deleteAll(for account: VaultKeychainRehearsalAccount) throws {
    try delete(matching: accountQuery(account))
  }

  private static func delete(matching query: Query) throws {
    var query = query
    let context = noninteractiveContext()
    defer { context.invalidate() }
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
    guard status == errSecSuccess else { throw VaultKeychainRehearsalError.keychain(status) }
  }
}
