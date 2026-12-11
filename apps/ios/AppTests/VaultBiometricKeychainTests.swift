#if DEBUG && RAIUN_VAULT_LINKED
  import CryptoKit
  import Foundation
  import LocalAuthentication
  import XCTest

  @testable import Raiun

  final class VaultBiometricKeychainTests: XCTestCase {
    private typealias Credential = VaultBiometricKeychain.Credential

    private final class DriverFixture: VaultBiometricKeychain.Driver {
      var adds: [VaultBiometricKeychain.AddRequest] = []
      var copies: [(VaultBiometricKeychain.ItemIdentifier, LAContext, String)] = []
      var probes: [VaultBiometricKeychain.ItemIdentifier] = []
      var exactDeletes: [VaultBiometricKeychain.ItemIdentifier] = []
      var accountDeletes: [String] = []
      var stored: [VaultBiometricKeychain.ItemIdentifier: Data] = [:]
      var addFailure: VaultBiometricKeychain.Failure?
      var copyFailure: VaultBiometricKeychain.Failure?
      var accountDeleteFailure: VaultBiometricKeychain.Failure?
      var willDeleteAccount: (() -> Void)?
      var probeResult = VaultBiometricKeychain.ProbeResult.absent

      func add(_ request: VaultBiometricKeychain.AddRequest) throws {
        adds.append(request)
        if let addFailure { throw addFailure }
        guard stored[request.identifier] == nil else {
          throw VaultBiometricKeychain.Failure.alreadyEnrolled
        }
        stored[request.identifier] = request.payload
      }

      func copy(
        _ identifier: VaultBiometricKeychain.ItemIdentifier, context: LAContext, prompt: String
      ) throws -> Data {
        copies.append((identifier, context, prompt))
        if let copyFailure { throw copyFailure }
        guard let payload = stored[identifier] else {
          throw VaultBiometricKeychain.Failure.unavailable
        }
        return payload
      }

      func probeWithoutPrompt(_ identifier: VaultBiometricKeychain.ItemIdentifier)
        -> VaultBiometricKeychain.ProbeResult
      {
        probes.append(identifier)
        return probeResult
      }

      func delete(_ identifier: VaultBiometricKeychain.ItemIdentifier) throws {
        exactDeletes.append(identifier)
        stored.removeValue(forKey: identifier)
      }

      func deleteAccount(service: String) throws {
        willDeleteAccount?()
        accountDeletes.append(service)
        if let accountDeleteFailure { throw accountDeleteFailure }
        stored = stored.filter { $0.key.service != service }
      }
    }

    private let accountID = "local-account-123"
    private let canonicalAccountKey = VaultBiometricKeychain.accountKey(
      forLocalAccountID: "local-account-123")

    func testEnrollmentAddsOneVersionedAtomicBiometryCurrentSetItem() throws {
      let driver = DriverFixture()
      let keychain = VaultBiometricKeychain(driver: driver)
      let scope = scope(root: "root-a")
      var credential = makeCredential(keyByte: 0x41)
      let expectedKey = credential.wrappingKey

      try keychain.enroll(&credential, for: scope)
      XCTAssertTrue(credential.wrappingKey.isEmpty)

      let request = try XCTUnwrap(driver.adds.first)
      XCTAssertEqual(driver.adds.count, 1)
      XCTAssertEqual(
        request.identifier.service,
        "app.raiun.ios.vault-biometric.v1.\(canonicalAccountKey)")
      XCTAssertEqual(request.identifier.account, digest(scope.canonicalScopeFrame))
      XCTAssertEqual(
        request.protection, .currentBiometrySetWhenPasscodeSetThisDeviceOnly)
      XCTAssertFalse(request.synchronizable)
      XCTAssertEqual(request.payload.count, 8 + 1 + 1 + 2 + 32 + 8)
      XCTAssertEqual(request.payload.prefix(8), Data("RAIUNBIO".utf8))
      XCTAssertEqual(request.payload[8], 1)
      XCTAssertEqual(request.payload[9], 32)
      XCTAssertEqual(Array(request.payload[12..<44]), Array(expectedKey))
      XCTAssertEqual(Array(request.payload.suffix(8)), Array(credential.sealedEnvelope))
    }

    func testAccountBindingHashUsesVersionedPrefixAndExactAccountBytes() {
      var framed = Data("app.raiun.ios.vault-biometric.account.v1\0".utf8)
      framed.append(Data(accountID.utf8))
      XCTAssertEqual(canonicalAccountKey, digest(framed))
      XCTAssertEqual(canonicalAccountKey.count, 64)
      XCTAssertFalse(canonicalAccountKey.contains(accountID))
    }

    func testReadUsesSuppliedContextAndOneFixedPromptWithNoAutomaticRetry() throws {
      let driver = DriverFixture()
      let keychain = VaultBiometricKeychain(driver: driver)
      let scope = scope(root: "root-a")
      var credential = makeCredential(keyByte: 0x25)
      let expectedKey = credential.wrappingKey
      try keychain.enroll(&credential, for: scope)
      XCTAssertTrue(credential.wrappingKey.isEmpty)
      let context = LAContext()

      var returned = try keychain.read(for: scope, context: context)
      XCTAssertEqual(returned.wrappingKey, expectedKey)
      XCTAssertEqual(returned.sealedEnvelope, credential.sealedEnvelope)
      let takenKey = returned.takeWrappingKey()
      XCTAssertEqual(takenKey, expectedKey)
      XCTAssertTrue(returned.wrappingKey.isEmpty)
      returned.wipeWrappingKey()
      XCTAssertEqual(driver.copies.count, 1)
      XCTAssertTrue(driver.copies[0].1 === context)
      XCTAssertEqual(driver.copies[0].2, "Unlock encrypted vault.")

      driver.copyFailure = .cancelled
      XCTAssertThrowsError(try keychain.read(for: scope, context: LAContext())) { error in
        XCTAssertEqual(error as? VaultBiometricKeychain.Failure, .cancelled)
      }
      XCTAssertEqual(driver.copies.count, 2, "one Keychain request per explicit read action")
    }

    func testStatusProbeNeverReadsSecretAndUnknownNeverBecomesAbsent() throws {
      let driver = DriverFixture()
      let keychain = VaultBiometricKeychain(driver: driver)
      let scope = scope(root: "root-a")

      driver.probeResult = .present
      XCTAssertEqual(keychain.status(for: scope), .enrolled)
      driver.probeResult = .absent
      XCTAssertEqual(keychain.status(for: scope), .absent)
      driver.probeResult = .blockedWithoutInteraction
      XCTAssertEqual(keychain.status(for: scope), .unknown)
      XCTAssertEqual(driver.probes.count, 3)
      XCTAssertTrue(driver.copies.isEmpty)
      XCTAssertTrue(driver.adds.isEmpty)
    }

    func testRootAndAccountScopesAreIsolatedAndForgetTargetsOnlyRequestedItems() throws {
      let driver = DriverFixture()
      let keychain = VaultBiometricKeychain(driver: driver)
      let first = scope(root: "root-a")
      let second = scope(root: "root-b")
      let otherAccount = VaultBiometricKeychain.Scope(
        accountKey: VaultBiometricKeychain.accountKey(forLocalAccountID: "different-account"),
        canonicalScopeFrame: Data("account=other\0server=https://cloud.invalid\0root=root-a".utf8))
      var firstCredential = makeCredential(keyByte: 0x19)
      var secondCredential = makeCredential(keyByte: 0x19)
      var otherCredential = makeCredential(keyByte: 0x19)

      try keychain.enroll(&firstCredential, for: first)
      try keychain.enroll(&secondCredential, for: second)
      try keychain.enroll(&otherCredential, for: otherAccount)
      XCTAssertNotEqual(driver.adds[0].identifier.account, driver.adds[1].identifier.account)
      XCTAssertNotEqual(driver.adds[0].identifier.service, driver.adds[2].identifier.service)

      try keychain.forget(first)
      XCTAssertEqual(driver.exactDeletes, [driver.adds[0].identifier])
      try keychain.forgetAccount(accountKey: canonicalAccountKey)
      XCTAssertEqual(
        driver.accountDeletes,
        ["app.raiun.ios.vault-biometric.v1.\(canonicalAccountKey)"])
      XCTAssertEqual(Set(driver.stored.keys), [driver.adds[2].identifier])
    }

    @MainActor
    func testSettingsResetRevokesPendingWorkThenClearsOnlyTheConfirmedAccount() throws {
      let driver = DriverFixture()
      let keychain = VaultBiometricKeychain(driver: driver)
      let otherAccount = VaultBiometricKeychain.Scope(
        accountKey: VaultBiometricKeychain.accountKey(forLocalAccountID: "different-account"),
        canonicalScopeFrame: Data("other-root".utf8))
      for target in [scope(root: "root-a"), scope(root: "root-b"), otherAccount] {
        var credential = makeCredential(keyByte: 0x52)
        try keychain.enroll(&credential, for: target)
      }
      var revoked = false
      driver.willDeleteAccount = { XCTAssertTrue(revoked) }

      let result = VaultBiometricReset.perform(
        accountID: accountID, isCurrent: { true }, revokePending: { revoked = true },
        keychain: keychain)

      XCTAssertEqual(result, .savedUnlocksRemoved)
      XCTAssertEqual(Set(driver.stored.keys), [driver.adds[2].identifier])
      XCTAssertEqual(driver.accountDeletes, [driver.adds[0].identifier.service])
      XCTAssertTrue(driver.copies.isEmpty)
      XCTAssertTrue(driver.probes.isEmpty)
    }

    @MainActor
    func testSettingsResetNeverDeletesForStaleConfirmation() {
      let driver = DriverFixture()
      let keychain = VaultBiometricKeychain(driver: driver)
      var current = true

      XCTAssertEqual(
        VaultBiometricReset.perform(
          accountID: accountID, isCurrent: { false },
          revokePending: { XCTFail("Stale confirmation affected the browser") }, keychain: keychain),
        .stale)
      XCTAssertEqual(
        VaultBiometricReset.perform(
          accountID: accountID, isCurrent: { current }, revokePending: { current = false },
          keychain: keychain), .stale)
      XCTAssertTrue(driver.accountDeletes.isEmpty)
    }

    @MainActor
    func testSettingsResetReportsKeychainFailureWithoutReadingOrDeletingCredentials() throws {
      let driver = DriverFixture()
      let keychain = VaultBiometricKeychain(driver: driver)
      var credential = makeCredential(keyByte: 0x52)
      try keychain.enroll(&credential, for: scope(root: "root-a"))
      driver.accountDeleteFailure = .unavailable

      let result = VaultBiometricReset.perform(
        accountID: accountID, isCurrent: { true }, revokePending: {}, keychain: keychain)

      XCTAssertEqual(result, .failed)
      XCTAssertEqual(driver.accountDeletes, [driver.adds[0].identifier.service])
      XCTAssertEqual(Set(driver.stored.keys), [driver.adds[0].identifier])
      XCTAssertTrue(driver.copies.isEmpty)
    }

    func testInvalidScopeOrCredentialDoesNoKeychainWork() {
      let driver = DriverFixture()
      let keychain = VaultBiometricKeychain(driver: driver)
      let invalidScope = VaultBiometricKeychain.Scope(
        accountKey: "raw-account-id", canonicalScopeFrame: Data("frame".utf8))
      let validScope = scope(root: "root-a")

      var credential = makeCredential(keyByte: 1)
      XCTAssertThrowsError(try keychain.enroll(&credential, for: invalidScope))
      XCTAssertTrue(credential.wrappingKey.isEmpty)
      var invalidCredential = Credential(
        wrappingKey: Data([1]), sealedEnvelope: Data([2]))
      XCTAssertThrowsError(
        try keychain.enroll(&invalidCredential, for: validScope))
      XCTAssertTrue(invalidCredential.wrappingKey.isEmpty)
      var oversizedEnvelope = Credential(
        wrappingKey: Data(repeating: 2, count: 32),
        sealedEnvelope: Data(repeating: 3, count: 4_488))
      XCTAssertThrowsError(try keychain.enroll(&oversizedEnvelope, for: validScope))
      XCTAssertTrue(oversizedEnvelope.wrappingKey.isEmpty)
      XCTAssertThrowsError(try keychain.forgetAccount(accountKey: "raw-account-id"))
      XCTAssertEqual(keychain.status(for: invalidScope), .unknown)
      XCTAssertTrue(driver.adds.isEmpty)
      XCTAssertTrue(driver.exactDeletes.isEmpty)
      XCTAssertTrue(driver.accountDeletes.isEmpty)
      XCTAssertTrue(driver.probes.isEmpty)
    }

    func testDuplicateEnrollmentDoesNotReplaceExistingCredential() throws {
      let driver = DriverFixture()
      let keychain = VaultBiometricKeychain(driver: driver)
      let scope = scope(root: "root-a")
      var original = makeCredential(keyByte: 0x11)
      let originalKey = original.wrappingKey
      try keychain.enroll(&original, for: scope)
      XCTAssertTrue(original.wrappingKey.isEmpty)
      driver.addFailure = .alreadyEnrolled
      var replacement = makeCredential(keyByte: 0x22)

      XCTAssertThrowsError(
        try keychain.enroll(&replacement, for: scope)
      ) { error in
        XCTAssertEqual(error as? VaultBiometricKeychain.Failure, .alreadyEnrolled)
      }
      XCTAssertTrue(replacement.wrappingKey.isEmpty)
      XCTAssertEqual(driver.adds.count, 2)
      XCTAssertEqual(
        try keychain.read(for: scope, context: LAContext()).wrappingKey, originalKey)
    }

    func testMaximumRustEnvelopeFitsTheVersionedPayload() throws {
      let driver = DriverFixture()
      let keychain = VaultBiometricKeychain(driver: driver)
      let scope = scope(root: "root-max")
      var credential = Credential(
        wrappingKey: Data(repeating: 0x68, count: 32),
        sealedEnvelope: Data(repeating: 0xa7, count: 4_487))
      try keychain.enroll(&credential, for: scope)
      XCTAssertTrue(credential.wrappingKey.isEmpty)
      let returned = try keychain.read(for: scope, context: LAContext())
      XCTAssertEqual(returned.wrappingKey.count, 32)
      XCTAssertEqual(returned.sealedEnvelope.count, 4_487)
      XCTAssertEqual(driver.adds[0].payload.count, 4_531)
    }

    func testReadRejectsMalformedVersionAndOversizedStoredPayload() throws {
      let driver = DriverFixture()
      let keychain = VaultBiometricKeychain(driver: driver)
      let scope = scope(root: "root-corrupt")
      var credential = makeCredential(keyByte: 0x51)
      try keychain.enroll(&credential, for: scope)
      let identifier = try XCTUnwrap(driver.adds.first?.identifier)
      var unsupportedVersion = try XCTUnwrap(driver.stored[identifier])
      unsupportedVersion[8] = 2
      driver.stored[identifier] = unsupportedVersion
      XCTAssertThrowsError(try keychain.read(for: scope, context: LAContext())) { error in
        XCTAssertEqual(error as? VaultBiometricKeychain.Failure, .corruptItem)
      }
      driver.stored[identifier] = Data(repeating: 0, count: 4_532)
      XCTAssertThrowsError(try keychain.read(for: scope, context: LAContext())) { error in
        XCTAssertEqual(error as? VaultBiometricKeychain.Failure, .corruptItem)
      }
      XCTAssertEqual(driver.copies.count, 2)
    }

    private func scope(root: String) -> VaultBiometricKeychain.Scope {
      VaultBiometricKeychain.Scope(
        accountKey: canonicalAccountKey,
        canonicalScopeFrame: Data(
          "account=\(accountID)\0server=https://cloud.invalid\0space=drive\0root=\(root)".utf8))
    }

    private func digest(_ data: Data) -> String {
      // SHA-256 is used here to compare the exact non-secret Keychain account binding.
      SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func makeCredential(keyByte: UInt8) -> VaultBiometricKeychain.Credential {
      Credential(
        wrappingKey: Data(repeating: keyByte, count: 32),
        sealedEnvelope: Data(repeating: 0xa5, count: 8))
    }
  }
#endif
