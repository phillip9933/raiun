import Foundation

@testable import RaiunCore

enum FileVersionsFixtures {
  static let account = CloudAccount(
    id: "versions-account", server: URL(string: "https://cloud.example.test/install")!,
    displayName: "Synthetic")
  static let space = CloudSpace(
    id: "graph-drive$root", name: "Personal",
    davRoot: account.server.appendingPathComponent("dav/spaces/storage-id"), rootItemID: "root")
  static let credential = AccessCredential.bearer("synthetic-versions-token")
  static let fileID = "storage!node&A"
  static var collection: URL {
    account.server.appendingPathComponent("dav/meta").appendingPathComponent(fileID)
      .appendingPathComponent("v", isDirectory: true)
  }

  static func item(
    id: String = fileID, url: URL? = nil, folder: Bool = false, encrypted: Bool = false,
    etag: String? = "\"v1\"", size: Int64? = 12
  ) -> CloudItem {
    CloudItem(
      id: id, name: "Plan.txt", url: url ?? space.davRoot.appendingPathComponent("Plan.txt"),
      isFolder: folder, size: size, modifiedAt: nil, etag: etag, isEncryptedBoundary: encrypted)
  }

  static func sourceRow(_ item: CloudItem) -> String {
    SearchFixtures.row(
      item.url.absoluteString, id: escape(item.id), folder: item.isFolder,
      extra:
        "<d:getcontentlength>\(item.size ?? 0)</d:getcontentlength><d:getetag>\(escape(item.etag ?? ""))</d:getetag>",
      integrity: item.isEncryptedBoundary ? "encrypted" : "")
  }

  static func metadata(current: CloudItem? = nil, discovered: [CloudSpace]? = nil) -> [HTTPResponse]
  {
    let root = CloudItem(
      id: space.rootItemID, name: "storage-id", url: space.davRoot, isFolder: true,
      size: nil, modifiedAt: nil, etag: nil)
    return [
      SearchFixtures.spaces(discovered ?? [space]),
      SearchFixtures.report([sourceRow(root), sourceRow(current ?? item())]),
    ]
  }

  static func row(
    _ href: String, date: String? = nil, size: String? = nil, collection: Bool = false,
    status: String = "200 OK", extra: String = ""
  ) -> String {
    let modified = date.map { "<d:getlastmodified>\(escape($0))</d:getlastmodified>" } ?? ""
    let length = size.map { "<d:getcontentlength>\(escape($0))</d:getcontentlength>" } ?? ""
    return """
      <d:response><d:href>\(escape(href))</d:href><d:propstat><d:prop><d:resourcetype>\(collection ? "<d:collection/>" : "")</d:resourcetype>\(modified)\(length)\(extra)</d:prop><d:status>HTTP/1.1 \(status)</d:status></d:propstat></d:response>
      """
  }

  static func response(_ rows: [String]) -> HTTPResponse { SearchFixtures.report(rows) }
  static func parse(_ rows: [String]) throws -> [RemoteFileVersion] {
    try FileVersionsMultistatus.parse(
      SearchFixtures.document(rows),
      endpoint: FileVersionsEndpoint(account: account, item: item(), space: space))
  }
  static func escape(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
  }
}
