import Foundation
import XCTest

@testable import RaiunCore

@MainActor
final class EncryptedRootCreationTests: XCTestCase {
  func testFolderBindsNewCollectionAndProofWriteToResourceIDs() async throws {
    let fixture = try CreationFixture(folder: true)
    let requests = try await fixture.run()
    let writes = requests.filter { ["MKCOL", "PROPPATCH"].contains($0.httpMethod) }
    XCTAssertEqual(writes.map(\.httpMethod), ["MKCOL", "PROPPATCH"])
    XCTAssertEqual(writes.first?.value(forHTTPHeaderField: "If-None-Match"), "*")
    XCTAssertEqual(
      writes.first?.url,
      CreationFixture.addressedParent.appendingPathComponent(fixture.proposal.name))
    XCTAssertEqual(writes.first?.url?.lastPathComponent, fixture.proposal.name)
    XCTAssertTrue(fixture.proposal.name.hasPrefix("Private-"))
    XCTAssertTrue(fixture.proposal.name.hasSuffix(".vault"))
    XCTAssertEqual(writes.last?.url, CreationFixture.addressedFolder)
    XCTAssertEqual(writes.last?.value(forHTTPHeaderField: "If-Match"), "\"empty-root\"")
    XCTAssertEqual(requests.last?.httpMethod, "PROPFIND")
  }

  func testSpaceUsesEncryptedContentTypeAndNoTemplate() async throws {
    let fixture = try CreationFixture(folder: false)
    let requests = try await fixture.run()
    let posts = requests.filter { $0.httpMethod == "POST" && $0.url?.query == "template=none" }
    XCTAssertEqual(posts.count, 1)
    let body = try XCTUnwrap(posts.first?.httpBody)
    let document = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
    XCTAssertEqual(document["name"], "Private")
    XCTAssertEqual(document["@libre.graph.contentType"], "application/vnd.opencloud.vault")
    let updates = requests.filter { $0.httpMethod == "PROPPATCH" }
    XCTAssertEqual(updates.map(\.url), [CreationFixture.spaceRoot])
    XCTAssertEqual(updates.last?.value(forHTTPHeaderField: "If-Match"), "\"empty-root\"")
  }

  func testFolderNameCollisionsAndUnsupportedServerDoNotWrite() async throws {
    for behavior in [CreationFixture.Behavior.occupied, .unsupported] {
      let fixture = try CreationFixture(folder: true, behavior: behavior)
      let error = await fixture.failure()
      XCTAssertEqual(error, behavior == .occupied ? .occupied : .unsupportedServer)
      let requests = await fixture.transport.requests
      XCTAssertFalse(requests.contains { ["MKCOL", "PROPPATCH"].contains($0.httpMethod) })
    }
  }

  func testNeverInitializesNonemptyPreviouslyProtectedOrReplacedRoot() async throws {
    for behavior in [CreationFixture.Behavior.nonempty, .hasProof, .replaced] {
      let fixture = try CreationFixture(folder: true, behavior: behavior)
      let error = await fixture.failure()
      XCTAssertEqual(error, .outcomeUncertain)
      let requests = await fixture.transport.requests
      XCTAssertEqual(requests.filter { $0.httpMethod == "MKCOL" }.count, 1)
      XCTAssertFalse(requests.contains { ["PROPPATCH", "DELETE"].contains($0.httpMethod) })
    }
  }

  func testLostCreateReplyFailedMultistatusAndBadReadbackDoNotReplay() async throws {
    for behavior in [CreationFixture.Behavior.lostReply, .deniedPatch, .badReadback] {
      let fixture = try CreationFixture(folder: false, behavior: behavior)
      let error = await fixture.failure()
      XCTAssertEqual(error, .outcomeUncertain)
      let requests = await fixture.transport.requests
      XCTAssertEqual(
        requests.filter { $0.httpMethod == "POST" && $0.url?.query == "template=none" }.count, 1)
      XCTAssertEqual(
        requests.filter { $0.httpMethod == "PROPPATCH" }.count, behavior == .lostReply ? 0 : 1)
      XCTAssertFalse(requests.contains { $0.httpMethod == "DELETE" })
    }
  }

