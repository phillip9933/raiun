import Foundation

/// Metadata is a sibling of spaces under the same admitted installation DAV prefix.
struct FileVersionsEndpoint {
  let collection: URL
  private let policy: EndpointPolicy

  init(account: CloudAccount, item: CloudItem, space: CloudSpace) throws {
    guard !account.id.isEmpty, account.id.utf8.count <= 4_096,
      !account.id.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw CloudError.invalidEndpoint }
    policy = try EndpointPolicy(server: account.server)
    try policy.resource(item.url, in: space.davRoot, allowRoot: false)
    try Self.component(item.id)
    collection = account.server.appendingPathComponent("dav/meta", isDirectory: true)
      .appendingPathComponent(item.id).appendingPathComponent("v", isDirectory: true)
    try policy.sameOrigin(collection)
  }

  func responseURL(_ href: String) throws -> URL {
    let text = href.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, text.utf8.count <= 16_384,
      let url = URL(string: text, relativeTo: collection)?.absoluteURL
    else { throw CloudError.invalidResponse }
    do { try policy.sameOrigin(url) } catch { throw CloudError.invalidResponse }
    return url
  }

  func revisionURL(_ id: String) throws -> URL {
    try Self.component(id)
    let url = collection.appendingPathComponent(id)
    try policy.sameOrigin(url)
    guard Self.path(url) == Self.path(collection) + [Data(id.utf8)] else {
      throw CloudError.invalidEndpoint
    }
    return url
  }

  static func path(_ url: URL) -> [Data] { url.cloudPathSegments.map { Data($0.utf8) } }

  static func component(_ value: String) throws {
    guard value.utf8.count <= 4_096 else { throw CloudError.invalidEndpoint }
    do { try EndpointPolicy.validateName(value) } catch CloudError.vaultUnsupported {
      // Opaque metadata IDs are not filenames and confer no ordinary-content authority.
    } catch { throw CloudError.invalidEndpoint }
  }
}
