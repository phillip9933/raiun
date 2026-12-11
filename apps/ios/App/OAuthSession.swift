import AppAuth
import Foundation
import OSLog
import RaiunCore
import Synchronization

struct OAuthSessionBinding: Codable, Hashable, Sendable {
  let accountID: String
  let server: URL
  let issuer: String
  let clientID: String
  let authorizationEndpoint: URL
  let tokenEndpoint: URL
  let verifiedServerUserID: String?

  init(
    accountID: String, server: URL, issuer: String, clientID: String, authorizationEndpoint: URL,
    tokenEndpoint: URL, verifiedServerUserID: String? = nil
  ) {
    self.accountID = accountID
    self.server = server
    self.issuer = issuer
    self.clientID = clientID
    self.authorizationEndpoint = authorizationEndpoint
    self.tokenEndpoint = tokenEndpoint
    self.verifiedServerUserID = verifiedServerUserID
  }

  private var identifiers: [String] {
    [
      accountID, server.absoluteString, issuer, clientID,
      authorizationEndpoint.absoluteString, tokenEndpoint.absoluteString,
    ]
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.verifiedServerUserID.map { Array($0.utf8) }
      == rhs.verifiedServerUserID.map { Array($0.utf8) }
      && zip(lhs.identifiers, rhs.identifiers).allSatisfy { pair in
        pair.0.utf8.elementsEqual(pair.1.utf8)
      }
  }

  func hash(into hasher: inout Hasher) {
    for identifier in identifiers { hasher.combine(Array(identifier.utf8)) }
    hasher.combine(verifiedServerUserID.map { Array($0.utf8) })
  }

  func matchesVerifiedIdentity(server: URL, userID: String) -> Bool {
    guard let verifiedServerUserID else { return false }
    return self.server.absoluteString.utf8.elementsEqual(server.absoluteString.utf8)
      && verifiedServerUserID.utf8.elementsEqual(userID.utf8)
  }
}

enum OAuthSessionError: Error, Equatable, Sendable, LocalizedError {
  case invalidArchive, interruptedRefresh, bindingMismatch, invalidToken, invalidated, busy
  case refreshFailed
  case persistenceFailed, identityNotVerified, refreshRequired

  var errorDescription: String? {
    switch self {
    case .invalidArchive:
      String(localized: "The saved sign-in could not be opened. Sign in again.")
    case .interruptedRefresh:
      String(localized: "The last sign-in renewal was interrupted. Sign in again.")
    case .bindingMismatch:
      "The saved sign-in does not match this account. Sign in again."
    case .invalidToken, .refreshFailed:
      "The sign-in session could not be renewed. Sign in again."
    case .invalidated: "This sign-in session is no longer available. Sign in again."
    case .busy: "This account is already renewing its sign-in. Try again shortly."
    case .persistenceFailed:
      "The renewed sign-in could not be saved securely. Sign in again."
    case .identityNotVerified:
      String(localized: "Raiun could not verify that this sign-in belongs to the saved account.")
    case .refreshRequired:
      String(
        localized:
          "Open Files on an unmetered connection to renew your sign-in, then review this backup again."
      )
    }
  }
}

// Cancellation can arrive off the main actor while a token callback is queued.
// The lock makes that signal visible before persistence or token delivery.
private final class OAuthRefreshCancellation: Sendable {
  private let value = Mutex(false)
  var isCancelled: Bool { value.withLock { $0 } }
  func cancel() { value.withLock { $0 = true } }
}

/// The caller must check account admission before each call and again before
/// using the returned token. Invalidate before removing, locking or replacing an
/// account. Archives contain secrets and belong only in device-only Keychain.
/// prepareForUse must durably replace the existing Keychain value with an empty
/// marker before a refresh can rotate credentials. Cached reads leave it intact.
/// persist replaces the marker with the complete refreshed archive.
/// An empty marker after interruption or failure means sign-in is required;
/// it must never fall back to a previous archive. The caller owns account removal.
@MainActor
final class OAuthSession {
  private struct Archive: Codable {
    let version: Int
    let binding: OAuthSessionBinding
    let authState: Data
  }

  private struct Pending {
    let id: UUID
    let continuation: CheckedContinuation<String, any Error>
    let cancellation: OAuthRefreshCancellation
  }

  private static let maximumArchiveBytes = 2 * 1_024 * 1_024
  private static let logger = Logger(subsystem: "app.raiun.ios", category: "OAuthSession")
  let binding: OAuthSessionBinding
  private var state: OIDAuthState?
  private let prepareForUse: @MainActor () throws -> Void
  private let persist: @MainActor (Data) throws -> Void
  private var pending: Pending?

