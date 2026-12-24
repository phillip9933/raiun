import Foundation

struct FileBrowsingRequestScope: Sendable {
  enum Purpose: Sendable {
    case listings
    case search
    case folder(URL)
    case thumbnail(URL)
  }

  private let endpoint: EndpointPolicy

  init(server: URL) throws {
    endpoint = try EndpointPolicy(server: server)
  }

  func prepare(
    _ original: URLRequest, disallowsCellular: Bool, purpose: Purpose = .listings
  ) throws -> URLRequest {
    guard let url = original.url, url.baseURL == nil,
      original.value(forHTTPHeaderField: "Host") == nil,
      original.value(forHTTPHeaderField: "Cookie") == nil,
      original.value(forHTTPHeaderField: "Proxy-Authorization") == nil,
      original.value(forHTTPHeaderField: "Range") == nil,
      original.httpBodyStream == nil
    else { throw CloudError.invalidEndpoint }
    switch (purpose, original.httpMethod) {
    case (.thumbnail(let exact), "GET"):
      guard original.httpBody == nil,
        url.absoluteString.utf8.elementsEqual(exact.absoluteString.utf8)
      else { throw CloudError.invalidEndpoint }
      try endpoint.sameOrigin(url, allowQuery: true)
      try endpoint.refuseVault(url)
    case (.search, "GET"):
      guard original.httpBody == nil else { throw CloudError.invalidEndpoint }
      if !isSearchCapability(url) { try endpoint.graphPage(url) }
    case (.search, "REPORT"):
      try requireSearchReport(original, url: url)
    case (.listings, "GET"), (.folder, "GET"):
      guard original.httpBody == nil else { throw CloudError.invalidEndpoint }
      try endpoint.graphPage(url)
    case (.listings, "PROPFIND"):
      try requireDAVListing(original, url: url, selectedFolder: nil)
    case (.folder(let folder), "PROPFIND"):
      try requireDAVListing(original, url: url, selectedFolder: folder)
    default:
      throw CloudError.invalidEndpoint
    }
    var request = original
    if disallowsCellular { request.allowsCellularAccess = false }
    return request
  }

  private func isSearchCapability(_ url: URL) -> Bool {
    let base = endpoint.server.appendingPathComponent("ocs/v1.php/cloud/capabilities")
    return url.absoluteString.utf8.elementsEqual((base.absoluteString + "?format=json").utf8)
  }

  private func requireSearchReport(_ request: URLRequest, url: URL) throws {
    let report = endpoint.server.appendingPathComponent("remote.php/dav/spaces", isDirectory: true)
    guard url.absoluteString.utf8.elementsEqual(report.absoluteString.utf8),
      request.value(forHTTPHeaderField: "Depth") == nil,
      request.value(forHTTPHeaderField: "Content-Type") == "application/xml; charset=utf-8",
      let body = request.httpBody, (1...32_768).contains(body.count)
    else { throw CloudError.invalidEndpoint }
  }

  private func requireDAVListing(
    _ request: URLRequest, url: URL, selectedFolder: URL?
  ) throws {
    try endpoint.sameOrigin(url)
    try endpoint.refuseVault(url)
    let base = endpoint.server.appendingPathComponent("dav/spaces").cloudPathSegments
    let target = url.cloudPathSegments
    guard target.count > base.count, Self.isPrefix(base, of: target) else {
      throw CloudError.invalidEndpoint
    }
    let depth = request.value(forHTTPHeaderField: "Depth")
    if let selectedFolder {
      try endpoint.sameOrigin(selectedFolder)
      try endpoint.refuseVault(selectedFolder)
      let selected = selectedFolder.cloudPathSegments
      guard depth == "0" || depth == "1", selected.count > base.count,
        Self.isPrefix(selected, of: target) || Self.isPrefix(target, of: selected)
      else { throw CloudError.invalidEndpoint }
    } else if depth != "1" {
      throw CloudError.invalidEndpoint
    }
  }

  private static func isPrefix(_ first: [String], of second: [String]) -> Bool {
    first.count <= second.count
      && zip(first, second).allSatisfy { $0.0.utf8.elementsEqual($0.1.utf8) }
  }

  func prepareDownload(
    _ original: URLRequest, expectedFile: URL, spaceRoot: URL, disallowsCellular: Bool
  ) throws -> URLRequest {
    guard let url = original.url, url.baseURL == nil, original.httpMethod == "GET",
      url.absoluteString.utf8.elementsEqual(expectedFile.absoluteString.utf8),
      original.value(forHTTPHeaderField: "Host") == nil,
      original.value(forHTTPHeaderField: "Cookie") == nil,
      original.value(forHTTPHeaderField: "Proxy-Authorization") == nil,
      original.value(forHTTPHeaderField: "Range") == nil,
      original.value(forHTTPHeaderField: "Accept-Encoding") == "identity",
      original.httpBody == nil, original.httpBodyStream == nil
    else { throw CloudError.invalidEndpoint }
    _ = try OpenCloudClient.strongETag(original.value(forHTTPHeaderField: "If-Match"))
    try endpoint.resource(url, in: spaceRoot, allowRoot: false)
    var request = original
    if disallowsCellular { request.allowsCellularAccess = false }
    return request
  }
}
