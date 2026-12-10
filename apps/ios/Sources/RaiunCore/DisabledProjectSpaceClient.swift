import Foundation

/// A verified disabled ordinary project Space from the management Graph inventory.
/// This value does not represent permission to restore or otherwise modify the Space.
public struct DisabledProjectSpace: Identifiable, Hashable, Sendable {
  let accountID: String
  public let id: String
  public let name: String
  public let rootItemID: String
  public let davRoot: URL
}

public enum ProjectSpaceLifecycleError: Error, Equatable, Sendable {
  case changed
  case outcomeUncertain
}

/// Reads the server-authorized all-drive inventory and returns only explicitly trashed projects.
/// Listing permission and management permission are independent; this client grants neither.
public struct DisabledProjectSpaceClient: Sendable {
  private static let maximumPageBytes = 2 * 1_024 * 1_024
  private static let maximumTotalBytes = 16 * 1_024 * 1_024
  private static let maximumPages = 32
  private static let maximumDrives = 10_000
  private static let maximumDrivesPerPage = 5_000
  private static let maximumTextBytes = 4_096
  private static let maximumMutationBytes = 256 * 1_024

  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  /// The caller must revalidate its exact account and active owner scene around each request.
  public func list(
    credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> [DisabledProjectSpace] {
    try await inventory(credential: credential, requireCurrent: requireCurrent)
      .compactMap(\.disabledProject)
  }

  /// Restores only the exact disabled row captured from this account's inventory.
  /// Any failure after dispatch is uncertain; callers must refresh before offering a new attempt.
  public func restore(
    _ captured: DisabledProjectSpace, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    guard captured.accountID.utf8.elementsEqual(account.id.utf8) else {
      throw ProjectSpaceLifecycleError.changed
    }
    let policy = try EndpointPolicy(server: account.server)
    try policy.davRoot(captured.davRoot)
    guard Self.validText(captured.id), Self.validText(captured.name),
      Self.validText(captured.rootItemID)
    else {
      throw ProjectSpaceLifecycleError.changed
    }
    try await requireCurrent()
    try Task.checkCancellation()

    let before = try await inventory(credential: credential, requireCurrent: requireCurrent)
    guard let prior = exactRecord(before, id: captured.id),
      Self.matches(prior, captured: captured), prior.deletedFieldPresent,
      prior.deletedState?.utf8.elementsEqual("trashed".utf8) == true
    else { throw ProjectSpaceLifecycleError.changed }

    let endpoint = try Self.driveEndpoint(server: account.server, driveID: captured.id)
    try policy.sameOrigin(endpoint)
    var mutation = URLRequest(url: endpoint)
    mutation.httpMethod = "PATCH"
    mutation.httpShouldHandleCookies = false
    let authorization = try credential.header()
    mutation.setValue(authorization, forHTTPHeaderField: "Authorization")
    mutation.setValue("application/json", forHTTPHeaderField: "Accept")
    mutation.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    mutation.setValue("text/plain", forHTTPHeaderField: "Content-Type")
    mutation.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    mutation.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    mutation.setValue("T", forHTTPHeaderField: "Restore")
    mutation.httpBody = Data("{}".utf8)
    try Self.validateRestoreRequest(
      mutation, server: account.server, driveID: captured.id, authorization: authorization)

    try await requireCurrent()
    try Task.checkCancellation()
    do {
      let response = try await transport.send(
        mutation, maximumResponseBytes: Self.maximumMutationBytes)
      try await requireCurrent()
      try Task.checkCancellation()
      try Self.validateMutationResponse(response, for: mutation, captured: captured)

      // The pinned server source (reference/opencloud-server/services/graph/pkg/service/v0/drives.go
      // at 4dec1908) returns a formatted Drive, but provider projections can be partial. Accept
      // omitted fields only when a complete fresh inventory confirms the exact restored identity.
      // Any explicit conflicting identity is rejected.
      let after = try await inventory(credential: credential, requireCurrent: requireCurrent)
      guard let restored = exactRecord(after, id: captured.id),
        Self.matches(restored, captured: captured), !restored.deletedFieldPresent
      else { throw CloudError.invalidResponse }
    } catch {
      throw ProjectSpaceLifecycleError.outcomeUncertain
    }
  }

  /// Soft-disables an ordinary project Space. OpenCloud removes member access but retains its data.
  public func disable(
    _ captured: CloudSpace, credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws {
    guard captured.isProject == true, captured.isPersonal != true else {
      throw ProjectSpaceLifecycleError.changed
    }
    let policy = try EndpointPolicy(server: account.server)
    try policy.davRoot(captured.davRoot)
    guard Self.validText(captured.id), Self.validText(captured.name),
      Self.validText(captured.rootItemID)
    else { throw ProjectSpaceLifecycleError.changed }
    try await requireCurrent()
    try Task.checkCancellation()

    let before = try await inventory(credential: credential, requireCurrent: requireCurrent)
    guard let prior = exactRecord(before, id: captured.id),
      Self.matches(prior, captured: captured), !prior.deletedFieldPresent
    else { throw ProjectSpaceLifecycleError.changed }

    let endpoint = try Self.driveEndpoint(server: account.server, driveID: captured.id)
    try policy.sameOrigin(endpoint)
    var mutation = URLRequest(url: endpoint)
    mutation.httpMethod = "DELETE"
    mutation.httpShouldHandleCookies = false
    let authorization = try credential.header()
    mutation.setValue(authorization, forHTTPHeaderField: "Authorization")
    mutation.setValue("application/json", forHTTPHeaderField: "Accept")
    mutation.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    mutation.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    mutation.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
    try Self.validateDisableRequest(
      mutation, server: account.server, driveID: captured.id, authorization: authorization)

    try await requireCurrent()
    try Task.checkCancellation()
    do {
      let response = try await transport.send(mutation, maximumResponseBytes: 1)
      try await requireCurrent()
      try Task.checkCancellation()
      try Self.validateDisableResponse(response, for: mutation)

      let after = try await inventory(credential: credential, requireCurrent: requireCurrent)
      guard let disabled = exactRecord(after, id: captured.id),
        Self.matches(disabled, captured: captured), disabled.deletedFieldPresent,
        disabled.deletedState?.utf8.elementsEqual("trashed".utf8) == true
      else { throw CloudError.invalidResponse }
    } catch {
      throw ProjectSpaceLifecycleError.outcomeUncertain
    }
  }

  private func inventory(
    credential: AccessCredential,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> [DriveRecord] {
    let policy = try EndpointPolicy(server: account.server)
    let initial = account.server.appendingPathComponent("graph/v1.0/drives")
    let scopedTransport = ScopedReadTransport(base: transport, requireCurrent: requireCurrent)
    var next: URL? = initial
    var visited = Set<URL>()
    var driveIDs = Set<Data>()
    var records = [DriveRecord]()
    var totalBytes = 0

    while let url = next {
      try Task.checkCancellation()
      try Self.validatePageURL(url, initial: initial, policy: policy)
      guard visited.insert(url).inserted, visited.count <= Self.maximumPages else {
        throw CloudError.invalidResponse
      }

      var request = URLRequest(url: url)
      request.httpMethod = "GET"
      request.httpShouldHandleCookies = false
      request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
      request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
      request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")

      let response: HTTPResponse
      do {
        response = try await scopedTransport.send(
          request, maximumResponseBytes: Self.maximumPageBytes)
      } catch is CancellationError {
        throw CancellationError()
      } catch let error as CloudError {
        throw error
      } catch {
        throw CloudError.network
      }
      try Task.checkCancellation()
      guard response.contentRange == nil,
        response.url?.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) == true
      else { throw CloudError.invalidResponse }
      guard response.body.count <= Self.maximumPageBytes,
        totalBytes <= Self.maximumTotalBytes - response.body.count
      else { throw CloudError.responseTooLarge }
      guard response.status == 200 else { throw CloudError.http(response.status) }
      totalBytes += response.body.count

      let page = try Self.parsePage(response.body, policy: policy, accountID: account.id)
      for drive in page.drives {
        try Task.checkCancellation()
        guard driveIDs.insert(Data(drive.id.utf8)).inserted,
          driveIDs.count <= Self.maximumDrives
        else { throw CloudError.invalidResponse }
        records.append(drive)
      }

      if let link = page.nextLink {
        guard visited.count < Self.maximumPages,
          let resolved = URL(string: link, relativeTo: url)?.absoluteURL
        else { throw CloudError.invalidResponse }
        try Self.validatePageURL(resolved, initial: initial, policy: policy)
        next = resolved
      } else {
        next = nil
      }
    }

    try Task.checkCancellation()
    try await requireCurrent()
    return records
  }

  private func exactRecord(_ records: [DriveRecord], id: String) -> DriveRecord? {
    let matches = records.filter { $0.id.utf8.elementsEqual(id.utf8) }
    return matches.count == 1 ? matches.first : nil
  }

  private static func matches(_ record: DriveRecord, captured: DisabledProjectSpace) -> Bool {
    record.isOrdinaryProject
      && record.name?.utf8.elementsEqual(captured.name.utf8) == true
      && record.rootItemID?.utf8.elementsEqual(captured.rootItemID.utf8) == true
      && record.davRoot?.absoluteString.utf8.elementsEqual(captured.davRoot.absoluteString.utf8)
        == true
  }

  private static func matches(_ record: DriveRecord, captured: CloudSpace) -> Bool {
    record.isOrdinaryProject
      && record.name?.utf8.elementsEqual(captured.name.utf8) == true
      && record.rootItemID?.utf8.elementsEqual(captured.rootItemID.utf8) == true
      && record.davRoot?.absoluteString.utf8.elementsEqual(captured.davRoot.absoluteString.utf8)
        == true
  }

  private static func driveEndpoint(server: URL, driveID: String) throws -> URL {
    guard
      var parts = URLComponents(
        url: server.appendingPathComponent("graph/v1.0/drives"), resolvingAgainstBaseURL: false)
    else { throw CloudError.invalidEndpoint }
    parts.percentEncodedPath += "/" + (try SpaceMembersEndpoint.segment(driveID))
    guard let endpoint = parts.url else { throw CloudError.invalidEndpoint }
    return endpoint
  }

  private static func validateRestoreRequest(
    _ request: URLRequest, server: URL, driveID: String, authorization: String
  ) throws {
    let expected = try driveEndpoint(server: server, driveID: driveID)
    let headers = request.allHTTPHeaderFields ?? [:]
    guard request.httpMethod == "PATCH", request.httpBodyStream == nil,
      request.url?.absoluteString.utf8.elementsEqual(expected.absoluteString.utf8) == true,
      request.url?.query == nil, request.url?.fragment == nil,
      !request.httpShouldHandleCookies, request.httpBody == Data("{}".utf8),
      request.value(forHTTPHeaderField: "Authorization") == authorization,
      request.value(forHTTPHeaderField: "Content-Type") == "text/plain",
      request.value(forHTTPHeaderField: "Restore") == "T",
      request.value(forHTTPHeaderField: "Accept") == "application/json",
      request.value(forHTTPHeaderField: "Cache-Control") == "no-store",
      request.value(forHTTPHeaderField: "X-Requested-With") == "XMLHttpRequest",
      UUID(uuidString: request.value(forHTTPHeaderField: "X-Request-ID") ?? "") != nil,
      headers.keys.allSatisfy({
        [
          "authorization", "accept", "cache-control", "content-type", "restore", "x-requested-with",
          "x-request-id",
        ]
        .contains($0.lowercased())
      })
    else { throw CloudError.invalidEndpoint }
  }

  private static func validateMutationResponse(
    _ response: HTTPResponse, for request: URLRequest, captured: DisabledProjectSpace
  ) throws {
    guard let responseURL = response.url?.absoluteString,
      let requestURL = request.url?.absoluteString
    else { throw CloudError.invalidResponse }
    guard response.status == 200, response.contentRange == nil,
      response.body.count <= maximumMutationBytes,
      responseURL.utf8.elementsEqual(requestURL.utf8)
    else { throw CloudError.invalidResponse }
    guard !response.body.isEmpty else { return }
    try validateJSONComplexity(response.body)
    guard let drive = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]
    else { throw CloudError.invalidResponse }
    if let rawID = drive["id"] {
      guard let id = rawID as? String, id.utf8.elementsEqual(captured.id.utf8) else {
        throw CloudError.invalidResponse
      }
    }
    if let rawType = drive["driveType"] {
      guard let type = rawType as? String, type == "project" else {
        throw CloudError.invalidResponse
      }
    }
    if drive["@libre.graph.contentType"] != nil {
      throw CloudError.invalidResponse
    }
    if let rawName = drive["name"] {
      guard let name = rawName as? String, name.utf8.elementsEqual(captured.name.utf8) else {
        throw CloudError.invalidResponse
      }
    }
    if let rawRoot = drive["root"] {
      guard let root = rawRoot as? [String: Any] else { throw CloudError.invalidResponse }
      if let rawRootID = root["id"] {
        guard let rootID = rawRootID as? String,
          rootID.utf8.elementsEqual(captured.rootItemID.utf8)
        else { throw CloudError.invalidResponse }
      }
      if let rawDAVRoot = root["webDavUrl"] {
        guard let davRoot = rawDAVRoot as? String,
          davRoot.utf8.elementsEqual(captured.davRoot.absoluteString.utf8)
        else { throw CloudError.invalidResponse }
      }
    }
  }

  private static func validateDisableRequest(
    _ request: URLRequest, server: URL, driveID: String, authorization: String
  ) throws {
    let expected = try driveEndpoint(server: server, driveID: driveID)
    let headers = request.allHTTPHeaderFields ?? [:]
    guard request.httpMethod == "DELETE", request.httpBody == nil, request.httpBodyStream == nil,
      request.url?.absoluteString.utf8.elementsEqual(expected.absoluteString.utf8) == true,
      request.url?.query == nil, request.url?.fragment == nil,
      !request.httpShouldHandleCookies,
      request.value(forHTTPHeaderField: "Authorization") == authorization,
      request.value(forHTTPHeaderField: "Accept") == "application/json",
      request.value(forHTTPHeaderField: "Cache-Control") == "no-store",
      request.value(forHTTPHeaderField: "X-Requested-With") == "XMLHttpRequest",
      UUID(uuidString: request.value(forHTTPHeaderField: "X-Request-ID") ?? "") != nil,
      request.value(forHTTPHeaderField: "Purge") == nil,
      request.value(forHTTPHeaderField: "Content-Type") == nil,
      headers.keys.allSatisfy({
        ["authorization", "accept", "cache-control", "x-requested-with", "x-request-id"]
          .contains($0.lowercased())
      })
    else { throw CloudError.invalidEndpoint }
  }

  private static func validateDisableResponse(_ response: HTTPResponse, for request: URLRequest)
    throws
  {
    guard let responseURL = response.url?.absoluteString,
      let requestURL = request.url?.absoluteString,
      response.status == 204, response.body.isEmpty, response.contentRange == nil,
      responseURL.utf8.elementsEqual(requestURL.utf8)
    else { throw CloudError.invalidResponse }
  }

  private static func validatePageURL(_ url: URL, initial: URL, policy: EndpointPolicy) throws {
    try policy.sameOrigin(url, allowQuery: true)
    guard url.path.utf8.elementsEqual(initial.path.utf8) else {
      throw CloudError.invalidEndpoint
    }
  }

  private static func parsePage(
    _ data: Data, policy: EndpointPolicy, accountID: String
  ) throws -> Page {
    guard data.count <= maximumPageBytes else { throw CloudError.responseTooLarge }
    try validateJSONComplexity(data)
    let object: [String: Any]
    do {
      guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw CloudError.invalidResponse
      }
      object = parsed
    } catch { throw CloudError.invalidResponse }

    guard object["@odata.deltaLink"] == nil,
      let rows = object["value"] as? [[String: Any]], rows.count <= maximumDrivesPerPage
    else { throw CloudError.invalidResponse }
    let nextLink: String?
    if let rawLink = object["@odata.nextLink"] {
      guard let link = rawLink as? String, !link.isEmpty, link.utf8.count <= maximumTextBytes else {
        throw CloudError.invalidResponse
      }
      nextLink = link
    } else {
      nextLink = nil
    }

    var drives = [DriveRecord]()
    for row in rows {
      guard let id = row["id"] as? String, validText(id),
        let name = row["name"] as? String, validText(name)
      else { throw CloudError.invalidResponse }

      let type: String?
      if let rawType = row["driveType"] {
        guard let value = rawType as? String else { throw CloudError.invalidResponse }
        type = value
      } else {
        type = nil
      }

      let contentType: String?
      if let rawContentType = row["@libre.graph.contentType"] {
        guard let value = rawContentType as? String else { throw CloudError.invalidResponse }
        contentType = value
      } else {
        contentType = nil
      }

      guard type == "project", contentType == nil else {
        drives.append(
          DriveRecord(
            id: id, isOrdinaryProject: false, name: nil, rootItemID: nil, davRoot: nil,
            deletedFieldPresent: false, deletedState: nil, disabledProject: nil))
        continue
      }

      guard let root = row["root"] as? [String: Any],
        let rootID = root["id"] as? String, validText(rootID),
        let rawDAVRoot = root["webDavUrl"] as? String, rawDAVRoot.utf8.count <= maximumTextBytes,
        let davRoot = URL(string: rawDAVRoot)
      else { throw CloudError.invalidResponse }
      try policy.davRoot(davRoot)

      let disabledState: String?
      let deletedFieldPresent = root["deleted"] != nil
      if let rawDeleted = root["deleted"] {
        guard let deleted = rawDeleted as? [String: Any] else { throw CloudError.invalidResponse }
        if let rawState = deleted["state"] {
          guard let state = rawState as? String, validText(state) else {
            throw CloudError.invalidResponse
          }
          disabledState = state
        } else {
          disabledState = nil
        }
      } else {
        disabledState = nil
      }

      let item =
        disabledState == "trashed"
        ? DisabledProjectSpace(
          accountID: accountID, id: id, name: name, rootItemID: rootID, davRoot: davRoot) : nil
      drives.append(
        DriveRecord(
          id: id, isOrdinaryProject: true, name: name, rootItemID: rootID, davRoot: davRoot,
          deletedFieldPresent: deletedFieldPresent, deletedState: disabledState,
          disabledProject: item))
    }
    return Page(drives: drives, nextLink: nextLink)
  }

  private static func validText(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= maximumTextBytes
      && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
  }

  private static func validateJSONComplexity(_ data: Data) throws {
    var depth = 0
    var containers = 0
    var quoted = false
    var escaped = false
    for byte in data {
      if quoted {
        if escaped {
          escaped = false
        } else if byte == 92 {
          escaped = true
        } else if byte == 34 {
          quoted = false
        }
      } else if byte == 34 {
        quoted = true
      } else if byte == 91 || byte == 123 {
        depth += 1
        containers += 1
        guard depth <= 32, containers <= 20_000 else { throw CloudError.invalidResponse }
      } else if byte == 93 || byte == 125 {
        depth -= 1
        guard depth >= 0 else { throw CloudError.invalidResponse }
      }
    }
    guard !quoted, depth == 0 else { throw CloudError.invalidResponse }
  }

  private struct Page {
    let drives: [DriveRecord]
    let nextLink: String?
  }

  private struct DriveRecord {
    let id: String
    let isOrdinaryProject: Bool
    let name: String?
    let rootItemID: String?
    let davRoot: URL?
    let deletedFieldPresent: Bool
    let deletedState: String?
    let disabledProject: DisabledProjectSpace?
  }
}
