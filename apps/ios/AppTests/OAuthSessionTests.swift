import AppAuth
import Foundation
import RaiunCore
import XCTest

@testable import Raiun

@MainActor
final class OAuthSessionTests: XCTestCase {
  private enum StorageFailure: Error { case unavailable }

  func testCancelledCredentialReadsLeaveTheArchiveUntouched() async throws {
    let binding = makeBinding()
    let archive = try OAuthSession.bind(archive: rawArchive(), binding: binding)
    let session = try OAuthSession(
      archive: archive, binding: binding,
      prepareForUse: { XCTFail("A canceled credential read must not write the marker.") },
      persist: { _ in XCTFail("A canceled credential read must not save the archive.") })

    let operation = Task<Void, Never> {
      withUnsafeCurrentTask { $0?.cancel() }
      do {
        _ = try session.cachedAccessToken()
        XCTFail("A canceled backup request received a token.")
      } catch { XCTAssertTrue(error is CancellationError) }
      do {
        _ = try await session.freshAccessToken()
        XCTFail("A canceled Files request received a token.")
      } catch { XCTAssertTrue(error is CancellationError) }
    }
    await operation.value

    XCTAssertEqual(try session.cachedAccessToken(), "synthetic-access-token")
  }

  func testUnmeteredBackupReadsCachedTokenWithoutWritingTheArchive() throws {
    let binding = makeBinding()
    let archive = try OAuthSession.bind(archive: rawArchive(), binding: binding)
    let session = try OAuthSession(
      archive: archive, binding: binding,
      prepareForUse: { XCTFail("A cached backup token must not write the marker.") },
      persist: { _ in XCTFail("A cached backup token must not save the archive.") })

    XCTAssertEqual(try session.cachedAccessToken(), "synthetic-access-token")
  }

  func testUnmeteredBackupRefusesExpiredTokenWithoutInvalidatingTheSavedSignIn() throws {
    let binding = makeBinding()
    let archive = try OAuthSession.bind(archive: rawArchive(), binding: binding)
    let session = try OAuthSession(
      archive: archive, binding: binding,
      prepareForUse: { XCTFail("An expired token must leave the credential unchanged.") },
      persist: { _ in XCTFail("An expired token must not trigger persistence.") })
    XCTAssertThrowsError(try session.cachedAccessToken(now: .now.addingTimeInterval(7_200))) {
      XCTAssertEqual($0 as? OAuthSessionError, .refreshRequired)
    }
    XCTAssertFalse(try session.serializedArchive().isEmpty)
  }

  func testBoundArchiveCannotMoveBetweenAccountsServersClientsOrProviders() throws {
    let binding = makeBinding()
    let archive = try OAuthSession.bind(archive: rawArchive(), binding: binding)
    for changed in [
      makeBinding(accountID: "22222222-2222-4222-8222-222222222222"),
      makeBinding(server: "https://other-cloud.example.test"),
      makeBinding(clientID: "another-ios-client"),
      makeBinding(issuer: "https://other-id.example.test"),
      makeBinding(authorization: "https://other-id.example.test/authorize"),
      makeBinding(token: "https://other-id.example.test/token"),
    ] {
      XCTAssertThrowsError(
        try OAuthSession(
          archive: archive, binding: changed, prepareForUse: {}, persist: { _ in })
      ) {
        XCTAssertEqual($0 as? OAuthSessionError, .bindingMismatch)
      }
    }
  }

  func testBindingPreservesExactUnicodeIssuerSpelling() throws {
    let composed = makeBinding(issuer: "https://id.example.test/caf\u{00e9}")
    let decomposed = makeBinding(issuer: "https://id.example.test/cafe\u{0301}")
    let archive = try OAuthSession.bind(
      archive: rawArchive(authorizationBinding: composed), binding: composed)
    XCTAssertThrowsError(
      try OAuthSession(
        archive: archive, binding: decomposed, prepareForUse: {}, persist: { _ in })
    ) {
      XCTAssertEqual($0 as? OAuthSessionError, .bindingMismatch)
    }
  }