  #if DEBUG
    // DEV-LIMIT(IOS-004): Test-only refresh injection. Release always uses AppAuth.
    typealias RefreshCompletion = @MainActor (String?, (any Error)?) -> Void
    typealias RefreshExecutor = @MainActor (OIDAuthState, @escaping RefreshCompletion) -> Void
    private var refreshExecutor: RefreshExecutor?

    convenience init(
      archive: Data, binding: OAuthSessionBinding,
      prepareForUse: @escaping @MainActor () throws -> Void,
      persist: @escaping @MainActor (Data) throws -> Void,
      refreshExecutor: @escaping RefreshExecutor
    ) throws {
      try self.init(
        archive: archive, binding: binding, prepareForUse: prepareForUse, persist: persist)
      self.refreshExecutor = refreshExecutor
    }
  #endif

  init(
    archive: Data, binding: OAuthSessionBinding,
    prepareForUse: @escaping @MainActor () throws -> Void,
    persist: @escaping @MainActor (Data) throws -> Void
  ) throws {
    guard !archive.isEmpty else {
      Self.logger.error("RaiunOAuthArchive: restore found an interrupted refresh")
      throw OAuthSessionError.interruptedRefresh
    }
    guard archive.count <= Self.maximumArchiveBytes,
      let saved = try? JSONDecoder().decode(Archive.self, from: archive), saved.version == 1
    else {
      Self.logger.error("RaiunOAuthArchive: restore rejected the envelope")
      throw OAuthSessionError.invalidArchive
    }
    guard saved.binding == binding else { throw OAuthSessionError.bindingMismatch }
    let restored: OIDAuthState
    do { restored = try Self.decode(saved.authState) } catch {
      Self.logger.error("RaiunOAuthArchive: restore could not decode AppAuth state")
      throw error
    }
    try Self.validate(restored, binding: binding)
    self.binding = binding
    self.state = restored
    self.prepareForUse = prepareForUse
    self.persist = persist
  }

  /// Use once for a newly authorized AppAuth archive, before its first Keychain
  /// write. Restore through the initializer, never rebind old data.
  static func bind(archive: Data, binding: OAuthSessionBinding) throws -> Data {
    let state: OIDAuthState
    do { state = try decode(archive) } catch {
      logger.error("RaiunOAuthArchive: initial sign-in could not decode AppAuth state")
      throw error
    }
    try validate(state, binding: binding)
    return try encode(state, binding: binding)
  }

  func serializedArchive() throws -> Data {
    guard let state else { throw OAuthSessionError.invalidated }
    // A refresh may already have rotated credentials before its callback arrives.
    guard pending == nil else { throw OAuthSessionError.busy }
    try Self.validate(state, binding: binding)
    return try Self.encode(state, binding: binding)
  }

  /// Supplies an admitted token without invoking the identity provider.
  /// Require a known expiry when network renewal is disallowed.
  func cachedAccessToken(now: Date = .now) throws -> String {
    try Task.checkCancellation()
    guard let state else { throw OAuthSessionError.invalidated }
    guard pending == nil else { throw OAuthSessionError.busy }
    try Self.validate(state, binding: binding)
    guard let token = Self.currentAccessToken(in: state, now: now, allowUnknownExpiry: false) else {
      throw OAuthSessionError.refreshRequired
    }
    try Task.checkCancellation()
    return token
  }

  private static func currentAccessToken(
    in state: OIDAuthState, now: Date, allowUnknownExpiry: Bool
  ) -> String? {
    guard let response = state.lastTokenResponse, let token = response.accessToken else {
      return nil
    }
    guard let expiry = response.accessTokenExpirationDate else {
      // AppAuth reuses a token without an expiry rather than contacting the provider.
      return allowUnknownExpiry ? token : nil
    }
    return expiry > now.addingTimeInterval(60) ? token : nil
  }

