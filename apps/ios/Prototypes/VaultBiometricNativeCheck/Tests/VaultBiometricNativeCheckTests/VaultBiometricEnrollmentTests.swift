import Foundation
import XCTest

@testable import VaultBiometricNativeCheck

final class VaultBiometricEnrollmentTests: XCTestCase {
  private enum FixtureError: Error, Equatable {
    case duplicate
    case unavailable
  }

  private final class Storage {
    var metadata: [String: Data] = [:]
    var items: Set<String> = []
    var refusesWrites = false
    var refusesDeletes = false

    var enrollment: VaultBiometricEnrollment {
      VaultBiometricEnrollment(
        load: { self.metadata[$0.handleDigest] },
        save: { scope, data in
          guard !self.refusesWrites else { throw FixtureError.unavailable }
          self.metadata[scope.handleDigest] = data
        },
        deletePassword: { item in
          guard !self.refusesDeletes else { throw FixtureError.unavailable }
          self.items.remove(item.itemAccount)
        })
    }

    func insert(_ item: VaultBiometricItem) throws {
      guard items.insert(item.itemAccount).inserted else { throw FixtureError.duplicate }
    }
  }

  private func scope(
    account: String = "account", server: String = "https://example.invalid/cloud",
    kind: VaultBiometricScope.Kind = .space, space: String = "space", root: String = "root"
  ) throws -> VaultBiometricScope {
    try VaultBiometricScope(accountID: account, savedServer: server, kind: kind,
                            spaceID: space, rootID: root)
  }

  func testDigestMatchesRehearsalAndChangesWithEveryBoundField() throws {
    let base = try scope()
    XCTAssertEqual(base.account.accountDigest, "001f26e2bcd9417039a2c7674883afd19ce10b4d2c3c9e777df6370581649738")
    XCTAssertEqual(base.handleDigest, "c814b1aa6f646e6874fde52ec7507827334122c28b743ebff1c6d4d2f7540275")
    let distinct = try [
      scope(account: "another"), scope(server: "https://example.invalid/other"),
      scope(kind: .folder), scope(space: "another"), scope(root: "another"),
    ]
    XCTAssertEqual(Set(([base] + distinct).map(\.handleDigest)).count, 6)
    XCTAssertNotEqual(try scope(root: "\u{e9}"), try scope(root: "e\u{301}"))
    XCTAssertNotEqual(try scope(account: "\u{e9}").account, try scope(account: "e\u{301}").account)
    XCTAssertThrowsError(try scope(root: ""))
    XCTAssertThrowsError(try scope(root: "embedded\0nul"))
    XCTAssertThrowsError(try scope(root: String(repeating: "a", count: 4_097)))
  }

  func testRecordIsBoundedAndMalformedMetadataFailsClosed() throws {
    let storage = Storage()
    let target = try scope()
    let declined = try storage.enrollment.decline(for: target)
    let bytes = declined.encoded
    XCTAssertEqual(bytes.count, 18)
    XCTAssertEqual(try VaultBiometricRecord(encoded: bytes), declined)
    let invalidValues = [Data(bytes.dropLast()), bytes + Data([0]), Data([1, 0]) + bytes.dropFirst(2),
                         Data([2]) + bytes.dropFirst()]
    for malformed in invalidValues {
      storage.metadata[target.handleDigest] = malformed
      let item = VaultBiometricItem(scope: target, operationID: declined.operationID)
      XCTAssertThrowsError(try storage.enrollment.permitsRead(item) { true })
      XCTAssertThrowsError(try storage.enrollment.removeOrphan(item))
    }
  }

  func testDeclineResetRejectsStaleOperationsAndActivationIsInsertOnly() throws {
    let storage = Storage()
    let target = try scope()
    let first = try storage.enrollment.decline(for: target)
    XCTAssertThrowsError(try storage.enrollment.begin(for: target))
    try storage.enrollment.reset(for: target, expected: first)
    let pending = try storage.enrollment.begin(for: target)
    XCTAssertThrowsError(try storage.enrollment.reset(for: target, expected: first))
    XCTAssertFalse(try storage.enrollment.permitsRead(pending) { true })
    try storage.enrollment.activate(pending, admitsCurrentOperation: { true },
                                  withAdmissionBarrier: { try $0(true) }, insertPassword: storage.insert)
    XCTAssertTrue(try storage.enrollment.permitsRead(pending) { true })
    XCTAssertFalse(try storage.enrollment.permitsRead(pending) { false })
    XCTAssertThrowsError(
      try storage.enrollment.activate(pending, admitsCurrentOperation: { true },
                                  withAdmissionBarrier: { try $0(true) }, insertPassword: storage.insert))
    XCTAssertThrowsError(try storage.enrollment.removeOrphan(pending))
  }

