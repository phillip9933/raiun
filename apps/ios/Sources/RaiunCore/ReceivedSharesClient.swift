import Foundation

/// A display row. It carries no DAV path, credentials, or permission to open a share.
public struct ReceivedShare: Identifiable, Sendable {
  public let id: Data
  public let name: String
  public let isFolder: Bool
  public let isHidden: Bool
}

/// Reads the finite Graph inventory for the current account without mounting files or folders.
public struct ReceivedSharesClient: Sendable {
  // DEV-LIMIT(IOS-021): The foreground inventory has a fixed transport and row budget.
  private static let maximumPageBytes = 4 * 1_024 * 1_024
  private static let maximumInventoryBytes = 16 * 1_024 * 1_024
  private static let maximumPages = 32
  private static let maximumItems = 10_000

  private let account: CloudAccount
  private let transport: any HTTPTransport

  public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
    self.account = account
    self.transport = transport
  }

  public func list(
    credential: AccessCredential, requireCurrent: @Sendable () async throws -> Void = {}
  ) async throws -> [ReceivedShare] {
    try Task.checkCancellation()
    guard !account.id.isEmpty else { throw CloudError.invalidEndpoint }
    let policy = try EndpointPolicy(server: account.server)
    let endpoint = account.server.appendingPathComponent("graph/v1beta1/me/drive/sharedWithMe")
    let path = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)?.percentEncodedPath
    let authorization = try credential.header()
    var remaining = Self.maximumInventoryBytes
    var visited = Set<Data>()
    var identifiers = Set<Data>()
    var inventory: [ReceivedShare] = []
    var next: URL? = endpoint
    while let url = next {
      try Task.checkCancellation()
      try policy.sameOrigin(url, allowQuery: true)
      guard let path,
        let pagePath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
        pagePath.utf8.elementsEqual(path.utf8),
        visited.insert(Data(url.absoluteString.utf8)).inserted
      else { throw CloudError.invalidResponse }
      guard visited.count <= Self.maximumPages, remaining > 0 else {
        throw CloudError.responseTooLarge
      }
      try await requireCurrent()
      try Task.checkCancellation()
      let limit = min(remaining, Self.maximumPageBytes)
      let response = try await page(at: url, authorization: authorization, maximumBytes: limit)
      remaining -= response.body.count
      let page: Page
      do {
        page = try JSONDecoder().decode(Page.self, from: response.body)
      } catch {
        throw CloudError.invalidResponse
      }
      guard page.value.count <= Self.maximumItems - inventory.count else {
        throw CloudError.responseTooLarge
      }
      for item in page.value {
        try Task.checkCancellation()
        let row = try item.displayRow(policy: policy)
        guard identifiers.insert(row.id).inserted else { throw CloudError.invalidResponse }
        inventory.append(row)
      }
      next = try Self.nextPage(page.nextLink, relativeTo: url)
    }
    try await requireCurrent()
    try Task.checkCancellation()
    return inventory
  }

  private func page(at url: URL, authorization: String, maximumBytes: Int) async throws
    -> HTTPResponse
  {
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.httpShouldHandleCookies = false
    request.setValue(authorization, forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    let response = try await transport.send(request, maximumResponseBytes: maximumBytes)
    try Task.checkCancellation()
    guard response.body.count <= maximumBytes else { throw CloudError.responseTooLarge }
    guard response.status == 200 else { throw CloudError.http(response.status) }
    guard response.contentRange == nil,
      response.url?.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) == true
    else { throw CloudError.invalidResponse }
    return response
  }

  private static func nextPage(_ reference: String?, relativeTo url: URL) throws -> URL? {
    guard let reference else { return nil }
    guard (1...16_384).contains(reference.utf8.count),
      reference.utf8.elementsEqual(reference.trimmingCharacters(in: .whitespacesAndNewlines).utf8),
      !reference.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
      let result = URL(string: reference, relativeTo: url)?.absoluteURL
    else { throw CloudError.invalidResponse }
    return result
  }

  private struct Page: Decodable {
    let value: [WireItem]
    let nextLink: String?

    enum CodingKeys: String, CodingKey {
      case value
      case nextLink = "@odata.nextLink"
    }
  }

  private struct WireItem: Decodable {
    struct Facet: Decodable {
      private enum CodingKeys: String, CodingKey { case childCount }

      init(from decoder: Decoder) throws {
        _ = try decoder.container(keyedBy: CodingKeys.self)
      }
    }

    struct Remote: Decodable {
      let id: String
      let name: String?
      let folder: Facet?
      let file: Facet?
      let webDavUrl: URL?
    }

    let id: String
    let name: String?
    let folder: Facet?
    let file: Facet?
    let remoteItem: Remote
    let hidden: Bool?

    enum CodingKeys: String, CodingKey {
      case id, name, folder, file, remoteItem
      case hidden = "@UI.Hidden"
    }

    func displayRow(policy: EndpointPolicy) throws -> ReceivedShare {
      let displayName =
        name.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        ?? remoteItem.name
      let isFolder = folder != nil || remoteItem.folder != nil
      let isFile = file != nil || remoteItem.file != nil
      guard let displayName, Self.validText(displayName), Self.validText(id),
        Self.validText(remoteItem.id), isFolder != isFile
      else { throw CloudError.invalidResponse }
      if let location = remoteItem.webDavUrl {
        try policy.sameOrigin(location)
      }
      return ReceivedShare(
        id: Data(id.utf8), name: displayName, isFolder: isFolder, isHidden: hidden == true)
    }

    private static func validText(_ value: String) -> Bool {
      (1...4_096).contains(value.utf8.count)
        && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
  }
}