  func testRevocationAfterCreateWithholdsProof() async throws {
    let fixture = try CreationFixture(folder: true)
    do {
      _ = try await fixture.run {
        if await fixture.transport.didCreate { throw CancellationError() }
      }
      XCTFail("Creation continued without admission")
    } catch let error as EncryptedRootCreationError {
      XCTAssertEqual(error, .outcomeUncertain)
    }
    let requests = await fixture.transport.requests
    XCTAssertEqual(requests.filter { $0.httpMethod == "MKCOL" }.count, 1)
    XCTAssertFalse(requests.contains { $0.httpMethod == "PROPPATCH" })
  }

  func testFolderNameValidationAndDistinctReviewedProposals() async throws {
    let destination = try CreationFixture(folder: true).proposal.destination
    for name in [
      ".vault", "../Outside", "%2f", "CON.txt", "Name.", String(repeating: "語", count: 80),
    ] {
      XCTAssertThrowsError(try EncryptedRootCreationProposal(name: name, destination: destination))
    }
    let first = try EncryptedRootCreationProposal(name: "Private.VAULT", destination: destination)
    let second = try EncryptedRootCreationProposal(name: "Private", destination: destination)
    XCTAssertNotEqual(first.name, second.name)
    XCTAssertTrue(first.name.hasPrefix("Private-"))
    XCTAssertTrue(first.name.hasSuffix(".vault"))
    XCTAssertTrue(first.matches(destination))
    XCTAssertFalse(first.matches(.space))
  }
}

private struct CreationFixture: Sendable {
  enum Behavior: Equatable, Sendable {
    case normal, occupied, unsupported, nonempty, hasProof, replaced, lostReply, deniedPatch,
      badReadback
  }

  static let server = URL(string: "https://synthetic.example")!
  static let root = server.appendingPathComponent("dav/spaces/store$personal")
  static let parent = root.appendingPathComponent("Parent")
  static let addressedParent = server.appendingPathComponent("dav/spaces/store$personal!parent")
  static let addressedFolder = server.appendingPathComponent("dav/spaces/store$personal!newfolder")
  static let spaceRoot = server.appendingPathComponent("dav/spaces/store$newspace")
  static let proof =
    "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxjJdqt8tZwz4T4aqNHEYH6So6VL7q9CSyqqMsXVy3mVBuGfURA3SHYnF3y6oosH89wfxTYp"

  let proposal: EncryptedRootCreationProposal
  let transport: Transport

  init(folder: Bool, behavior: Behavior = .normal) throws {
    let space = CloudSpace(
      id: "store$personal", name: "Personal", davRoot: Self.root,
      rootItemID: "store$personal", isPersonal: true)
    proposal = try EncryptedRootCreationProposal(
      name: "Private",
      destination: folder
        ? .folder(space: space, parent: Self.parent, parentID: "store$personal!parent") : .space)
    transport = Transport(name: proposal.name, behavior: behavior)
  }

  func run(requireCurrent: @escaping @Sendable () async throws -> Void = {}) async throws
    -> [URLRequest]
  {
    let account = CloudAccount(id: "fixture", server: Self.server, displayName: "Synthetic")
    try await EncryptedRootCreationClient(account: account, transport: transport).create(
      proposal, proof: Data(Self.proof.utf8), credential: .bearer("fixture"),
      requireCurrent: requireCurrent)
    return await transport.requests
  }

  func failure() async -> EncryptedRootCreationError? {
    do {
      _ = try await run()
      XCTFail("Synthetic refusal was accepted")
      return nil
    } catch let error as EncryptedRootCreationError {
      return error
    } catch {
      XCTFail("Unexpected failure category: \(error)")
      return nil
    }
  }