  func testDuplicateOrRetiredInsertionCannotAuthorizeRead() throws {
    let storage = Storage()
    let target = try scope()
    let pending = try storage.enrollment.begin(for: target)
    try storage.insert(pending)
    XCTAssertThrowsError(
      try storage.enrollment.activate(pending, admitsCurrentOperation: { true },
                                  withAdmissionBarrier: { try $0(true) }, insertPassword: storage.insert)
    ) { error in
      XCTAssertEqual(error as? FixtureError, .duplicate)
    }
    XCTAssertFalse(try storage.enrollment.permitsRead(pending) { true })
    XCTAssertThrowsError(try storage.enrollment.removeOrphan(pending))
    try storage.enrollment.revoke(pending)
    let revoked = try XCTUnwrap(storage.enrollment.record(for: target))
    try storage.enrollment.reset(for: target, expected: revoked)

    let retired = try storage.enrollment.begin(for: target)
    var admitted = true
    XCTAssertThrowsError(
      try storage.enrollment.activate(retired, admitsCurrentOperation: { admitted },
                                  withAdmissionBarrier: { try $0(admitted) }) { item in
        try storage.insert(item)
        admitted = false
      }
    ) { error in
      XCTAssertEqual(error as? VaultBiometricEnrollmentError, .admissionRetired)
    }
    // Reconstruct the state layer to model restart. Pending remains inaccessible.
    XCTAssertFalse(try storage.enrollment.permitsRead(retired) { true })
    try storage.enrollment.revoke(retired)
    XCTAssertTrue(storage.items.isEmpty)
  }

  func testFailedCommitAndDeletionKeepItemsUnavailableUntilRetry() throws {
    let storage = Storage()
    let target = try scope()
    let item = try storage.enrollment.begin(for: target)
    XCTAssertThrowsError(
      try storage.enrollment.activate(item, admitsCurrentOperation: { true },
                                  withAdmissionBarrier: { try $0(true) }) { item in
        try storage.insert(item)
        storage.refusesWrites = true
      })
    XCTAssertFalse(try storage.enrollment.permitsRead(item) { true })
    storage.refusesWrites = false
    storage.refusesDeletes = true
    XCTAssertThrowsError(try storage.enrollment.revoke(item))
    XCTAssertEqual(try storage.enrollment.record(for: target)?.state, .revoked)
    XCTAssertFalse(try storage.enrollment.permitsRead(item) { true })
    let revoked = try XCTUnwrap(storage.enrollment.record(for: target))
    XCTAssertThrowsError(try storage.enrollment.reset(for: target, expected: revoked))
    storage.refusesDeletes = false
    try storage.enrollment.revoke(item)
    try storage.enrollment.reset(for: target, expected: revoked)
    XCTAssertNil(try storage.enrollment.record(for: target))
    XCTAssertTrue(storage.items.isEmpty)
  }

  func testOrphanAndAccountCleanupSelectOnlyExactItemsAndServices() throws {
    let storage = Storage()
    let target = try scope()
    let orphan = VaultBiometricItem(scope: target, operationID: UUID())
    let current = try storage.enrollment.begin(for: target)
    let other = VaultBiometricItem(scope: try scope(account: "another"), operationID: orphan.operationID)
    try storage.insert(orphan)
    try storage.insert(other)
    try storage.enrollment.activate(current, admitsCurrentOperation: { true },
                                  withAdmissionBarrier: { try $0(true) }, insertPassword: storage.insert)
    try storage.enrollment.removeOrphan(orphan)
    XCTAssertEqual(storage.items, Set([current.itemAccount, other.itemAccount]))
    XCTAssertThrowsError(try storage.enrollment.revoke(orphan))
    XCTAssertTrue(try storage.enrollment.permitsRead(current) { true })

    let account = target.account
    XCTAssertThrowsError(
      try storage.enrollment.removeOrphan(for: account, exactItemAccount: ".." + orphan.itemAccount))
    XCTAssertThrowsError(
      try storage.enrollment.removeOrphan(for: account, exactItemAccount: current.itemAccount))
    try storage.enrollment.revoke(for: account, exactItemAccount: current.itemAccount)
    XCTAssertFalse(try storage.enrollment.permitsRead(current) { true })
    try storage.insert(orphan)
    storage.metadata.removeValue(forKey: target.handleDigest)
    try storage.enrollment.removeOrphan(for: account, exactItemAccount: orphan.itemAccount)
    XCTAssertEqual(storage.items, Set([other.itemAccount]))

    var removed: [String] = []
    XCTAssertThrowsError(try VaultBiometricEnrollment.removeAccount(account) { service in
      if service == account.metadataService { throw FixtureError.unavailable }
      removed.append(service)
    })
    XCTAssertEqual(removed, [account.passwordService])
    try VaultBiometricEnrollment.removeAccount(account) { removed.append($0) }
    XCTAssertEqual(removed, [account.passwordService, account.passwordService, account.metadataService])
    XCTAssertFalse(other.scope.account.exactServiceNames.contains { removed.contains($0) })
  }
}