  func testVerifiedServerUserIDPersistsAndCannotBeReplacedOrOmitted() throws {
    let verified = makeBinding(verifiedServerUserID: "caf\u{00e9}")
    let archive = try OAuthSession.bind(archive: rawArchive(), binding: verified)
    let restored = try OAuthSession(
      archive: archive, binding: verified, prepareForUse: {}, persist: { _ in })
    XCTAssertEqual(restored.binding.verifiedServerUserID, "caf\u{00e9}")
    XCTAssertTrue(verified.matchesVerifiedIdentity(server: verified.server, userID: "caf\u{00e9}"))
    XCTAssertFalse(
      verified.matchesVerifiedIdentity(server: verified.server, userID: "cafe\u{0301}"))
    XCTAssertFalse(
      verified.matchesVerifiedIdentity(
        server: URL(string: "https://other-cloud.example.test")!, userID: "caf\u{00e9}"))
    XCTAssertFalse(
      makeBinding().matchesVerifiedIdentity(server: verified.server, userID: "caf\u{00e9}"))
    for different in [makeBinding(), makeBinding(verifiedServerUserID: "cafe\u{0301}")] {
      XCTAssertThrowsError(
        try OAuthSession(
          archive: archive, binding: different, prepareForUse: {}, persist: { _ in })
      ) { XCTAssertEqual($0 as? OAuthSessionError, .bindingMismatch) }
    }
  }

  func testRawArchiveRequiresBindingAndMalformedDataIsRejected() throws {
    for archive in [try rawArchive(), Data("invalid archive".utf8)] {
      XCTAssertThrowsError(
        try OAuthSession(
          archive: archive, binding: makeBinding(), prepareForUse: {}, persist: { _ in })
      ) {
        XCTAssertEqual($0 as? OAuthSessionError, .invalidArchive)
      }
    }
  }

  func testEmptySavedArchiveReportsInterruptedRefresh() {
    XCTAssertThrowsError(
      try OAuthSession(
        archive: Data(), binding: makeBinding(), prepareForUse: {}, persist: { _ in })
    ) {
      XCTAssertEqual($0 as? OAuthSessionError, .interruptedRefresh)
    }
  }

  func testOriginalAndTokenRequestBindingsAndRedirectAreCheckedBeforeUse() throws {
    let changed = makeBinding(clientID: "other-client")
    let changedToken = makeBinding(token: "https://other-id.example.test/token")
    for raw in [
      try rawArchive(authorizationBinding: changed),
      try rawArchive(tokenBinding: changedToken),
      try rawArchive(redirect: URL(string: "another.app:/oauth")!),
    ] {
      XCTAssertThrowsError(try OAuthSession.bind(archive: raw, binding: makeBinding())) {
        XCTAssertEqual($0 as? OAuthSessionError, .bindingMismatch)
      }
    }
  }

  func testMissingAccessTokenCannotBeAdmittedEvenWithRefreshToken() throws {
    XCTAssertThrowsError(
      try OAuthSession.bind(archive: rawArchive(includeAccessToken: false), binding: makeBinding())
    ) {
      XCTAssertEqual($0 as? OAuthSessionError, .invalidToken)
    }
  }

  #if DEBUG
    func testFilesReadsCachedTokenWithoutOpeningAKeychainWriteWindow() async throws {
      let binding = makeBinding()
      let archive = try OAuthSession.bind(archive: rawArchive(), binding: binding)
      var saved = archive
      var attemptedWrite = false
      let session = try OAuthSession(
        archive: archive, binding: binding,
        prepareForUse: {
          attemptedWrite = true
          saved = Data()
          withUnsafeCurrentTask { $0?.cancel() }
        },
        persist: {
          attemptedWrite = true
          // The production admission check rejects a canceled task before writing.
          try Task.checkCancellation()
          saved = $0
        },
        refreshExecutor: { _, complete in
          XCTFail("A current token did not need the refresh callback")
          complete(nil, OAuthSessionError.refreshFailed)
        })

      let token = try await session.freshAccessToken()

      XCTAssertEqual(token, "synthetic-access-token")
      XCTAssertFalse(attemptedWrite)
      XCTAssertEqual(saved, archive)
      let restored = try OAuthSession(
        archive: saved, binding: binding, prepareForUse: {}, persist: { _ in })
      XCTAssertEqual(try restored.cachedAccessToken(), "synthetic-access-token")
    }