  func freshAccessToken() async throws -> String {
    try Task.checkCancellation()
    guard let state else { throw OAuthSessionError.invalidated }
    guard pending == nil else { throw OAuthSessionError.busy }
    do { try Self.validate(state, binding: binding) } catch {
      invalidate()
      throw error
    }
    if let token = Self.currentAccessToken(in: state, now: .now, allowUnknownExpiry: true) {
      try Task.checkCancellation()
      return token
    }
    // AppAuth cannot make a refresh request without a refresh token.
    guard state.refreshToken?.isEmpty == false else { throw OAuthSessionError.refreshFailed }
    let id = UUID()
    let cancellation = OAuthRefreshCancellation()
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      let token = try await withCheckedThrowingContinuation { continuation in
        let operation = Pending(id: id, continuation: continuation, cancellation: cancellation)
        pending = operation
        guard !cancellation.isCancelled else {
          cancel(id: id)
          return
        }
        do { try prepareForUse() } catch {
          guard pending?.id == id else { return }
          stateDiscarded(operation, error: OAuthSessionError.persistenceFailed)
          return
        }
        guard pending?.id == id, self.state != nil else { return }
        guard !cancellation.isCancelled else {
          cancel(id: id)
          return
        }
        refresh(state, id: id)
      }
      if Task.isCancelled {
        invalidate()
        throw CancellationError()
      }
      return token
    } onCancel: { [weak self] in
      cancellation.cancel()
      Task { @MainActor in self?.cancel(id: id) }
    }
  }

  func invalidate() {
    state = nil
    let operation = pending
    pending = nil
    operation?.continuation.resume(throwing: OAuthSessionError.invalidated)
  }

  private func cancel(id: UUID) {
    guard pending?.id == id else { return }
    state = nil
    let operation = pending
    pending = nil
    operation?.continuation.resume(throwing: CancellationError())
  }

  private func refresh(_ state: OIDAuthState, id: UUID) {
    #if DEBUG
      if let refreshExecutor {
        refreshExecutor(state) { [weak self] token, error in
          self?.received(id: id, token: token, error: error)
        }
        return
      }
    #endif
    OAuthTokenTransport.install()
    // AppAuth documents this callback on the main thread and owns token refresh,
    // including nonce checks and refresh-token rotation. It has no cancel handle.
    state.performAction { [weak self] token, _, error in
      self?.received(id: id, token: token, error: error)
    }
  }

  private func received(id: UUID, token: String?, error: (any Error)?) {
    guard let operation = pending, operation.id == id, let state else { return }
    guard !operation.cancellation.isCancelled else {
      cancel(id: id)
      return
    }
    do {
      guard error == nil else { throw OAuthSessionError.refreshFailed }
      try Self.validate(state, binding: binding)
      guard let token, let recorded = state.lastTokenResponse?.accessToken,
        token.utf8.elementsEqual(recorded.utf8)
      else { throw OAuthSessionError.invalidToken }
      let archive = try Self.encode(state, binding: binding)
      guard !operation.cancellation.isCancelled else { throw CancellationError() }
      do { try persist(archive) } catch { throw OAuthSessionError.persistenceFailed }
      // Persistence may synchronously invalidate the session after an admission
      // check. Never release credentials from that removed or replaced account.
      guard pending?.id == id, self.state != nil else { return }
      guard !operation.cancellation.isCancelled else { throw CancellationError() }
      pending = nil
      operation.continuation.resume(returning: token)
    } catch {
      guard pending?.id == id else { return }
      stateDiscarded(operation, error: error)
    }
  }

  private func stateDiscarded(_ operation: Pending, error: any Error) {
    state = nil
    pending = nil
    operation.continuation.resume(throwing: error)
  }

  private static func decode(_ archive: Data) throws -> OIDAuthState {
    guard archive.count <= maximumArchiveBytes else { throw OAuthSessionError.invalidArchive }
    do {
      guard
        let state = try NSKeyedUnarchiver.unarchivedObject(
          ofClass: OIDAuthState.self, from: archive)
      else { throw OAuthSessionError.invalidArchive }
      return state
    } catch { throw OAuthSessionError.invalidArchive }
  }

  private static func encode(_ state: OIDAuthState, binding: OAuthSessionBinding) throws -> Data {
    do {
      let authState = try NSKeyedArchiver.archivedData(
        withRootObject: state, requiringSecureCoding: true)
      let archive = try JSONEncoder().encode(
        Archive(version: 1, binding: binding, authState: authState))
      guard archive.count <= maximumArchiveBytes else { throw OAuthSessionError.invalidArchive }
      return archive
    } catch {
      logger.error("RaiunOAuthArchive: could not encode saved AppAuth state")
      throw OAuthSessionError.invalidArchive
    }
  }

  private static func validate(_ state: OIDAuthState, binding: OAuthSessionBinding) throws {
    try validateBinding(binding)
    let authorization: OIDAuthorizationResponse? = state.lastAuthorizationResponse
    guard let authorization, state.authorizationError == nil,
      state.lastRegistrationResponse == nil, let token = state.lastTokenResponse
    else { throw OAuthSessionError.invalidToken }
    let request = authorization.request
    try validateService(request.configuration, binding: binding)
    guard exact(request.clientID, binding.clientID), request.clientSecret == nil,
      exact(request.redirectURL?.absoluteString, OIDCConfiguration.redirectURI.absoluteString),
      request.responseType == OIDResponseTypeCode,
      request.state?.isEmpty == false, exact(authorization.state, request.state),
      request.nonce?.isEmpty == false, request.codeVerifier?.isEmpty == false,
      request.codeChallenge?.isEmpty == false,
      request.codeChallengeMethod == OIDOAuthorizationRequestCodeChallengeMethodS256,
      authorization.authorizationCode?.isEmpty == false,
      authorization.accessToken == nil, authorization.idToken == nil,
      request.additionalParameters?.isEmpty != false
    else { throw OAuthSessionError.bindingMismatch }
    try validateService(token.request.configuration, binding: binding)
    guard exact(token.request.clientID, binding.clientID), token.request.clientSecret == nil,
      token.request.additionalParameters?.isEmpty != false,
      token.request.additionalHeaders?.isEmpty != false
    else { throw OAuthSessionError.bindingMismatch }
    switch token.request.grantType {
    case OIDGrantTypeAuthorizationCode:
      guard
        exact(
          token.request.redirectURL?.absoluteString, OIDCConfiguration.redirectURI.absoluteString),
        exact(token.request.authorizationCode, authorization.authorizationCode),
        exact(token.request.codeVerifier, request.codeVerifier)
      else { throw OAuthSessionError.bindingMismatch }
    case OIDGrantTypeRefreshToken:
      guard token.request.redirectURL == nil, token.request.authorizationCode == nil,
        token.request.codeVerifier == nil, token.request.refreshToken?.isEmpty == false
      else { throw OAuthSessionError.bindingMismatch }
    default: throw OAuthSessionError.bindingMismatch
    }
    guard let accessToken = token.accessToken, !accessToken.isEmpty,
      accessToken.utf8.allSatisfy({ $0 > 32 && $0 < 127 }),
      token.tokenType?.caseInsensitiveCompare("Bearer") == .orderedSame, state.isAuthorized
    else { throw OAuthSessionError.invalidToken }
    if let refreshToken = state.refreshToken, refreshToken.isEmpty {
      throw OAuthSessionError.invalidToken
    }
  }

  private static func validateBinding(_ binding: OAuthSessionBinding) throws {
    guard !binding.accountID.isEmpty, !binding.clientID.isEmpty,
      !binding.accountID.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.contains($0)
      }),
      !binding.clientID.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.contains($0)
      }),
      let issuer = URL(string: binding.issuer)
    else { throw OAuthSessionError.bindingMismatch }
    if let userID = binding.verifiedServerUserID {
      guard !userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        userID.utf8.count <= 1_024,
        !userID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      else { throw OAuthSessionError.bindingMismatch }
    }
    try validateHTTPS(binding.server, allowQuery: false)
    guard !binding.server.path.hasSuffix("/") else { throw OAuthSessionError.bindingMismatch }
    try validateHTTPS(issuer, allowQuery: false)
    try validateHTTPS(binding.tokenEndpoint, allowQuery: true)
    do {
      try OAuthCallbackPolicy.validateAuthorizationEndpoint(binding.authorizationEndpoint)
    } catch { throw OAuthSessionError.bindingMismatch }
  }

  private static func validateHTTPS(_ url: URL, allowQuery: Bool) throws {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme?.lowercased() == "https", parts.host?.isEmpty == false,
      parts.user == nil, parts.password == nil, parts.fragment == nil,
      allowQuery || parts.query == nil,
      parts.port == nil || (1...65_535).contains(parts.port ?? 0)
    else { throw OAuthSessionError.bindingMismatch }
  }

  private static func validateService(
    _ service: OIDServiceConfiguration, binding: OAuthSessionBinding
  ) throws {
    guard let issuer = URL(string: binding.issuer),
      exact(service.issuer?.absoluteString, issuer.absoluteString),
      exact(
        service.authorizationEndpoint.absoluteString, binding.authorizationEndpoint.absoluteString),
      exact(service.tokenEndpoint.absoluteString, binding.tokenEndpoint.absoluteString)
    else { throw OAuthSessionError.bindingMismatch }
  }

  private static func exact(_ lhs: String?, _ rhs: String?) -> Bool {
    guard let lhs, let rhs else { return false }
    return lhs.utf8.elementsEqual(rhs.utf8)
  }
}
