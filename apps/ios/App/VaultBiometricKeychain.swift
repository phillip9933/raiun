#if RAIUN_VAULT_LINKED
  import CryptoKit
  import Foundation
  import LocalAuthentication
  import Security

  struct VaultBiometricKeychain {
    struct Scope: Hashable, Sendable {
      let accountKey: String
      let canonicalScopeFrame: Data
    }

    struct Credential: Sendable {
      var wrappingKey: Data
      let sealedEnvelope: Data

      mutating func takeWrappingKey() -> Data {
        defer { wrappingKey = Data() }
        return wrappingKey
      }

      mutating func wipeWrappingKey() {
        if !wrappingKey.isEmpty { wrappingKey.resetBytes(in: 0..<wrappingKey.count) }
        wrappingKey.removeAll(keepingCapacity: false)
      }
    }

    enum EnrollmentStatus: Equatable, Sendable {
      case enrolled
      case absent
      case unknown
    }

    enum Failure: Error, Equatable {
      case invalidScope
      case invalidCredential
      case corruptItem
      case alreadyEnrolled
      case cancelled
      case unavailable
    }

    enum Protection: Equatable, Sendable {
      case currentBiometrySetWhenPasscodeSetThisDeviceOnly
    }

    struct ItemIdentifier: Hashable, Sendable {
      let service: String
      let account: String
    }

    struct AddRequest: Equatable, Sendable {
      let identifier: ItemIdentifier
      let payload: Data
      let protection: Protection
      let synchronizable: Bool
    }

    enum ProbeResult {
      case present
      case absent
      case blockedWithoutInteraction
    }

    protocol Driver {
      func add(_ request: AddRequest) throws
      func copy(
        _ identifier: ItemIdentifier, context: LAContext, prompt: String
      ) throws -> Data
      func probeWithoutPrompt(_ identifier: ItemIdentifier) -> ProbeResult
      func delete(_ identifier: ItemIdentifier) throws
      func deleteAccount(service: String) throws
    }

    private static let namespace = "app.raiun.ios.vault-biometric.v1."
    private static let payloadMagic = Data("RAIUNBIO".utf8)
    private static let payloadVersion: UInt8 = 1
    private static let wrappingKeyBytes = 32
    private static let maximumEnvelopeBytes = 4_487
    private static let maximumScopeBytes = 4_096
    private static let maximumPayloadBytes = 8 + 1 + 1 + 2 + wrappingKeyBytes + maximumEnvelopeBytes
    private static let prompt = NSLocalizedString(
      "Unlock encrypted vault.", comment: "Reason for biometric access to a saved vault key")

    private let driver: any Driver

    init() {
      driver = SystemVaultBiometricKeychainDriver()
    }

    init(driver: any Driver) {
      self.driver = driver
    }

    static func accountKey(forLocalAccountID accountID: String) -> String {
      var input = Data("app.raiun.ios.vault-biometric.account.v1\0".utf8)
      input.append(Data(accountID.utf8))
      return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }

    func enroll(_ credential: inout Credential, for scope: Scope) throws {
      defer { credential.wipeWrappingKey() }
      let identifier = try itemIdentifier(for: scope)
      guard credential.wrappingKey.count == Self.wrappingKeyBytes,
        (1...Self.maximumEnvelopeBytes).contains(credential.sealedEnvelope.count)
      else { throw Failure.invalidCredential }

      var payload = Self.encode(credential)
      defer { payload.resetBytes(in: 0..<payload.count) }
      do {
        try driver.add(
          AddRequest(
            identifier: identifier, payload: payload,
            protection: .currentBiometrySetWhenPasscodeSetThisDeviceOnly,
            synchronizable: false))
      } catch Failure.alreadyEnrolled {
        throw Failure.alreadyEnrolled
      } catch {
        throw Self.safeFailure(error)
      }
    }

    func read(for scope: Scope, context: LAContext) throws -> Credential {
      let identifier = try itemIdentifier(for: scope)
      var payload: Data
      do {
        payload = try driver.copy(identifier, context: context, prompt: Self.prompt)
      } catch {
        throw Self.safeFailure(error)
      }
      defer { payload.resetBytes(in: 0..<payload.count) }
      return try Self.decode(payload)
    }

    func status(for scope: Scope) -> EnrollmentStatus {
      guard let identifier = try? itemIdentifier(for: scope) else { return .unknown }
      switch driver.probeWithoutPrompt(identifier) {
      case .present: return .enrolled
      case .absent: return .absent
      case .blockedWithoutInteraction: return .unknown
      }
    }

    func forget(_ scope: Scope) throws {
      let identifier = try itemIdentifier(for: scope)
      do {
        try driver.delete(identifier)
      } catch {
        throw Self.safeFailure(error)
      }
    }

    func forgetAccount(accountKey: String) throws {
      guard Self.isLowercaseSHA256(accountKey) else { throw Failure.invalidScope }
      do {
        try driver.deleteAccount(service: Self.namespace + accountKey)
      } catch {
        throw Self.safeFailure(error)
      }
    }

    private func itemIdentifier(for scope: Scope) throws -> ItemIdentifier {
      guard Self.isLowercaseSHA256(scope.accountKey),
        (1...Self.maximumScopeBytes).contains(scope.canonicalScopeFrame.count)
      else { throw Failure.invalidScope }
      let digest = SHA256.hash(data: scope.canonicalScopeFrame)
        .map { String(format: "%02x", $0) }
        .joined()
      return ItemIdentifier(service: Self.namespace + scope.accountKey, account: digest)
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
      value.utf8.count == 64
        && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func encode(_ credential: Credential) -> Data {
      var payload = Data()
      payload.append(payloadMagic)
      payload.append(payloadVersion)
      payload.append(UInt8(wrappingKeyBytes))
      payload.append(UInt16(credential.sealedEnvelope.count).bigEndianBytes)
      payload.append(credential.wrappingKey)
      payload.append(credential.sealedEnvelope)
      return payload
    }

    private static func decode(_ payload: Data) throws -> Credential {
      guard (1...maximumPayloadBytes).contains(payload.count),
        payload.count >= payloadMagic.count + 1 + 1 + 2 + wrappingKeyBytes + 1,
        payload.prefix(payloadMagic.count) == payloadMagic
      else { throw Failure.corruptItem }
      var cursor = payloadMagic.count
      guard payload[cursor] == payloadVersion else { throw Failure.corruptItem }
      cursor += 1
      guard payload[cursor] == UInt8(wrappingKeyBytes) else { throw Failure.corruptItem }
      cursor += 1
      let envelopeLength = Int(payload.readUInt16(at: cursor))
      cursor += 2
      guard (1...maximumEnvelopeBytes).contains(envelopeLength),
        payload.count == cursor + wrappingKeyBytes + envelopeLength
      else { throw Failure.corruptItem }
      let keyRange = cursor..<(cursor + wrappingKeyBytes)
      let envelopeRange = keyRange.upperBound..<payload.count
      return Credential(
        wrappingKey: Data(payload[keyRange]), sealedEnvelope: Data(payload[envelopeRange]))
    }

    private static func safeFailure(_ error: any Error) -> Failure {
      if let failure = error as? Failure { return failure }
      let status = (error as NSError).code
      if status == errSecUserCanceled { return .cancelled }
      if status == errSecDuplicateItem { return .alreadyEnrolled }
      return .unavailable
    }
  }

  private struct SystemVaultBiometricKeychainDriver: VaultBiometricKeychain.Driver {
    func add(_ request: VaultBiometricKeychain.AddRequest) throws {
      guard request.protection == .currentBiometrySetWhenPasscodeSetThisDeviceOnly,
        !request.synchronizable
      else { throw VaultBiometricKeychain.Failure.unavailable }
      var error: Unmanaged<CFError>?
      guard
        let access = SecAccessControlCreateWithFlags(
          kCFAllocatorDefault, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
          .biometryCurrentSet, &error)
      else { throw VaultBiometricKeychain.Failure.unavailable }
      let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: request.identifier.service,
        kSecAttrAccount: request.identifier.account,
        kSecAttrAccessControl: access,
        kSecAttrSynchronizable: false,
        kSecValueData: request.payload,
      ]
      let status = SecItemAdd(query as CFDictionary, nil)
      guard status == errSecSuccess else { throw VaultBiometricKeychain.statusFailure(status) }
    }

    func copy(
      _ identifier: VaultBiometricKeychain.ItemIdentifier, context: LAContext, prompt: String
    ) throws -> Data {
      let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: identifier.service,
        kSecAttrAccount: identifier.account,
        kSecAttrSynchronizable: false,
        kSecReturnData: true,
        kSecMatchLimit: kSecMatchLimitOne,
        kSecUseAuthenticationContext: context,
      ]
      context.localizedReason = prompt
      var result: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &result)
      guard status == errSecSuccess, let payload = result as? Data else {
        throw VaultBiometricKeychain.statusFailure(status)
      }
      return payload
    }

    func probeWithoutPrompt(_ identifier: VaultBiometricKeychain.ItemIdentifier)
      -> VaultBiometricKeychain.ProbeResult
    {
      let context = LAContext()
      context.interactionNotAllowed = true
      let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: identifier.service,
        kSecAttrAccount: identifier.account,
        kSecAttrSynchronizable: false,
        kSecReturnAttributes: true,
        kSecMatchLimit: kSecMatchLimitOne,
        kSecUseAuthenticationContext: context,
      ]
      var result: CFTypeRef?
      return switch SecItemCopyMatching(query as CFDictionary, &result) {
      case errSecSuccess: .present
      case errSecItemNotFound: .absent
      default: .blockedWithoutInteraction
      }
    }

    func delete(_ identifier: VaultBiometricKeychain.ItemIdentifier) throws {
      let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: identifier.service,
        kSecAttrAccount: identifier.account,
        kSecAttrSynchronizable: false,
        kSecUseAuthenticationContext: Self.noninteractiveAuthenticationContext(),
      ]
      let status = SecItemDelete(query as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else {
        throw VaultBiometricKeychain.statusFailure(status)
      }
    }

    func deleteAccount(service: String) throws {
      let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: service,
        kSecAttrSynchronizable: false,
        kSecUseAuthenticationContext: Self.noninteractiveAuthenticationContext(),
      ]
      let status = SecItemDelete(query as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else {
        throw VaultBiometricKeychain.statusFailure(status)
      }
    }

    private static func noninteractiveAuthenticationContext() -> LAContext {
      let context = LAContext()
      context.interactionNotAllowed = true
      return context
    }
  }

  extension VaultBiometricKeychain {
    fileprivate static func statusFailure(_ status: OSStatus) -> Failure {
      if status == errSecDuplicateItem { return .alreadyEnrolled }
      if status == errSecUserCanceled { return .cancelled }
      return .unavailable
    }
  }

  extension UInt16 {
    fileprivate var bigEndianBytes: Data {
      var value = bigEndian
      return Swift.withUnsafeBytes(of: &value) { Data($0) }
    }
  }

  extension Data {
    fileprivate func readUInt16(at offset: Int) -> UInt16 {
      (UInt16(self[index(startIndex, offsetBy: offset)]) << 8)
        | UInt16(self[index(startIndex, offsetBy: offset + 1)])
    }
  }
#endif