    func testFilesReusesTokenWithoutExpiryWhileUnmeteredBackupRequiresExpiry() async throws {
      let binding = makeBinding()
      let archive = try OAuthSession.bind(archive: rawArchive(expiresIn: nil), binding: binding)
      let session = try OAuthSession(
        archive: archive, binding: binding,
        prepareForUse: { XCTFail("A token with no expiry must not write the marker.") },
        persist: { _ in XCTFail("A token with no expiry must not save the archive.") },
        refreshExecutor: { _, complete in
          XCTFail("AppAuth accepts this token without a refresh.")
          complete(nil, OAuthSessionError.refreshFailed)
        })

      let token = try await session.freshAccessToken()

      XCTAssertEqual(token, "synthetic-access-token")
      XCTAssertThrowsError(try session.cachedAccessToken()) {
        XCTAssertEqual($0 as? OAuthSessionError, .refreshRequired)
      }
    }

    func testExpiredTokenWithoutRefreshTokenLeavesTheArchiveUntouched() async throws {
      let binding = makeBinding()
      let archive = try OAuthSession.bind(
        archive: rawArchive(expiresIn: 0, includeRefreshToken: false), binding: binding)
      let session = try OAuthSession(
        archive: archive, binding: binding,
        prepareForUse: { XCTFail("An unavailable refresh must not write the marker.") },
        persist: { _ in XCTFail("An unavailable refresh must not save the archive.") },
        refreshExecutor: { _, complete in
          XCTFail("A session without a refresh token cannot execute a refresh.")
          complete(nil, OAuthSessionError.refreshFailed)
        })

      do {
        _ = try await session.freshAccessToken()
        XCTFail("An expired access token was returned.")
      } catch { XCTAssertEqual(error as? OAuthSessionError, .refreshFailed) }
    }

    func testPreparationFailurePreventsTokenExecutionAndInvalidatesSession() async throws {
      let binding = makeBinding()
      let archive = try OAuthSession.bind(archive: rawArchive(expiresIn: 1), binding: binding)
      var executed = false
      var persisted = false
      let session = try OAuthSession(
        archive: archive, binding: binding,
        prepareForUse: { throw StorageFailure.unavailable },
        persist: { _ in persisted = true },
        refreshExecutor: { _, complete in
          executed = true
          complete("synthetic-access-token", nil)
        })

      do {
        _ = try await session.freshAccessToken()
        XCTFail("Token returned after preparation failed")
      } catch { XCTAssertEqual(error as? OAuthSessionError, .persistenceFailed) }
      XCTAssertFalse(executed)
      XCTAssertFalse(persisted)
      XCTAssertThrowsError(try session.serializedArchive()) {
        XCTAssertEqual($0 as? OAuthSessionError, .invalidated)
      }
    }

    func testCancellationDuringPreparationLeavesMarkerAndDoesNotExecuteRefresh() async throws {
      let binding = makeBinding()
      let archive = try OAuthSession.bind(archive: rawArchive(expiresIn: 1), binding: binding)
      var durableCredential = archive
      var executed = false
      var persisted = false
      let session = try OAuthSession(
        archive: archive, binding: binding,
        prepareForUse: {
          durableCredential = Data()
          withUnsafeCurrentTask { $0?.cancel() }
        },
        persist: { _ in persisted = true },
        refreshExecutor: { _, complete in
          executed = true
          complete("synthetic-access-token", nil)
        })
      let operation = Task { try await session.freshAccessToken() }

      do {
        _ = try await operation.value
        XCTFail("Cancelled preparation returned a token")
      } catch { XCTAssertTrue(error is CancellationError) }
      XCTAssertTrue(durableCredential.isEmpty)
      XCTAssertFalse(executed)
      XCTAssertFalse(persisted)
      XCTAssertThrowsError(try session.serializedArchive()) {
        XCTAssertEqual($0 as? OAuthSessionError, .invalidated)
      }
    }

    func testRotatedRefreshTokenIsPersistedBeforeAccessTokenIsReturned() async throws {
      let binding = makeBinding()
      let archive = try OAuthSession.bind(archive: rawArchive(expiresIn: 1), binding: binding)
      var saved = archive
      let session = try OAuthSession(
        archive: archive, binding: binding,
        prepareForUse: { saved = Data() }, persist: { saved = $0 },
        refreshExecutor: { state, complete in
          XCTAssertTrue(saved.isEmpty)
          do {
            let response = try self.rotatedResponse(state, expiresIn: 1)
            state.update(with: response, error: nil)
            complete(response.accessToken, nil)
          } catch { complete(nil, error) }
        })

      let token = try await session.freshAccessToken()

      XCTAssertEqual(token, "synthetic-refreshed-access")
      let restored = try OAuthSession(
        archive: saved, binding: binding, prepareForUse: {}, persist: { _ in },
        refreshExecutor: { state, complete in
          XCTAssertEqual(state.refreshToken, "synthetic-rotated-refresh")
          complete(state.lastTokenResponse?.accessToken, nil)
        })
      let restoredToken = try await restored.freshAccessToken()
      XCTAssertEqual(restoredToken, "synthetic-refreshed-access")
    }

