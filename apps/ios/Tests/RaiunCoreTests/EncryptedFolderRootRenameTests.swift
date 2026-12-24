import Foundation
import XCTest

@testable import RaiunCore

@MainActor
final class EncryptedFolderRootRenameTests: XCTestCase {
  func testMovesTheAdmittedRootByIDWithNoReplacement() async throws {
    let fixture = try FolderRenameFixture()
    try await fixture.run()
    let requests = await fixture.remote.requests
    let moves = requests.filter { $0.httpMethod == "MOVE" }
    let move = try XCTUnwrap(moves.first)
    XCTAssertEqual(moves.count, 1)
    XCTAssertEqual(move.url, FolderRenameFixture.alias)
    XCTAssertEqual(move.value(forHTTPHeaderField: "If-Match"), "\"root-version\"")
    XCTAssertEqual(move.value(forHTTPHeaderField: "Overwrite"), "F")
    XCTAssertEqual(
      move.value(forHTTPHeaderField: "Destination"),
      FolderRenameFixture.parentAlias.appendingPathComponent(fixture.review.name).absoluteString)
    XCTAssertEqual(requests.last?.httpMethod, "PROPFIND")
    XCTAssertEqual(requests.last?.url, FolderRenameFixture.alias)
  }

  func testRefusesChangedProofOccupiedNameAndNewLocalDependency() async throws {
    for mode in [FolderRenameFixture.Mode.proofChanged, .occupied, .normal] {
      let fixture = try FolderRenameFixture(mode)
      do {
        try await fixture.run {
          if mode == .normal { throw EncryptedFolderRootRenameError.unavailable }
        }
        XCTFail("An unsafe rename was dispatched")
      } catch let error as EncryptedFolderRootRenameError {
        switch mode {
        case .proofChanged: XCTAssertEqual(error, .changed)
        case .occupied: XCTAssertEqual(error, .occupied)
        default: XCTAssertEqual(error, .unavailable)
        }
      }
      let requests = await fixture.remote.requests
      XCTAssertFalse(requests.contains { $0.httpMethod == "MOVE" })
    }
  }

  func testLostReplyOrFailedReadbackLeavesOneMoveAndNoCleanup() async throws {
    for mode in [FolderRenameFixture.Mode.lostReply, .sourceStillListed] {
      let fixture = try FolderRenameFixture(mode)
      do {
        try await fixture.run()
        XCTFail("Uncertain MOVE was accepted")
      } catch let error as EncryptedFolderRootRenameError {
        XCTAssertEqual(error, .outcomeUncertain)
      }
      let requests = await fixture.remote.requests
      XCTAssertEqual(requests.filter { $0.httpMethod == "MOVE" }.count, 1)
      XCTAssertFalse(requests.contains { $0.httpMethod == "DELETE" })
    }
  }
}

private struct FolderRenameFixture {
  enum Mode: Equatable, Sendable {
    case normal, proofChanged, occupied, lostReply, sourceStillListed
  }

  static let server = URL(string: "https://synthetic.example")!
  static let root = server.appendingPathComponent("dav/spaces/store$space")
  static let parent = root.appendingPathComponent("Parent")
  static let parentAlias = server.appendingPathComponent("dav/spaces/store$space!parent")
  static let alias = server.appendingPathComponent("dav/spaces/store$space!vault")
  static let original = parent.appendingPathComponent("Original.vault")
  static let proof =
    "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxjJdqt8tZwz4T4aqNHEYH6So6VL7q9CSyqqMsXVy3mVBuGfURA3SHYnF3y6oosH89wfxTYp"

  let review: EncryptedFolderRootRename
  let remote: Script

  init(_ mode: Mode = .normal) throws {
    let locator = EncryptedFolderLocator(
      accountID: "fixture", server: Self.server,
      space: CloudSpace(
        id: "store$space", name: "Personal", davRoot: Self.root,
        rootItemID: "store$space", isPersonal: true),
      parent: Self.parent, parentID: "store$space!parent",
      target: Self.original, targetID: "store$space!vault")
    review = try EncryptedFolderRootRename(locator, name: "Renamed")
    remote = Script(name: review.name, mode: mode)
  }

  func run(beforeDispatch: @escaping @Sendable () async throws -> Void = {}) async throws {
    let account = CloudAccount(id: "fixture", server: Self.server, displayName: "Synthetic")
    try await EncryptedFolderRootRenameClient(account: account, transport: remote).rename(
      review, verifiedProof: Data(Self.proof.utf8), credential: .bearer("fixture"),
      requireCurrent: {}, beforeDispatch: beforeDispatch)
  }

  actor Script: HTTPTransport {
    let name: String
    let mode: Mode
    private(set) var requests: [URLRequest] = []
    private var moved = false

    init(name: String, mode: Mode) {
      self.name = name
      self.mode = mode
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
      requests.append(request)
      guard let url = request.url, url.host == "synthetic.example" else {
        throw CloudError.invalidEndpoint
      }
      let destination = parent.appendingPathComponent(name)
      switch (request.httpMethod, url.path) {
      case ("GET", "/ocs/v1.php/cloud/capabilities"):
        return response(
          url, 200,
          #"{"ocs":{"meta":{"statuscode":100,"status":"ok"},"data":{"version":{"product":"OpenCloud"}}}}"#
        )
      case ("GET", "/graph/v1.0/me/drives"):
        return response(
          url, 200,
          """
          {"value":[{"id":"store$space","name":"Personal","driveType":"personal","root":{"id":"store$space","webDavUrl":"\(root.absoluteString)"}}]}
          """)
      case ("PROPFIND", root.path):
        return dav(url, [row(url, id: "store$space!space")])
      case ("PROPFIND", parent.path):
        var rows = [row(url, id: "store$space!parent")]
        if request.value(forHTTPHeaderField: "Depth") == "1" {
          rows.append(row(moved ? destination : original, id: "store$space!vault", proof: proof))
          if mode == .occupied {
            rows.append(row(destination, id: "store$space!occupied", proof: proof))
          }
          if moved && mode == .sourceStillListed {
            rows.append(row(original, id: "store$space!another", proof: proof))
          }
        }
        return dav(url, rows)
      case ("PROPFIND", _):
        guard [alias, moved ? destination : original].contains(url) else {
          throw CloudError.invalidEndpoint
        }
        return dav(
          url, [row(url, id: "store$space!vault", proof: mode == .proofChanged ? "other" : proof)])
      case ("MOVE", alias.path):
        moved = true
        if mode == .lostReply { throw CloudError.network }
        return response(url, 201, "")
      default:
        throw CloudError.invalidResponse
      }
    }

    private func response(_ url: URL, _ status: Int, _ body: String) -> HTTPResponse {
      HTTPResponse(status: status, body: Data(body.utf8), url: url)
    }

    private func dav(_ url: URL, _ rows: [String]) -> HTTPResponse {
      response(
        url, 207,
        """
        <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">\(rows.joined())</d:multistatus>
        """)
    }

    private func row(_ url: URL, id: String, proof: String? = nil) -> String {
      let marker = proof.map { "<v:integrity-id>\($0)</v:integrity-id>" } ?? ""
      let missingMarker =
        proof == nil
        ? """
        <d:propstat><d:prop><v:integrity-id/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>
        """ : ""
      return """
        <d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getetag>"root-version"</d:getetag><d:getcontenttype>httpd/unix-directory</d:getcontenttype><oc:fileid>\(id)</oc:fileid><oc:id>\(id)</oc:id><oc:name>\(url.lastPathComponent)</oc:name>\(marker)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>\(missingMarker)</d:response>
        """
    }
  }
}
