import Foundation

/// Ordinary protected public links only. Callers own account-session admission
/// and must not automatically retry an action whose outcome is uncertain.
public struct PublicLinksClient: Sendable {
  private let account: CloudAccount
  private let metadataTransport: any HTTPTransport
  private let actionTransport: any HTTPTransport

  public init(
    account: CloudAccount, metadataTransport: any HTTPTransport = URLSessionTransport(),
    actionTransport: (any HTTPTransport)? = nil
  ) {
    self.account = account
    self.metadataTransport = metadataTransport
    self.actionTransport = actionTransport ?? PublicLinkActionTransport(server: account.server)
  }

  public func create(
    _ draft: PublicLinkDraft, for item: CloudItem, in space: CloudSpace,
    credential: AccessCredential
  ) async throws -> PublicLinkAcknowledgement {
    try Task.checkCancellation()
    guard !draft.password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw PublicLinkError.passwordRequired
    }
    guard PublicLinkPolicy.text(draft.label, maximum: 256),
      PublicLinkPolicy.text(draft.password, maximum: 4_096)
    else { throw PublicLinkError.invalidDraft }
    let inspection = try await inspect(item, in: space, credential: credential)
    try PublicLinkPolicy.validate(draft, capabilities: inspection.capabilities)
    var fields = [
      "space": inspection.item.id, "shareType": "3", "permissions": "1",
      "password": draft.password,
    ]
    if !draft.label.isEmpty { fields["name"] = draft.label }
    if let expiry = draft.expiryString { fields["expireDate"] = expiry }
    let request = try PublicLinkActionPolicy.request(
      server: account.server, fields: fields, credential: credential)
    return try await action(request) {
      try PublicLinkResponseParser.created($0, item: inspection.item)
    }
  }

  public func retrieve(
    shareID: String, for item: CloudItem, in space: CloudSpace, credential: AccessCredential
  ) async throws -> TransientPublicLink {
    _ = try PublicLinkPolicy.encodedID(shareID)
    let inspection = try await inspect(item, in: space, credential: credential)
    _ = try PublicLinkPolicy.managedRow(inspection.rows, shareID: shareID, item: inspection.item)
    let request = try scopedRequest(resourceID: inspection.item.id, credential: credential)
    try Task.checkCancellation()
    let response: HTTPResponse
    do {
      response = try await metadataTransport.send(
        request, maximumResponseBytes: ItemSharingClient.maximumShareBytes)
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as URLError where error.code == .cancelled {
      throw CancellationError()
    } catch let error as CloudError {
      throw error
    } catch { throw CloudError.network }
    try Task.checkCancellation()
    // A second scoped response must independently retain the same association,
    // kind and supported role. The earlier UI/inspection row is never authority.
    let result = try PublicLinkResponseParser.retrieved(
      response, shareID: shareID, item: inspection.item)
    try Task.checkCancellation()
    return result
  }

  public func revoke(
    shareID: String, for item: CloudItem, in space: CloudSpace, credential: AccessCredential
  ) async throws -> PublicLinkAcknowledgement {
    _ = try PublicLinkPolicy.encodedID(shareID)
    let inspection = try await inspect(item, in: space, credential: credential)
    _ = try PublicLinkPolicy.managedRow(inspection.rows, shareID: shareID, item: inspection.item)
    let request = try PublicLinkActionPolicy.request(
      server: account.server, shareID: shareID, credential: credential)
    return try await action(request) {
      try PublicLinkResponseParser.revoked($0, shareID: shareID, resourceID: inspection.item.id)
    }
  }

  private func inspect(_ item: CloudItem, in space: CloudSpace, credential: AccessCredential)
    async throws -> ItemSharingInspection
  {
    try Task.checkCancellation()
    let result = try await ItemSharingClient(account: account, transport: metadataTransport)
      .inspect(item, in: space, credential: credential)
    try Task.checkCancellation()
    guard result.capabilities.publicLinksEnabled else { throw PublicLinkError.unsupported }
    return result
  }

  private func scopedRequest(resourceID: String, credential: AccessCredential) throws -> URLRequest
  {
    let policy = try EndpointPolicy(server: account.server)
    guard
      var parts = URLComponents(
        url: account.server.appendingPathComponent(PublicLinkActionPolicy.route),
        resolvingAgainstBaseURL: false)
    else { throw CloudError.invalidEndpoint }
    parts.queryItems = [
      URLQueryItem(name: "format", value: "json"), URLQueryItem(name: "space", value: resourceID),
    ]
    parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(
      of: "+", with: "%2B")
    guard let url = parts.url else { throw CloudError.invalidEndpoint }
    try policy.sameOrigin(url, allowQuery: true)
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
    request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    return request
  }

  private func action<Value: Sendable>(
    _ request: URLRequest, parse: (HTTPResponse) throws -> Value
  ) async throws -> Value {
    // Policy and cancellation failures before entering the transport are known
    // local failures. Once send starts, failure cannot prove no server change.
    try PublicLinkActionPolicy.admit(request, server: account.server)
    try Task.checkCancellation()
    do {
      let response = try await actionTransport.send(
        request, maximumResponseBytes: PublicLinkResponseParser.maximumBytes)
      try Task.checkCancellation()
      let result = try parse(response)
      try Task.checkCancellation()
      return result
    } catch let error as PublicLinkError {
      if case .serverRejected = error { throw error }
      throw PublicLinkError.outcomeUncertain
    } catch let error as ItemSharingError {
      if case .ocs(let status) = error,
        PublicLinkResponseParser.rejectionStatuses.contains(status)
      {
        throw PublicLinkError.serverRejected(status)
      }
      throw PublicLinkError.outcomeUncertain
    } catch { throw PublicLinkError.outcomeUncertain }
  }
}