  actor Transport: HTTPTransport {
    let name: String
    let behavior: Behavior
    private(set) var requests: [URLRequest] = []
    private(set) var didCreate = false
    private var didPatch = false

    init(name: String, behavior: Behavior) {
      self.name = name
      self.behavior = behavior
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
      requests.append(request)
      guard let url = request.url, url.host == "synthetic.example" else {
        throw CloudError.invalidEndpoint
      }
      switch (request.httpMethod, url.path) {
      case ("GET", "/ocs/v1.php/cloud/capabilities"):
        let brand = behavior == .unsupported ? "Other" : "OpenCloud"
        return json(
          url,
          """
          {"ocs":{"meta":{"statuscode":100,"status":"ok"},"data":{"version":{"product":"\(brand)","string":"0.1.0"}}}}
          """)
      case ("GET", "/graph/v1.0/me"):
        return json(url, #"{"id":"fixture"}"#)
      case ("POST", "/api/v0/settings/permissions-list"):
        return json(url, #"{"permissions":["Drives.Create.all"]}"#)
      case ("GET", "/graph/v1.0/me/drives"):
        let personal = drive(id: "store$personal", name: "Personal", url: root, kind: "personal")
        let additional = didCreate ? "," + spaceDrive : ""
        return json(url, "{\"value\":[\(personal)\(additional)]}")
      case ("POST", "/graph/v1.0/drives"):
        didCreate = true
        if behavior == .lostReply { throw CloudError.network }
        return json(url, spaceDrive, status: 201)
      case ("MKCOL", _):
        didCreate = true
        return json(url, "", status: 201)
      case ("PROPFIND", root.path):
        return dav(url, rows: [row(url, id: "store$personal!personal")])
      case ("PROPFIND", parent.path):
        var rows = [row(url, id: "store$personal!parent")]
        if behavior == .occupied && request.value(forHTTPHeaderField: "Depth") == "1" {
          rows.append(
            row(url.appendingPathComponent(name.uppercased()), id: "store$personal!occupied"))
        }
        return dav(url, rows: rows)
      case ("PROPFIND", _):
        guard didCreate else { throw CloudError.invalidResponse }
        let id: String
        if url == spaceRoot {
          id = "store$newspace!newspace"
        } else if behavior == .replaced && url == addressedFolder {
          id = "store$personal!replacement"
        } else {
          id = "store$personal!newfolder"
        }
        let proof = (didPatch && behavior != .badReadback) || behavior == .hasProof
        var rows = [row(url, id: id, proof: proof)]
        if behavior == .nonempty {
          rows.append(row(url.appendingPathComponent("occupied"), id: "child"))
        }
        return dav(url, rows: rows)
      case ("PROPPATCH", _):
        didPatch = true
        let status = behavior == .deniedPatch ? "403 Forbidden" : "200 OK"
        return dav(
          url,
          rows: [
            """
            <d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop><v:integrity-id/></d:prop><d:status>HTTP/1.1 \(status)</d:status></d:propstat></d:response>
            """
          ])
      default:
        throw CloudError.invalidResponse
      }
    }

    private var spaceDrive: String {
      drive(
        id: "store$newspace", name: name, url: spaceRoot, kind: "project",
        extra: #","@libre.graph.contentType":"application/vnd.opencloud.vault""#)
    }

    private func drive(id: String, name: String, url: URL, kind: String, extra: String = "")
      -> String
    {
      """
      {"id":"\(id)","name":"\(name)","driveType":"\(kind)","root":{"id":"\(id)","webDavUrl":"\(url.absoluteString)"}\(extra)}
      """
    }

    private func json(_ url: URL, _ text: String, status: Int = 200) -> HTTPResponse {
      HTTPResponse(status: status, body: Data(text.utf8), url: url)
    }

    private func dav(_ url: URL, rows: [String]) -> HTTPResponse {
      json(
        url,
        """
        <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">\(rows.joined())</d:multistatus>
        """, status: 207)
    }

    private func row(_ url: URL, id: String, proof: Bool = false) -> String {
      let marker = proof ? "<v:integrity-id>\(CreationFixture.proof)</v:integrity-id>" : ""
      let unavailable =
        proof
        ? ""
        : """
        <d:propstat><d:prop><v:integrity-id/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>
        """
      return """
        <d:response><d:href>\(url.absoluteString)</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><d:getcontenttype>httpd/unix-directory</d:getcontenttype><d:getetag>"empty-root"</d:getetag><oc:fileid>\(id)</oc:fileid><oc:id>\(id)</oc:id><oc:name>\(url.lastPathComponent)</oc:name>\(marker)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>\(unavailable)</d:response>
        """
    }
  }
}
