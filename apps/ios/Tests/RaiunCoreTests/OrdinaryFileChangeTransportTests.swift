import Foundation
import XCTest

@testable import RaiunCore

final class OrdinaryFileChangeTransportTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test:8443/install")!
  private var sourceRoot: URL { server.appending(path: "dav/spaces/space-a") }
  private var destinationRoot: URL { server.appending(path: "dav/spaces/space-b") }

  func testPlacementAllowsOnlyTheSelectedVersionAndExactDestination() throws {
    let source = sourceRoot.appending(path: "source")
    let destination = destinationRoot.appending(path: "selected/name.txt")
    let adapter = try OrdinaryFileChangeTransport(
      server: server, change: .move(to: destination, in: destinationRoot), target: source,
      spaceRoot: sourceRoot, route: nil, requireCurrent: {})
    var move = request("MOVE", at: source)
    move.setValue(destination.absoluteString, forHTTPHeaderField: "Destination")
    move.setValue("F", forHTTPHeaderField: "Overwrite")
    move.setValue("infinity", forHTTPHeaderField: "Depth")
    move.setValue("\"v1\"", forHTTPHeaderField: "If-Match")
    XCTAssertTrue(try adapter.validate(move))
    for (header, value) in [
      ("Destination", destination.absoluteString + "?other=true"), ("Overwrite", "T"),
      ("If-Match", "W/\"v1\""), ("Depth", "0"), ("Host", "outside.example.test"),
    ] {
      var altered = move
      altered.setValue(value, forHTTPHeaderField: header)
      XCTAssertThrowsError(try adapter.validate(altered), header)
    }
    move.url = source.appending(path: "other")
    XCTAssertThrowsError(try adapter.validate(move))

    for path in [source, source.appending(path: "child"), destination.deletingLastPathComponent()] {
      XCTAssertFalse(try adapter.validate(request("PROPFIND", at: path)))
    }
    for path in [
      sourceRoot.appending(path: "source-other"), destinationRoot.appending(path: "elsewhere"),
      destinationRoot.appending(path: "selected/test.vault"), server.appending(path: "oidc/token"),
    ] {
      XCTAssertThrowsError(try adapter.validate(request("PROPFIND", at: path)))
    }
  }

  func testFilePickerPreflightsUseOnlyTheOrdinaryDestination() throws {
    let target = sourceRoot.appending(path: "folder/upload.txt")
    let adapter = try OrdinaryFileChangeTransport(
      server: server, change: .upload, target: target, spaceRoot: sourceRoot,
      route: nil, requireCurrent: {})
    XCTAssertFalse(try adapter.validate(request("HEAD", at: target)))
    XCTAssertFalse(try adapter.validate(request("PROPFIND", at: sourceRoot)))
    XCTAssertFalse(
      try adapter.validate(request("PROPFIND", at: target.deletingLastPathComponent())))
    for verb in ["GET", "PUT", "DELETE", "MKCOL"] {
      XCTAssertThrowsError(try adapter.validate(request(verb, at: target)), verb)
    }
    XCTAssertThrowsError(
      try adapter.validate(request("HEAD", at: target.appending(path: "other"))))
    XCTAssertThrowsError(
      try OrdinaryFileChangeTransport(
        server: server, change: .upload, target: sourceRoot.appending(path: "test.vault/file"),
        spaceRoot: sourceRoot, route: nil, requireCurrent: {}))
  }

  func testRetiredAdmissionStopsBeforeAScopedWrite() async throws {
    let target = sourceRoot.appending(path: "folder")
    let adapter = try OrdinaryFileChangeTransport(
      server: server, change: .createFolder, target: target, spaceRoot: sourceRoot,
      route: nil, requireCurrent: { throw CancellationError() })
    let create = request("MKCOL", at: target)
    XCTAssertTrue(try adapter.validate(create))
    do {
      _ = try await adapter.send(create, maximumResponseBytes: 128)
      XCTFail("A retired operation must fail before submission")
    } catch is CancellationError {}
  }

  func testDAVEntryPointsPreserveUncertainOutcomesWithoutReplaying() async throws {
    let account = CloudAccount(id: "account", server: server, displayName: "Fixture")
    let space = CloudSpace(
      id: "space-a", name: "Personal", davRoot: sourceRoot, rootItemID: "root")
    let source = CloudItem(
      id: "file", name: "source.txt", url: sourceRoot.appending(path: "source.txt"),
      isFolder: false, size: 4, modifiedAt: nil, etag: "\"v1\"")
    let credential = AccessCredential.bearer("synthetic")
    let destination = sourceRoot.appending(path: "renamed.txt")
    let destinationParent = destination.deletingLastPathComponent()
    let created = sourceRoot.appending(path: "new-folder")
    for (action, method, target, preflights) in [
      ("create", "MKCOL", created, [sourceRoot]),
      ("delete", "DELETE", source.url, [source.url]),
      ("copy", "COPY", source.url, [source.url, destinationParent]),
      ("move", "MOVE", source.url, [source.url, destinationParent]),
      ("rename", "MOVE", source.url, [source.url, destinationParent]),
    ] {
      let wire = LostDAVReply(source: source, space: space)
      let client = OpenCloudClient(account: account, transport: wire)
      do {
        switch action {
        case "create":
          try await client.createFolder(name: "new-folder", in: space, credential: credential)
        case "delete": try await client.delete(item: source, in: space, credential: credential)
        case "copy":
          try await client.copy(item: source, to: destination, in: space, credential: credential)
        case "move":
          try await client.move(item: source, to: destination, in: space, credential: credential)
        case "rename":
          try await client.rename(
            item: source, name: "renamed.txt", in: space, credential: credential)
        default: XCTFail("Unknown test operation")
        }
        XCTFail("Lost acknowledgement reported as success for \(action)")
      } catch {
        XCTAssertEqual(
          error as? OrdinaryFileChangeTransport.WriteError, .outcomeUncertain,
          "\(action) returned \(error)")
      }
      let recorded = await wire.requests
      XCTAssertEqual(recorded.map(\.httpMethod), preflights.map { _ in "PROPFIND" } + [method])
      XCTAssertEqual(recorded.compactMap(\.url), preflights + [target])
      if method == "COPY" || method == "MOVE" {
        XCTAssertEqual(
          recorded.last?.value(forHTTPHeaderField: "Destination"), destination.absoluteString)
      }
    }
  }

  private func request(_ method: String, at url: URL) -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.setValue("Bearer synthetic", forHTTPHeaderField: "Authorization")
    if method == "PROPFIND" {
      request.setValue("0", forHTTPHeaderField: "Depth")
      request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
      request.httpBody = Data("<propfind/>".utf8)
    }
    return request
  }
}

