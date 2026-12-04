import Foundation
import XCTest

@testable import RaiunCore

enum EncryptedSpaceFixtures {
  static let account = FileVersionsFixtures.account
  static let root = account.server.appendingPathComponent("dav/spaces/encrypted")
  static let token =
    "UkNMT05FAAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxjJdqt8tZwz4T4aqNHEYH6So6VL7q9CSyqqMsXVy3mVBuGfURA3SHYnF3y6oosH89wfxTYp"

  static func drive(
    id: String = "vault", name: String = "Encrypted", rootID: String = "root",
    url: URL = root, encrypted: Bool = true, trashed: Bool = false
  ) -> [String: Any] {
    var root: [String: Any] = ["id": rootID, "webDavUrl": url.absoluteString]
    if trashed { root["deleted"] = ["state": "trashed"] }
    var value: [String: Any] = ["id": id, "name": name, "root": root]
    if encrypted { value["@libre.graph.contentType"] = "application/vnd.opencloud.vault" }
    return value
  }

  static func page(_ rows: [[String: Any]], next: String? = nil) throws -> HTTPResponse {
    var envelope: [String: Any] = ["value": rows]
    if let next { envelope["@odata.nextLink"] = next }
    return HTTPResponse(status: 200, body: try JSONSerialization.data(withJSONObject: envelope))
  }

  static func locator(
    accountID: String = account.id, id: String = "vault", name: String = "Encrypted",
    rootID: String = "root", url: URL = root
  ) -> EncryptedSpaceLocator {
    EncryptedSpaceLocator(
      accountID: accountID, server: account.server, id: id, name: name,
      rootItemID: rootID, advertisedRoot: url)
  }

  static func xml(
    href: String = root.absoluteString, id: String = "root", proof: String = token,
    status: String = "200 OK", extra: String = "", duplicate: Bool = false
  ) -> String {
    let response = """
      <d:response><d:href>\(FileVersionsFixtures.escape(href))</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype><oc:fileid>\(FileVersionsFixtures.escape(id))</oc:fileid><v:integrity-id>\(proof)</v:integrity-id>\(extra)</d:prop><d:status>HTTP/1.1 \(status)</d:status></d:propstat></d:response>
      """
    return """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">\(response)\(duplicate ? response : "")</d:multistatus>
      """
  }

  static func response(_ xml: String) -> HTTPResponse {
    HTTPResponse(status: 207, body: Data(xml.utf8))
  }
}

