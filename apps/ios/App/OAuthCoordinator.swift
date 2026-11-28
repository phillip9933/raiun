import AppAuth
import Foundation
import RaiunCore
import UIKit

/// The archive contains OAuth secrets. The caller must store it only in the
/// account-bound, device-only Keychain. The access token is a transient value.
struct OAuthSessionResult: Sendable {
    let accountID: String
    let server: URL
    let issuer: String
    let clientID: String
    let serializedAuthState: Data
    let accessToken: String
}

enum OAuthCoordinatorError: Error, Equatable, Sendable, LocalizedError {
    case busy, presentationUnavailable, invalidConfiguration, invalidCallback, authorizationFailed, tokenExchangeFailed, invalidToken, archiveFailed

    var errorDescription: String? {
        switch self {
        case .busy: "Another sign-in is in progress. Finish or cancel it first."
        case .presentationUnavailable: "Sign-in cannot open right now. Return to Raiun and try again."
        case .invalidConfiguration: "The server's sign-in configuration is not supported. Contact your administrator."
        case .invalidCallback: "The sign-in return was invalid. Start sign-in again."
        case .authorizationFailed: "Browser sign-in did not complete. Try again or contact your administrator."
        case .tokenExchangeFailed: "The identity provider could not complete sign-in. Start sign-in again."
        case .invalidToken: "The identity provider returned an unsupported access token."
        case .archiveFailed: "The sign-in session could not be prepared for secure storage."
        }
    }
}

/// One foreground flow at a time. AppAuth owns state generation, S256 PKCE,
/// browser lifecycle and token exchange. No pending callback is persisted.
@MainActor
final class OAuthCoordinator {
    private final class Flow {
        enum Phase { case browser, exchange }
        let id: UUID
        let accountID = UUID().uuidString
        let configuration: OIDCConfiguration
        let agent: CheckedOAuthUserAgent
        var phase = Phase.browser
        var session: (any OIDExternalUserAgentSession)?
        var continuation: CheckedContinuation<OAuthSessionResult, any Error>?
        var expiration: Task<Void, Never>?

        init(id: UUID, configuration: OIDCConfiguration, agent: CheckedOAuthUserAgent,
             continuation: CheckedContinuation<OAuthSessionResult, any Error>) {
            self.id = id
            self.configuration = configuration
            self.agent = agent
            self.continuation = continuation
        }
    }

    private var pending: Flow?

