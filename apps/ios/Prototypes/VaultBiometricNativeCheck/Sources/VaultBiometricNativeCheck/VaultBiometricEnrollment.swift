import CryptoKit
import Foundation

enum VaultBiometricEnrollmentError: Error, Equatable {
  case invalidScope
  case invalidRecord
  case stateChanged
  case admissionRetired
}

struct VaultBiometricAccount: Equatable, Sendable {
  let accountDigest: String

  init(accountID: String) throws {
    accountDigest = try vaultBiometricDigest(domain: "raiun.vault.account.v1", fields: [accountID])
  }

  var metadataService: String { "app.raiun.ios.vault.metadata.v1." + accountDigest }
  var passwordService: String { "app.raiun.ios.vault.password.v1." + accountDigest }
  var exactServiceNames: [String] { [passwordService, metadataService] }
}

struct VaultBiometricScope: Equatable, Sendable {
  enum Kind: String, Sendable {
    case space
    case folder
  }

  let account: VaultBiometricAccount
  let handleDigest: String

  fileprivate init(account: VaultBiometricAccount, handleDigest: String) {
    self.account = account
    self.handleDigest = handleDigest
  }

  /// Use the saved server spelling and proof-bound root item ID.
  init(accountID: String, savedServer: String, kind: Kind, spaceID: String, rootID: String) throws {
    account = try VaultBiometricAccount(accountID: accountID)
    handleDigest = try vaultBiometricDigest(
      domain: "raiun.vault.handle.v1", fields: [accountID, savedServer, kind.rawValue, spaceID, rootID])
  }
}

private func vaultBiometricDigest(domain: String, fields: [String]) throws -> String {
  var encoded = Data(domain.utf8)
  encoded.append(0)
  for field in fields {
    let bytes = field.utf8
    let length = bytes.prefix(4_097).count
    guard (1...4_096).contains(length), !bytes.contains(0) else {
      throw VaultBiometricEnrollmentError.invalidScope
    }
    var lengthPrefix = UInt32(length).bigEndian
    withUnsafeBytes(of: &lengthPrefix) { encoded.append(contentsOf: $0) }
    encoded.append(contentsOf: bytes)
  }
  return SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
}

struct VaultBiometricItem: Equatable, Sendable {
  let scope: VaultBiometricScope
  let operationID: UUID

  fileprivate init(account: VaultBiometricAccount, exactItemAccount: String) throws {
    let bytes = exactItemAccount.utf8
    guard bytes.prefix(102).count == 101 else {
      throw VaultBiometricEnrollmentError.invalidScope
    }
    let parts = exactItemAccount.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 2, parts[0].utf8.count == 64,
      parts[0].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
      let operationID = UUID(uuidString: String(parts[1])),
      operationID.uuidString.lowercased().utf8.elementsEqual(parts[1].utf8)
    else { throw VaultBiometricEnrollmentError.invalidScope }
    self.init(
      scope: VaultBiometricScope(account: account, handleDigest: String(parts[0])),
      operationID: operationID)
  }

  init(scope: VaultBiometricScope, operationID: UUID) {
    self.scope = scope
    self.operationID = operationID
  }

  var itemAccount: String {
    scope.handleDigest + "." + operationID.uuidString.lowercased()
  }
}

struct VaultBiometricRecord: Equatable, Sendable {
  enum State: UInt8, Sendable {
    case declined = 1
    case pending
    case active
    case revoked
  }

  static let encodedSize = 18
  let state: State
  let operationID: UUID

  init(state: State, operationID: UUID) {
    self.state = state
    self.operationID = operationID
  }

  var encoded: Data {
    var data = Data([1, state.rawValue])
    let bytes = operationID.uuid
    withUnsafeBytes(of: bytes) { data.append(contentsOf: $0) }
    return data
  }

  init(encoded data: Data) throws {
    guard data.count == Self.encodedSize else { throw VaultBiometricEnrollmentError.invalidRecord }
    let bytes = Array(data)
    guard bytes[0] == 1, let state = State(rawValue: bytes[1]) else {
      throw VaultBiometricEnrollmentError.invalidRecord
    }
    self.init(
      state: state,
      operationID: UUID(uuid: (
        bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9],
        bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15], bytes[16], bytes[17]
      )))
  }
}

/// Use from one serialized owner covering all scenes and account cleanup.
/// Closures are synchronous and must not re-enter the owner.
struct VaultBiometricEnrollment {
  let load: (VaultBiometricScope) throws -> Data?
  /// Atomically replace one record. A failed commit must leave its old value readable,
  /// or make the backing store unavailable pending recovery.
  let save: (VaultBiometricScope, Data?) throws -> Void
  /// Delete one exact password item. Missing items count as success.
  let deletePassword: (VaultBiometricItem) throws -> Void

