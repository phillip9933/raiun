import Foundation

@testable import RaiunCore

enum TrashFixtures {
  static let account = CloudAccount(
    id: "trash-account", server: URL(string: "https://cloud.example.test/install")!,
    displayName: "Synthetic")
  static let space = CloudSpace(
    id: "graph-drive$root", name: "Personal",
    davRoot: account.server.appendingPathComponent("dav/spaces/storage-id"),
    rootItemID: "root-id")
  static let credential = AccessCredential.bearer("synthetic-trash-token")
  static let bin = "/install/dav/spaces/trash-bin/storage-id"
  static let selfRow = "<d:response><d:href>\(bin)/</d:href></d:response>"

  static func row(
    _ href: String = bin + "/trash-id", folder: Bool = false,
    metadata: String = "", name: String? = "report.pdf", path: String? = "/Documents/report.pdf"
  ) -> String {
    let originalName =
      name.map { "<oc:trashbin-original-filename>\($0)</oc:trashbin-original-filename>" } ?? ""
    let originalPath =
      path.map { "<oc:trashbin-original-location>\($0)</oc:trashbin-original-location>" } ?? ""
    return """
      <d:response><d:href>\(href)</d:href><d:propstat><d:prop><d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype>\(originalName)\(originalPath)\(metadata)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
      """
  }

  static func document(_ rows: [String]) -> Data { SearchFixtures.document(rows) }
  static func response(_ rows: [String]) -> HTTPResponse {
    HTTPResponse(status: 207, body: document(rows))
  }
  static func parse(_ rows: [String]) throws -> [TrashEntry] {
    try TrashMultistatus.parse(
      document(rows), endpoint: TrashEndpoint(account: account, space: space))
  }
}