    func signIn(configuration: OIDCConfiguration, presenting: UIViewController) async throws -> OAuthSessionResult {
        guard pending == nil else { throw OAuthCoordinatorError.busy }
        try OAuthCallbackPolicy.validateAuthorizationEndpoint(configuration.authorizationEndpoint)
        guard presenting.viewIfLoaded?.window != nil else { throw OAuthCoordinatorError.presentationUnavailable }
        guard let issuer = URL(string: configuration.issuer) else { throw OAuthCoordinatorError.invalidConfiguration }
        let service = OIDServiceConfiguration(authorizationEndpoint: configuration.authorizationEndpoint,
                                               tokenEndpoint: configuration.tokenEndpoint, issuer: issuer)
        let request = OIDAuthorizationRequest(configuration: service, clientId: configuration.clientID,
                                               clientSecret: nil, scopes: configuration.scopes,
                                               redirectURL: OIDCConfiguration.redirectURI,
                                               responseType: OIDResponseTypeCode, additionalParameters: nil)
        guard let state = request.state, !state.isEmpty,
              request.nonce?.isEmpty == false, request.codeChallenge?.isEmpty == false,
              request.codeChallengeMethod == OIDOAuthorizationRequestCodeChallengeMethodS256,
              request.codeVerifier?.isEmpty == false,
              let native = OIDExternalUserAgentIOS(presenting: presenting, prefersEphemeralSession: true) else {
            throw OAuthCoordinatorError.invalidConfiguration
        }
        let policy = OAuthCallbackPolicy(issuer: configuration.issuer,
                                          requiresIssuer: configuration.authorizationResponseIssParameterSupported)
        let agent = CheckedOAuthUserAgent(native: native, policy: policy, expectedState: state)
        let id = UUID()
        OAuthTokenTransport.install()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let flow = Flow(id: id, configuration: configuration, agent: agent, continuation: continuation)
                pending = flow
                flow.expiration = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(600)) }
                    catch { return }
                    self?.cancel(id: id)
                }
                let session = OIDAuthorizationService.present(request, externalUserAgent: agent) { [weak self] response, error in
                    // AppAuth's authorization callback runs from the native browser lifecycle.
                    self?.authorized(id: id, response: response, error: error)
                }
                if pending?.id == id, flow.phase == .browser { flow.session = session }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.cancel(id: id) }
        }
    }

    func cancel() {
        if let id = pending?.id { cancel(id: id) }
    }

    /// Unrelated URLs cannot cancel or resume a pending flow. Matching callbacks
    /// still pass the same raw policy used by ASWebAuthenticationSession returns.
    @discardableResult
    func resume(url: URL) -> Bool {
        guard OAuthCallbackPolicy.matchesRedirect(url), let flow = pending, flow.phase == .browser else { return false }
        return flow.agent.resume(url: url)
    }

    private func cancel(id: UUID) {
        guard let flow = pending, flow.id == id else { return }
        pending = nil
        flow.expiration?.cancel()
        flow.session?.cancel()
        flow.session = nil
        flow.continuation?.resume(throwing: CancellationError())
        flow.continuation = nil
    }

    private func authorized(id: UUID, response: OIDAuthorizationResponse?, error: Error?) {
        guard let flow = pending, flow.id == id, flow.phase == .browser else { return }
        if let failure = flow.agent.failure {
            finish(id: id, result: .failure(failure))
            return
        }
        guard error == nil, let response, let checked = flow.agent.validatedCallback,
              response.request.clientID == flow.configuration.clientID,
              response.request.redirectURL == OIDCConfiguration.redirectURI,
              response.request.responseType == OIDResponseTypeCode,
              response.state == checked.state, response.authorizationCode == checked.code,
              response.accessToken == nil, response.idToken == nil,
              let exchange = response.tokenExchangeRequest() else {
            let failure: any Error = Self.wasCancelled(error) ? CancellationError() : OAuthCoordinatorError.authorizationFailed
            finish(id: id, result: .failure(failure))
            return
        }
        flow.phase = .exchange
        flow.session = nil
        // The checked raw callback is required above. The auto-exchanging AuthState
        // convenience API would bypass this issuer and duplicate-parameter gate.
        OIDAuthorizationService.perform(exchange, originalAuthorizationResponse: response) { [weak self] token, error in
            self?.exchanged(id: id, authorization: response, token: token, error: error)
        }
    }

    private func exchanged(id: UUID, authorization: OIDAuthorizationResponse, token: OIDTokenResponse?, error: Error?) {
        guard let flow = pending, flow.id == id, flow.phase == .exchange else { return }
        guard error == nil, let token else {
            finish(id: id, result: .failure(OAuthCoordinatorError.tokenExchangeFailed))
            return
        }
        guard let accessToken = token.accessToken, !accessToken.isEmpty,
              accessToken.utf8.allSatisfy({ $0 > 32 && $0 < 127 }),
              token.tokenType?.caseInsensitiveCompare("Bearer") == .orderedSame else {
            finish(id: id, result: .failure(OAuthCoordinatorError.invalidToken))
            return
        }
        let state = OIDAuthState(authorizationResponse: authorization, tokenResponse: token)
        do {
            let archive = try NSKeyedArchiver.archivedData(withRootObject: state, requiringSecureCoding: true)
            let result = OAuthSessionResult(accountID: flow.accountID, server: flow.configuration.server,
                                              issuer: flow.configuration.issuer, clientID: flow.configuration.clientID,
                                              serializedAuthState: archive, accessToken: accessToken)
            finish(id: id, result: .success(result))
        } catch { finish(id: id, result: .failure(OAuthCoordinatorError.archiveFailed)) }
    }

    private func finish(id: UUID, result: Result<OAuthSessionResult, any Error>) {
        guard let flow = pending, flow.id == id else { return }
        pending = nil
        flow.expiration?.cancel()
        flow.session = nil
        flow.continuation?.resume(with: result)
        flow.continuation = nil
    }

    private static func wasCancelled(_ error: Error?) -> Bool {
        guard let error else { return false }
        let native = error as NSError
        guard native.domain == OIDGeneralErrorDomain else { return false }
        return native.code == OIDErrorCode.userCanceledAuthorizationFlow.rawValue ||
            native.code == OIDErrorCode.programCanceledAuthorizationFlow.rawValue
    }
}