  func record(for scope: VaultBiometricScope) throws -> VaultBiometricRecord? {
    guard let data = try load(scope) else { return nil }
    return try VaultBiometricRecord(encoded: data)
  }

  func decline(for scope: VaultBiometricScope) throws -> VaultBiometricRecord {
    try create(.declined, for: scope)
  }

  func begin(for scope: VaultBiometricScope) throws -> VaultBiometricItem {
    let pending = try create(.pending, for: scope)
    return VaultBiometricItem(scope: scope, operationID: pending.operationID)
  }

  /// Execute the prepared insert-only write. The callback must throw for duplicates.
  /// A failed or retired operation leaves a pending record for exact recovery.
  /// The barrier supplies the current admission and holds it through the metadata write.
  func activate(
    _ item: VaultBiometricItem,
    admitsCurrentOperation: () throws -> Bool,
    withAdmissionBarrier: (_ commit: (Bool) throws -> Void) throws -> Void,
    insertPassword: (VaultBiometricItem) throws -> Void
  ) throws {
    let pending = VaultBiometricRecord(state: .pending, operationID: item.operationID)
    try require(pending, for: item.scope)
    guard try admitsCurrentOperation() else { throw VaultBiometricEnrollmentError.admissionRetired }
    try insertPassword(item)
    try withAdmissionBarrier { admitted in
      try require(pending, for: item.scope)
      guard admitted else { throw VaultBiometricEnrollmentError.admissionRetired }
      let active = VaultBiometricRecord(state: .active, operationID: item.operationID)
      try save(item.scope, active.encoded)
    }
  }

  /// Call before opening a protected query and again before using its result.
  func permitsRead(
    _ item: VaultBiometricItem, admitsCurrentOperation: () throws -> Bool
  ) throws -> Bool {
    let active = VaultBiometricRecord(state: .active, operationID: item.operationID)
    guard try record(for: item.scope) == active else { return false }
    return try admitsCurrentOperation()
  }

  /// Revoke the displayed operation before deleting its exact password item.
  /// Retry with the same operation ID after a deletion failure.
  func revoke(_ item: VaultBiometricItem) throws {
    guard let current = try record(for: item.scope), current.operationID == item.operationID,
      current.state != .declined
    else { throw VaultBiometricEnrollmentError.stateChanged }
    if current.state != .revoked {
      let revoked = VaultBiometricRecord(state: .revoked, operationID: item.operationID)
      try save(item.scope, revoked.encoded)
    }
    try deletePassword(item)
  }

  /// Revoke a Settings selection from an exact account-scoped attributes-only inventory.
  func revoke(for account: VaultBiometricAccount, exactItemAccount: String) throws {
    try revoke(VaultBiometricItem(account: account, exactItemAccount: exactItemAccount))
  }

  /// Clear a decline, or a revoked choice after confirming its item is gone.
  func reset(for scope: VaultBiometricScope, expected: VaultBiometricRecord) throws {
    try require(expected, for: scope)
    switch expected.state {
    case .declined:
      break
    case .revoked:
      try deletePassword(VaultBiometricItem(scope: scope, operationID: expected.operationID))
    case .active, .pending:
      throw VaultBiometricEnrollmentError.stateChanged
    }
    try save(scope, nil)
  }

  /// Recover an independently discovered orphan with an exact item identifier.
  /// A matching pending record is revoked through revoke(_:), after retiring its work.
  func removeOrphan(_ item: VaultBiometricItem) throws {
    if let current = try record(for: item.scope), current.operationID == item.operationID,
      current.state == .pending || current.state == .active
    {
      throw VaultBiometricEnrollmentError.stateChanged
    }
    try deletePassword(item)
  }

  func removeOrphan(for account: VaultBiometricAccount, exactItemAccount: String) throws {
    try removeOrphan(VaultBiometricItem(account: account, exactItemAccount: exactItemAccount))
  }

  /// The account owner must already have retired and drained this account.
  /// Run inside the journal deletion step. Exact account services include orphaned items.
  static func removeAccount(
    _ account: VaultBiometricAccount, deleteExactService: (String) throws -> Void
  ) throws {
    for service in account.exactServiceNames {
      try deleteExactService(service)
    }
  }

  private func create(
    _ state: VaultBiometricRecord.State, for scope: VaultBiometricScope
  ) throws -> VaultBiometricRecord {
    try require(nil, for: scope)
    let newRecord = VaultBiometricRecord(state: state, operationID: UUID())
    try save(scope, newRecord.encoded)
    return newRecord
  }

  private func require(_ expected: VaultBiometricRecord?, for scope: VaultBiometricScope) throws {
    guard try record(for: scope) == expected else {
      throw VaultBiometricEnrollmentError.stateChanged
    }
  }
}