private actor LostDAVReply: HTTPTransport {
  let source: CloudItem
  let space: CloudSpace
  private(set) var requests: [URLRequest] = []

  init(source: CloudItem, space: CloudSpace) {
    self.source = source
    self.space = space
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    guard request.httpMethod == "PROPFIND" else {
      throw OrdinaryFileChangeTransport.WriteError.outcomeUncertain
    }
    guard let url = request.url else { throw CloudError.invalidEndpoint }
    let isFolder = url == space.davRoot || url == source.url.deletingLastPathComponent()
    guard isFolder || url == source.url else { throw CloudError.invalidEndpoint }
    let listing = """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
        <d:response><d:href>\(url.absoluteString)</d:href>
          <d:propstat><d:prop><oc:fileid>\(isFolder ? space.rootItemID : source.id)</oc:fileid>
            <d:resourcetype>\(isFolder ? "<d:collection/>" : "")</d:resourcetype>
            <d:getcontentlength>4</d:getcontentlength><d:getetag>&quot;v1&quot;</d:getetag>
            <d:getcontenttype>\(isFolder ? "httpd/unix-directory" : "text/plain")</d:getcontenttype>
            <v:integrity-id></v:integrity-id>
          </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
        </d:response>
      </d:multistatus>
      """
    return HTTPResponse(status: 207, body: Data(listing.utf8), url: url)
  }
}