/// The native AppAuth agent resumes its supplied session directly. This adapter
/// substitutes a checked session so browser-internal returns cannot bypass policy.
@MainActor
private final class CheckedOAuthUserAgent: NSObject, @preconcurrency OIDExternalUserAgent {
    private let native: OIDExternalUserAgentIOS
    private let policy: OAuthCallbackPolicy
    private let expectedState: String
    private var gate: CheckedOAuthSession?
    private(set) var validatedCallback: OAuthCodeCallback?
    private(set) var failure: (any Error)?

    init(native: OIDExternalUserAgentIOS, policy: OAuthCallbackPolicy, expectedState: String) {
        self.native = native
        self.policy = policy
        self.expectedState = expectedState
        super.init()
    }

    func present(_ request: any OIDExternalUserAgentRequest, session: any OIDExternalUserAgentSession) -> Bool {
        let gate = CheckedOAuthSession(backing: session, policy: policy, expectedState: expectedState,
                                      accepted: { [weak self] in self?.validatedCallback = $0 },
                                      rejected: { [weak self] in self?.failure = $0 })
        self.gate = gate
        return native.present(request, session: gate)
    }

    func dismiss(animated: Bool, completion: @escaping () -> Void) {
        gate = nil
        native.dismiss(animated: animated, completion: completion)
    }

    func resume(url: URL) -> Bool {
        guard let gate else { return false }
        do {
            try gate.resumeExternalUserAgentFlow(url)
            return true
        }
        catch { return false }
    }
}

// AppAuth's Objective-C UI protocols predate Swift actor annotations. This bridge
// is retained and invoked only by the main-actor coordinator/native UI lifecycle.
@MainActor
private final class CheckedOAuthSession: NSObject, @preconcurrency OIDExternalUserAgentSession {
    private let backing: any OIDExternalUserAgentSession
    private let policy: OAuthCallbackPolicy
    private let expectedState: String
    private let accepted: (OAuthCodeCallback) -> Void
    private let rejected: (any Error) -> Void
    private var consumed = false

    init(backing: any OIDExternalUserAgentSession, policy: OAuthCallbackPolicy, expectedState: String,
         accepted: @escaping (OAuthCodeCallback) -> Void, rejected: @escaping (any Error) -> Void) {
        self.backing = backing
        self.policy = policy
        self.expectedState = expectedState
        self.accepted = accepted
        self.rejected = rejected
        super.init()
    }

    func cancel() { backing.cancel() }
    func cancel(withCompletion completion: (() -> Void)?) { backing.cancel(withCompletion: completion) }

    @available(*, deprecated, message: "AppAuth compatibility witness; use the throwing method.")
    func resumeExternalUserAgentFlow(with url: URL) -> Bool {
        do {
            try resumeExternalUserAgentFlow(url)
            return true
        }
        catch { return false }
    }

    // Objective-C's BOOL + NSError** success convention imports as throws -> Void.
    func resumeExternalUserAgentFlow(_ url: URL) throws {
        guard !consumed else { throw OAuthCoordinatorError.invalidCallback }
        consumed = true
        do {
            let callback = try policy.validate(url, expectedState: expectedState)
            accepted(callback)
            try backing.resumeExternalUserAgentFlow(url)
        } catch {
            let failure: any Error = (error as? OAuthCallbackError) ?? OAuthCoordinatorError.invalidCallback
            rejected(failure)
            backing.cancel()
            throw failure
        }
    }

    func failExternalUserAgentFlowWithError(_ error: Error) { backing.failExternalUserAgentFlowWithError(error) }
}

private final class OAuthTokenRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
private enum OAuthTokenTransport {
    // One intentional process-lifetime AppAuth transport, rather than one retained
    // delegate/session per request. AppAuth remains responsible for token requests.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 90
        return URLSession(configuration: configuration, delegate: OAuthTokenRedirectPolicy(), delegateQueue: nil)
    }()

    static func install() { OIDURLSessionProvider.setSession(session) }
}