final class EncryptedSpaceDiscoveryTests: XCTestCase {
  func testEncryptedDirectoryReadReturnsOpaqueChildrenAndCheckedFolderTarget() async throws {
    let root = EncryptedSpaceFixtures.root
    let folderName = String(repeating: "a", count: 26)
    let fileName = String(repeating: "b", count: 26)
    let folder = root.appendingPathComponent(folderName, isDirectory: true)
    let file = root.appendingPathComponent(fileName, isDirectory: false)
    let transport = SearchFixtureTransport([
      directoryResponse([
        directoryRow(root, id: "root", folder: true),
        directoryRow(folder, id: "child-folder", folder: true),
        directoryRow(file, id: "child-file", folder: false),
      ]),
      directoryResponse([directoryRow(folder, id: "child-folder", folder: true)]),
    ])
    let client = EncryptedSpaceDirectoryClient(
      account: EncryptedSpaceFixtures.account, transport: transport)
    let entries = try await client.children(
      of: encryptedRoot(), credential: FileVersionsFixtures.credential, requireSession: {})
    XCTAssertEqual(entries.map(\.encodedName), [folderName, fileName])
    XCTAssertEqual(entries.map(\.ciphertextBytes), [nil, 80])
    XCTAssertEqual(entries.last?.strongETag, "\"version-1\"")
    XCTAssertNil(entries.last?.folder)
    let verifiedFolder = try XCTUnwrap(entries.first?.folder)
    let descendants = try await client.children(
      of: verifiedFolder, credential: FileVersionsFixtures.credential, requireSession: {})
    XCTAssertTrue(descendants.isEmpty)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.url), [root, folder])
    XCTAssertEqual(requests.map(\.httpMethod), ["PROPFIND", "PROPFIND"])
    XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Depth") == "1" })
  }

  func testEncryptedDirectoryRejectsDuplicateNamesForeignPathsAndNestedVaults() async throws {
    let directory = try await encryptedRoot()
    let root = EncryptedSpaceFixtures.root
    let name = String(repeating: "a", count: 26)
    let child = root.appendingPathComponent(name)
    let selfRow = directoryRow(root, id: "root", folder: true)
    let invalid = [
      [directoryRow(child, id: "child", folder: false)],
      [selfRow, directoryRow(child, id: "root", folder: false)],
      [
        selfRow, directoryRow(child, id: "one", folder: false),
        directoryRow(root.appendingPathComponent(name.uppercased()), id: "two", folder: false),
      ],
      [
        selfRow,
        directoryRow(
          root.appendingPathComponent(name + "/" + name), id: "grandchild", folder: false),
      ],
      [
        selfRow,
        directoryRow(
          URL(string: "https://other.example.test/dav/spaces/encrypted/\(name)")!,
          id: "foreign", folder: false),
      ],
      [
        selfRow,
        directoryRow(
          child, id: "nested", folder: true, marker: EncryptedSpaceFixtures.token),
      ],
    ]
    for rows in invalid {
      let transport = SearchFixtureTransport([directoryResponse(rows)])
      do {
        _ = try await EncryptedSpaceDirectoryClient(
          account: EncryptedSpaceFixtures.account, transport: transport
        ).children(
          of: directory, credential: FileVersionsFixtures.credential, requireSession: {})
        XCTFail("Invalid encrypted directory metadata became a listing")
      } catch {
        XCTAssertTrue(error is CloudError)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testEncryptedDirectoryRequiresCurrentCallerBeforeSendingCredentials() async throws {
    let directory = try await encryptedRoot()
    let transport = SearchFixtureTransport([])
    do {
      _ = try await EncryptedSpaceDirectoryClient(
        account: EncryptedSpaceFixtures.account, transport: transport
      ).children(
        of: directory, credential: FileVersionsFixtures.credential,
        requireSession: { throw CancellationError() })
      XCTFail("Revoked caller received encrypted metadata")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }
    let requests = await transport.recorded()
    XCTAssertTrue(requests.isEmpty)
  }

  private func encryptedRoot() async throws -> EncryptedDirectory {
    let proof = try await EncryptedSpaceRootProofClient(
      account: EncryptedSpaceFixtures.account,
      transport: SearchFixtureTransport([
        try EncryptedSpaceFixtures.page([EncryptedSpaceFixtures.drive()]),
        EncryptedSpaceFixtures.response(EncryptedSpaceFixtures.xml()),
      ])
    ).fetch(for: EncryptedSpaceFixtures.locator(), credential: FileVersionsFixtures.credential)
    return EncryptedDirectory(root: proof)
  }

  private func directoryResponse(_ rows: [String]) -> HTTPResponse {
    EncryptedSpaceFixtures.response(
      """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
      \(rows.joined())
      </d:multistatus>
      """)
  }

  private func directoryRow(_ url: URL, id: String, folder: Bool, marker: String = "") -> String {
    """
    <d:response><d:href>\(FileVersionsFixtures.escape(url.absoluteString))</d:href>
    <d:propstat><d:prop><oc:fileid>\(id)</oc:fileid><d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype>
    <d:getcontentlength>80</d:getcontentlength><d:getetag>"version-1"</d:getetag>
    <v:integrity-id>\(marker)</v:integrity-id></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
    </d:response>
    """
  }

  func testMixedGraphInventoryKeepsOrdinaryAndEncryptedSpacesSeparate() async throws {
    let payload = try EncryptedSpaceFixtures.page([
      EncryptedSpaceFixtures.drive(
        id: "ordinary", name: "Plain", url: FileVersionsFixtures.space.davRoot,
        encrypted: false),
      EncryptedSpaceFixtures.drive(), EncryptedSpaceFixtures.drive(id: "deleted", trashed: true),
    ])
    let ordinary = try await OpenCloudClient(
      account: EncryptedSpaceFixtures.account, transport: SearchFixtureTransport([payload])
    )
    .listSpaces(credential: FileVersionsFixtures.credential)
    XCTAssertEqual(ordinary.map(\.id), ["ordinary"])
    let vaults = try await OpenCloudClient(
      account: EncryptedSpaceFixtures.account, transport: SearchFixtureTransport([payload])
    )
    .listEncryptedSpaces(credential: FileVersionsFixtures.credential)
    XCTAssertEqual(vaults.map(\.id), ["vault"])
    XCTAssertEqual(vaults.first?.accountID, EncryptedSpaceFixtures.account.id)
    XCTAssertEqual(vaults.first?.advertisedRoot, EncryptedSpaceFixtures.root)
  }

  func testRootlessVaultStillExcludedFromOrdinaryButCannotBecomeEncryptedLocator() async throws {
    let payload = try EncryptedSpaceFixtures.page([
      [
        "id": "vault", "name": "Encrypted",
        "@libre.graph.contentType": "application/vnd.opencloud.vault",
      ]
    ])
    let ordinary = try await OpenCloudClient(
      account: EncryptedSpaceFixtures.account, transport: SearchFixtureTransport([payload])
    )
    .listSpaces(credential: FileVersionsFixtures.credential)
    XCTAssertTrue(ordinary.isEmpty)
    do {
      _ = try await OpenCloudClient(
        account: EncryptedSpaceFixtures.account, transport: SearchFixtureTransport([payload])
      )
      .listEncryptedSpaces(credential: FileVersionsFixtures.credential)
      XCTFail("Rootless vault acquired a locator")
    } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
  }

  func testMalformedEncryptedMetadataAndForeignRootsRejectEntireSnapshot() async throws {
    var badMarker = EncryptedSpaceFixtures.drive()
    badMarker["@libre.graph.contentType"] = true
    var badRoot = EncryptedSpaceFixtures.drive()
    badRoot["root"] = "not a root"
    let invalid = [
      badMarker, badRoot,
      EncryptedSpaceFixtures.drive(name: " "), EncryptedSpaceFixtures.drive(rootID: ""),
      EncryptedSpaceFixtures.drive(name: "line\nbreak"),
      EncryptedSpaceFixtures.drive(
        url: URL(string: "https://foreign.example.test/dav/spaces/root")!),
      EncryptedSpaceFixtures.drive(
        url: EncryptedSpaceFixtures.root.appendingPathComponent("nested")),
      EncryptedSpaceFixtures.drive(
        url: EncryptedSpaceFixtures.root.deletingLastPathComponent()
          .appendingPathComponent("folder.vault")),
      EncryptedSpaceFixtures.drive(
        url: EncryptedSpaceFixtures.root.deletingLastPathComponent()
          .appendingPathComponent(String(repeating: "a", count: 16_384))),
    ]
    for row in invalid {
      let transport = SearchFixtureTransport([
        try EncryptedSpaceFixtures.page([
          EncryptedSpaceFixtures.drive(id: "valid"), row,
        ])
      ])
      do {
        _ = try await OpenCloudClient(account: EncryptedSpaceFixtures.account, transport: transport)
          .listEncryptedSpaces(credential: FileVersionsFixtures.credential)
        XCTFail("Malformed metadata returned a partial encrypted snapshot")
      } catch { XCTAssertTrue(error is CloudError) }
    }
  }

  func testPaginationRequiresCompleteSameEndpointUniqueInventory() async throws {
    let first = try EncryptedSpaceFixtures.page([], next: "?page=2")
    let second = try EncryptedSpaceFixtures.page([EncryptedSpaceFixtures.drive()])
    let transport = SearchFixtureTransport([first, second])
    let result = try await OpenCloudClient(
      account: EncryptedSpaceFixtures.account, transport: transport
    )
    .listEncryptedSpaces(credential: FileVersionsFixtures.credential)
    XCTAssertEqual(result.map(\.id), ["vault"])
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 2)
    XCTAssertEqual(requests[1].url?.query, "page=2")
    let duplicate = try EncryptedSpaceFixtures.page([
      EncryptedSpaceFixtures.drive(), EncryptedSpaceFixtures.drive(encrypted: false),
    ])
    for pages in [
      [duplicate], [first, first],
      [HTTPResponse(status: 200, body: second.body, contentRange: "bytes 0-1/2")],
    ] {
      do {
        _ = try await OpenCloudClient(
          account: EncryptedSpaceFixtures.account, transport: SearchFixtureTransport(pages)
        )
        .listEncryptedSpaces(credential: FileVersionsFixtures.credential)
        XCTFail("Incomplete or ambiguous inventory accepted")
      } catch { XCTAssertTrue(error is CloudError) }
    }
  }

  func testForeignAndDifferentRoutePaginationNeverReceivesCredentials() async throws {
    for next in [
      "https://foreign.example.test/install/graph/v1.0/me/drives", "/install/dav/spaces/x",
    ] {
      let transport = SearchFixtureTransport([try EncryptedSpaceFixtures.page([], next: next)])
      do {
        _ = try await OpenCloudClient(account: EncryptedSpaceFixtures.account, transport: transport)
          .listEncryptedSpaces(credential: FileVersionsFixtures.credential)
        XCTFail("Unadmitted next page reached transport")
      } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testDepthZeroRootProofRequiresFreshClassificationAndReturnsOnlyOpaqueEvidence() async throws
  {
    let transport = SearchFixtureTransport([
      try EncryptedSpaceFixtures.page([EncryptedSpaceFixtures.drive()]),
      EncryptedSpaceFixtures.response(EncryptedSpaceFixtures.xml()),
    ])
    let proof = try await client(transport).fetch(
      for: EncryptedSpaceFixtures.locator(), credential: FileVersionsFixtures.credential)
    XCTAssertEqual(proof.locator.id, "vault")
    XCTAssertEqual(proof.opaqueProof, Data(EncryptedSpaceFixtures.token.utf8))
    let requests = await transport.recorded()
    let bounds = await transport.recordedBounds()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND"])
    XCTAssertEqual(requests.last?.url, EncryptedSpaceFixtures.root)
    XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Depth"), "0")
    XCTAssertEqual(bounds.last, 65_536)
    let body = String(decoding: try XCTUnwrap(requests.last?.httpBody), as: UTF8.self)
    XCTAssertTrue(body.contains("<oc:fileid/>"))
    XCTAssertTrue(body.contains("<ocrclone:integrity-id/>"))
    XCTAssertNil(requests.last?.value(forHTTPHeaderField: "Destination"))
    let trailingSlash = SearchFixtureTransport([
      try EncryptedSpaceFixtures.page([EncryptedSpaceFixtures.drive()]),
      EncryptedSpaceFixtures.response(
        EncryptedSpaceFixtures.xml(href: EncryptedSpaceFixtures.root.absoluteString + "/")),
    ])
    let sameRoot = try await client(trailingSlash).fetch(
      for: EncryptedSpaceFixtures.locator(), credential: FileVersionsFixtures.credential)
    XCTAssertEqual(sameRoot.opaqueProof, proof.opaqueProof)
  }

  func testEncryptedRootProofKeepsTheExactDAVIdentityForDirectoryReads() async throws {
    let graphID = "storage$vault"
    let davID = "storage$vault!vault"
    let root = EncryptedSpaceFixtures.account.server.appendingPathComponent("dav/spaces/" + graphID)
    let locator = EncryptedSpaceFixtures.locator(id: graphID, rootID: graphID, url: root)
    let graph = try EncryptedSpaceFixtures.page([
      EncryptedSpaceFixtures.drive(id: graphID, rootID: graphID, url: root)
    ])
    let proof = try await client(
      SearchFixtureTransport([
        graph,
        EncryptedSpaceFixtures.response(
          EncryptedSpaceFixtures.xml(href: root.absoluteString, id: davID)),
      ])
    ).fetch(for: locator, credential: FileVersionsFixtures.credential)
    XCTAssertEqual(proof.locator.rootItemID, graphID)
    XCTAssertEqual(proof.davRootID, davID)
    XCTAssertEqual(proof.opaqueProof, Data(EncryptedSpaceFixtures.token.utf8))

    let rootRow = directoryRow(root, id: davID, folder: true)
    let child = root.appendingPathComponent(String(repeating: "a", count: 26))
    let transport = SearchFixtureTransport([
      directoryResponse([rootRow, directoryRow(child, id: "child-file", folder: false)]),
      directoryResponse([rootRow, directoryRow(child, id: graphID, folder: false)]),
    ])
    let directory = EncryptedDirectory(root: proof)
    let browser = EncryptedSpaceDirectoryClient(
      account: EncryptedSpaceFixtures.account, transport: transport)
    let entries = try await browser.children(
      of: directory, credential: FileVersionsFixtures.credential, requireSession: {})
    XCTAssertEqual(entries.map(\.encodedName), [child.lastPathComponent])
    do {
      _ = try await browser.children(
        of: directory, credential: FileVersionsFixtures.credential, requireSession: {})
      XCTFail("The short Graph root identifier was reused as a child")
    } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
  }

  func testChangedGraphClassificationRootIdentityAndAliasesNeverReachDAV() async throws {
    let changed = [
      [EncryptedSpaceFixtures.drive(encrypted: false)],
      [EncryptedSpaceFixtures.drive(rootID: "replacement")],
      [EncryptedSpaceFixtures.drive(name: "Renamed")],
      [
        EncryptedSpaceFixtures.drive(
          url: URL(string: EncryptedSpaceFixtures.root.absoluteString + "/")!)
      ],
      [EncryptedSpaceFixtures.drive(), EncryptedSpaceFixtures.drive(id: "alias")],
    ]
    for rows in changed {
      let transport = SearchFixtureTransport([try EncryptedSpaceFixtures.page(rows)])
      do {
        _ = try await client(transport).fetch(
          for: EncryptedSpaceFixtures.locator(), credential: FileVersionsFixtures.credential)
        XCTFail("Changed locator reached a root proof")
      } catch { XCTAssertEqual(error as? EncryptedSpaceProofError, .staleLocator) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 1)
    }
  }

  func testWrongAccountLocatorRefusesBeforeAnyRequest() async throws {
    let transport = SearchFixtureTransport([])
    do {
      _ = try await client(transport).fetch(
        for: EncryptedSpaceFixtures.locator(accountID: "another"),
        credential: FileVersionsFixtures.credential)
      XCTFail("Cross-account locator acquired a proof")
    } catch { XCTAssertEqual(error as? EncryptedSpaceProofError, .staleLocator) }
    let requests = await transport.recorded()
    XCTAssertTrue(requests.isEmpty)
  }

  func testRootResponseMustBeSingleExactCollectionIdentityWithSuccessfulProof() async throws {
    let valid = EncryptedSpaceFixtures.xml()
    let invalid = [
      EncryptedSpaceFixtures.xml(href: " "),
      EncryptedSpaceFixtures.xml(
        href: EncryptedSpaceFixtures.root.appendingPathComponent("child").absoluteString),
      EncryptedSpaceFixtures.xml(href: "https://foreign.example.test/install/dav/spaces/encrypted"),
      EncryptedSpaceFixtures.xml(id: "replacement"),
      EncryptedSpaceFixtures.xml(status: "403 Forbidden"),
      valid.replacingOccurrences(of: "<d:collection/>", with: ""),
      EncryptedSpaceFixtures.xml(duplicate: true),
      EncryptedSpaceFixtures.xml(extra: "<v:integrity-id>duplicate</v:integrity-id>"),
      valid.replacingOccurrences(of: "xmlns:v=\"ocrclone\"", with: "xmlns:v=\"foreign\""),
      "<!DOCTYPE x [<!ENTITY x SYSTEM 'file:///private/fixture'>]>" + valid,
      "<?xml version=\"1.0\" encoding=\"iso-8859-1\"?>" + valid,
    ]
    for xml in invalid {
      let transport = SearchFixtureTransport([
        try EncryptedSpaceFixtures.page([EncryptedSpaceFixtures.drive()]),
        EncryptedSpaceFixtures.response(xml),
      ])
      do {
        _ = try await client(transport).fetch(
          for: EncryptedSpaceFixtures.locator(), credential: FileVersionsFixtures.credential)
        XCTFail("Invalid root metadata acquired a proof")
      } catch { XCTAssertTrue(error is CloudError || error is EncryptedSpaceProofError) }
    }
  }

  func testMalformedMissingOversizedAndPartialProofsFailClosed() async throws {
    let invalid = [
      "", "not base64", String(repeating: "A", count: 257),
      Data(repeating: 0, count: 84).base64EncodedString(), "UkNMT05FAAA=",
    ]
    for token in invalid {
      let transport = SearchFixtureTransport([
        try EncryptedSpaceFixtures.page([EncryptedSpaceFixtures.drive()]),
        EncryptedSpaceFixtures.response(EncryptedSpaceFixtures.xml(proof: token)),
      ])
      do {
        _ = try await client(transport).fetch(
          for: EncryptedSpaceFixtures.locator(), credential: FileVersionsFixtures.credential)
        XCTFail("Malformed proof entered a future vault owner")
      } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
    }
    let missing = EncryptedSpaceFixtures.xml()
      .replacingOccurrences(
        of: "<v:integrity-id>\(EncryptedSpaceFixtures.token)</v:integrity-id>", with: ""
      )
      .replacingOccurrences(
        of: "</d:response>",
        with: """
          <d:propstat><d:prop><v:integrity-id/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>
          """)
    let missingTransport = SearchFixtureTransport([
      try EncryptedSpaceFixtures.page([EncryptedSpaceFixtures.drive()]),
      EncryptedSpaceFixtures.response(missing),
    ])
    do {
      _ = try await client(missingTransport).fetch(
        for: EncryptedSpaceFixtures.locator(), credential: FileVersionsFixtures.credential)
      XCTFail("Missing proof was inferred from Graph classification")
    } catch { XCTAssertEqual(error as? EncryptedSpaceProofError, .proofUnavailable) }
    for response in [
      HTTPResponse(status: 207, body: Data(repeating: 32, count: 65_537)),
      HTTPResponse(
        status: 207, body: Data(EncryptedSpaceFixtures.xml().utf8), contentRange: "bytes 0-1/2"),
      HTTPResponse(status: 302, body: Data()),
    ] {
      let transport = SearchFixtureTransport([
        try EncryptedSpaceFixtures.page([EncryptedSpaceFixtures.drive()]), response,
      ])
      do {
        _ = try await client(transport).fetch(
          for: EncryptedSpaceFixtures.locator(), credential: FileVersionsFixtures.credential)
        XCTFail("Unbounded, partial or redirected response entered a future vault owner")
      } catch { XCTAssertTrue(error is CloudError) }
    }
  }

  func testCanonicalAccountAndDAVRootIdentityAliasesDoNotInheritEvidence() async throws {
    let account = CloudAccount(
      id: "caf\u{e9}", server: EncryptedSpaceFixtures.account.server, displayName: "Synthetic")
    let locator = EncryptedSpaceFixtures.locator(accountID: "cafe\u{301}")
    XCTAssertEqual(account.id, locator.accountID)
    let denied = SearchFixtureTransport([])
    do {
      _ = try await EncryptedSpaceRootProofClient(account: account, transport: denied).fetch(
        for: locator, credential: FileVersionsFixtures.credential)
      XCTFail("Byte-distinct account acquired root evidence")
    } catch { XCTAssertEqual(error as? EncryptedSpaceProofError, .staleLocator) }
    let requests = await denied.recorded()
    XCTAssertTrue(requests.isEmpty)
    let transport = SearchFixtureTransport([
      try EncryptedSpaceFixtures.page([EncryptedSpaceFixtures.drive(rootID: "caf\u{e9}")]),
      EncryptedSpaceFixtures.response(EncryptedSpaceFixtures.xml(id: "cafe\u{301}")),
    ])
    do {
      _ = try await client(transport).fetch(
        for: EncryptedSpaceFixtures.locator(rootID: "caf\u{e9}"),
        credential: FileVersionsFixtures.credential)
      XCTFail("Byte-distinct DAV identity acquired evidence")
    } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
  }

  func testCancellationDuringGraphOrRootReadNeverPublishesProof() async throws {
    for point in [1, 2] {
      let transport = SearchFixtureTransport(
        [
          try EncryptedSpaceFixtures.page([EncryptedSpaceFixtures.drive()]),
          EncryptedSpaceFixtures.response(EncryptedSpaceFixtures.xml()),
        ], cancelAtRequest: point)
      let reader = client(transport)
      let locator = EncryptedSpaceFixtures.locator()
      let task = Task {
        try await reader.fetch(for: locator, credential: FileVersionsFixtures.credential)
      }
      do {
        _ = try await task.value
        XCTFail("Cancelled proof published")
      } catch { XCTAssertTrue(error is CancellationError) }
    }
  }

  func testOrdinaryDAVAndVaultFilenameRefusalRemainIntact() async throws {
    let space = CloudSpace(
      id: "vault", name: "Encrypted", davRoot: EncryptedSpaceFixtures.root, rootItemID: "root")
    let transport = SearchFixtureTransport([
      EncryptedSpaceFixtures.response(EncryptedSpaceFixtures.xml())
    ])
    do {
      _ = try await OpenCloudClient(account: EncryptedSpaceFixtures.account, transport: transport)
        .children(in: space, credential: FileVersionsFixtures.credential)
      XCTFail("Ordinary DAV accepted a vault marker")
    } catch { XCTAssertEqual(error as? CloudError, .vaultUnsupported) }
    XCTAssertThrowsError(
      try EndpointPolicy(server: EncryptedSpaceFixtures.account.server).davRoot(
        EncryptedSpaceFixtures.root.deletingLastPathComponent().appendingPathComponent(
          "folder.vault")))
  }

  private func client(_ transport: SearchFixtureTransport) -> EncryptedSpaceRootProofClient {
    EncryptedSpaceRootProofClient(account: EncryptedSpaceFixtures.account, transport: transport)
  }
}