    func testPersistenceFailureDiscardsRotatedStateAndPreventsReuse() async throws {
      let binding = makeBinding()
      let archive = try OAuthSession.bind(archive: rawArchive(expiresIn: 1), binding: binding)
      var attemptedSave = false
      var durableCredential = archive
      let session = try OAuthSession(
        archive: archive, binding: binding,
        prepareForUse: { durableCredential = Data() },
        persist: { _ in
          attemptedSave = true
          throw StorageFailure.unavailable
        },
        refreshExecutor: { state, complete in
          do {
            let response = try self.rotatedResponse(state)
            state.update(with: response, error: nil)
            complete(response.accessToken, nil)
          } catch { complete(nil, error) }
        })

      do {
        _ = try await session.freshAccessToken()
        XCTFail("Token returned without durable persistence")
      } catch { XCTAssertEqual(error as? OAuthSessionError, .persistenceFailed) }
      XCTAssertTrue(attemptedSave)
      XCTAssertTrue(durableCredential.isEmpty)
      XCTAssertThrowsError(
        try OAuthSession(
          archive: durableCredential, binding: binding, prepareForUse: {}, persist: { _ in })
      ) {
        XCTAssertEqual($0 as? OAuthSessionError, .interruptedRefresh)
      }
      XCTAssertThrowsError(try session.serializedArchive()) {
        XCTAssertEqual($0 as? OAuthSessionError, .invalidated)
      }
      do {
        _ = try await session.freshAccessToken()
        XCTFail("Session reused after failed persistence")
      } catch { XCTAssertEqual(error as? OAuthSessionError, .invalidated) }
    }

    func testInvalidationRejectsLateRefreshWithoutSavingAndPreventsReuse() async throws {
      let held = HeldRefresh()
      let binding = makeBinding()
      let archive = try OAuthSession.bind(archive: rawArchive(expiresIn: 1), binding: binding)
      var saves = 0
      var durableCredential = archive
      let session = try OAuthSession(
        archive: archive, binding: binding,
        prepareForUse: { durableCredential = Data() }, persist: { _ in saves += 1 },
        refreshExecutor: held.start)
      let operation = Task { try await session.freshAccessToken() }
      await held.waitForRequest()

      XCTAssertTrue(durableCredential.isEmpty)
      XCTAssertThrowsError(
        try OAuthSession(
          archive: durableCredential, binding: binding, prepareForUse: {}, persist: { _ in })
      ) {
        XCTAssertEqual($0 as? OAuthSessionError, .interruptedRefresh)
      }

      session.invalidate()
      held.complete()

      do {
        _ = try await operation.value
        XCTFail("Invalidated session returned a token")
      } catch { XCTAssertEqual(error as? OAuthSessionError, .invalidated) }
      XCTAssertEqual(saves, 0)
      do {
        _ = try await session.freshAccessToken()
        XCTFail("Invalidated session was reused")
      } catch { XCTAssertEqual(error as? OAuthSessionError, .invalidated) }
    }

    func testCancellationSignalRejectsQueuedRefreshBeforePersistence() async throws {
      let held = HeldRefresh()
      let binding = makeBinding()
      let archive = try OAuthSession.bind(archive: rawArchive(expiresIn: 1), binding: binding)
      var saves = 0
      var durableCredential = archive
      let session = try OAuthSession(
        archive: archive, binding: binding,
        prepareForUse: { durableCredential = Data() }, persist: { _ in saves += 1 },
        refreshExecutor: held.start)
      let operation = Task { try await session.freshAccessToken() }
      await held.waitForRequest()

      operation.cancel()
      // Return synchronously, before the main-actor cancellation handler can run.
      held.complete()

      do {
        _ = try await operation.value
        XCTFail("Cancelled refresh returned a token")
      } catch { XCTAssertTrue(error is CancellationError) }
      XCTAssertEqual(saves, 0)
      XCTAssertTrue(durableCredential.isEmpty)
      XCTAssertThrowsError(try session.serializedArchive()) {
        XCTAssertEqual($0 as? OAuthSessionError, .invalidated)
      }
    }

