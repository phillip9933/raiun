import Foundation

/// A verified disabled ordinary project Space from the management Graph inventory.
/// This value does not represent permission to restore or otherwise modify the Space.
public struct DisabledProjectSpace: Identifiable, Hashable, Sendable {
  public let id: String
  public let name: String
  public let rootItemID: String
  public let davRoot: URL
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
    let policy = try EndpointPolicy(server: account.server)
    let initial = account.server.appendingPathComponent("graph/v1.0/drives")
    let scopedTransport = ScopedReadTransport(base: transport, requireCurrent: requireCurrent)
    var next: URL? = initial
    var visited = Set<URL>()
    var driveIDs = Set<Data>()
    var disabled = [DisabledProjectSpace]()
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

      let page = try Self.parsePage(response.body, policy: policy)
      for drive in page.drives {
        try Task.checkCancellation()
        guard driveIDs.insert(Data(drive.id.utf8)).inserted,
          driveIDs.count <= Self.maximumDrives
        else { throw CloudError.invalidResponse }
        if let item = drive.disabledProject { disabled.append(item) }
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
    return disabled
  }

  private static func validatePageURL(_ url: URL, initial: URL, policy: EndpointPolicy) throws {
    try policy.sameOrigin(url, allowQuery: true)
    guard url.path.utf8.elementsEqual(initial.path.utf8) else {
      throw CloudError.invalidEndpoint
    }
  }

  private static func parsePage(_ data: Data, policy: EndpointPolicy) throws -> Page {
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
        drives.append(DriveRecord(id: id, disabledProject: nil))
        continue
      }

      guard let root = row["root"] as? [String: Any],
        let rootID = root["id"] as? String, validText(rootID),
        let rawDAVRoot = root["webDavUrl"] as? String, rawDAVRoot.utf8.count <= maximumTextBytes,
        let davRoot = URL(string: rawDAVRoot)
      else { throw CloudError.invalidResponse }
      try policy.davRoot(davRoot)

      let disabledState: String?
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
        ? DisabledProjectSpace(id: id, name: name, rootItemID: rootID, davRoot: davRoot) : nil
      drives.append(DriveRecord(id: id, disabledProject: item))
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
    let disabledProject: DisabledProjectSpace?
  }
}