    @MainActor
    private final class HeldRefresh {
      private var state: OIDAuthState?
      private var completion: (@MainActor (String?, (any Error)?) -> Void)?
      private var waiter: CheckedContinuation<Void, Never>?

      func start(
        _ state: OIDAuthState,
        completion: @escaping @MainActor (String?, (any Error)?) -> Void
      ) {
        self.state = state
        self.completion = completion
        waiter?.resume()
        waiter = nil
      }

      func waitForRequest() async {
        if completion != nil { return }
        await withCheckedContinuation { waiter = $0 }
      }

      func complete() {
        completion?(state?.lastTokenResponse?.accessToken, nil)
        completion = nil
        state = nil
      }
    }

    private func rotatedResponse(_ state: OIDAuthState, expiresIn: Int = 3_600) throws
      -> OIDTokenResponse
    {
      OIDTokenResponse(
        request: try XCTUnwrap(state.tokenRefreshRequest()),
        parameters: [
          "access_token": "synthetic-refreshed-access" as NSString,
          "token_type": "Bearer" as NSString, "expires_in": NSNumber(value: expiresIn),
          "refresh_token": "synthetic-rotated-refresh" as NSString,
        ])
    }
  #endif

  private func makeBinding(
    accountID: String = "11111111-1111-4111-8111-111111111111",
    server: String = "https://cloud.example.test", issuer: String = "https://id.example.test",
    clientID: String = "ios-client", authorization: String = "https://id.example.test/authorize",
    token: String = "https://id.example.test/token", verifiedServerUserID: String? = nil
  ) -> OAuthSessionBinding {
    OAuthSessionBinding(
      accountID: accountID, server: URL(string: server)!, issuer: issuer, clientID: clientID,
      authorizationEndpoint: URL(string: authorization)!, tokenEndpoint: URL(string: token)!,
      verifiedServerUserID: verifiedServerUserID)
  }

  private func authorization(
    binding: OAuthSessionBinding, redirect: URL
  ) -> OIDAuthorizationResponse {
    let configuration = OIDServiceConfiguration(
      authorizationEndpoint: binding.authorizationEndpoint, tokenEndpoint: binding.tokenEndpoint,
      issuer: URL(string: binding.issuer)!)
    let request = OIDAuthorizationRequest(
      configuration: configuration, clientId: binding.clientID, clientSecret: nil,
      scopes: ["openid", "profile"], redirectURL: redirect, responseType: OIDResponseTypeCode,
      additionalParameters: nil)
    return OIDAuthorizationResponse(
      request: request,
      parameters: ["code": "synthetic-code" as NSString, "state": request.state! as NSString])
  }

  private func rawArchive(
    authorizationBinding: OAuthSessionBinding? = nil, tokenBinding: OAuthSessionBinding? = nil,
    redirect: URL = OIDCConfiguration.redirectURI, includeAccessToken: Bool = true,
    expiresIn: Int? = 3_600, includeRefreshToken: Bool = true
  ) throws -> Data {
    let response = authorization(binding: authorizationBinding ?? makeBinding(), redirect: redirect)
    let tokenAuthorization =
      tokenBinding.map { authorization(binding: $0, redirect: redirect) } ?? response
    let tokenRequest = try XCTUnwrap(tokenAuthorization.tokenExchangeRequest())
    var parameters: [String: NSObject & NSCopying] = ["token_type": "Bearer" as NSString]
    if includeAccessToken { parameters["access_token"] = "synthetic-access-token" as NSString }
    if let expiresIn { parameters["expires_in"] = NSNumber(value: expiresIn) }
    if includeRefreshToken { parameters["refresh_token"] = "synthetic-refresh-token" as NSString }
    let token = OIDTokenResponse(request: tokenRequest, parameters: parameters)
    let state = OIDAuthState(authorizationResponse: response, tokenResponse: token)
    return try NSKeyedArchiver.archivedData(withRootObject: state, requiringSecureCoding: true)
  }
}
