import Foundation
import XCTest

@testable import RaiunCore

private actor FixtureTransport: HTTPTransport {
  var responses: [HTTPResponse]
  var requests: [URLRequest] = []
  init(_ responses: [HTTPResponse]) { self.responses = responses }
  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    guard !responses.isEmpty else { throw CloudError.network }
    return responses.removeFirst()
  }
  func recorded() -> [URLRequest] { requests }
}

private actor CurrentScopeChecks {
  private let failingCall: Int?
  private var calls = 0

  init(failingCall: Int? = nil) { self.failingCall = failingCall }

  func requireCurrent() throws {
    calls += 1
    if calls == failingCall { throw CloudError.invalidResponse }
  }

  func count() -> Int { calls }
}

final class OpenCloudClientTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test")!
  private let root = URL(string: "https://cloud.example.test/dav/spaces/space")!
  private var account: CloudAccount {
    CloudAccount(id: "account", server: server, displayName: "Example")
  }
  private var space: CloudSpace {
    CloudSpace(id: "space", name: "Personal", davRoot: root, rootItemID: "root")
  }
  private var credential: AccessCredential { .bearer("synthetic-token") }

  func testSpacesFollowsSameEndpointPaginationAndExcludesVaults() async throws {
    let page1 =
      #"{"value":[{"id":"space","name":"Personal","root":{"id":"root","webDavUrl":"https://cloud.example.test/dav/spaces/space"}}],"@odata.nextLink":"?page=2"}"#
    let page2 =
      #"{"value":[{"id":"vault","name":"Encrypted","@libre.graph.contentType":"application/vnd.opencloud.vault"}]}"#
    let transport = FixtureTransport([json(page1), json(page2)])
    let client = OpenCloudClient(account: account, transport: transport)
    let spaces = try await client.listSpaces(credential: credential)
    XCTAssertEqual(spaces, [space])
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 2)
    XCTAssertEqual(requests[1].url?.query, "page=2")
    XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
  }

  func testUnmeteredPolicyConstrainsGraphDAVBackupCreateAndReadbackRequests() async throws {
    let base = root.appendingPathComponent("Backup")
    let target = base.appendingPathComponent("2026")
    func folder(_ url: URL, _ id: String) -> HTTPResponse {
      xml(multistatus([response(href: url.path, id: id, folder: true)]))
    }
    let graph =
      #"{"value":[{"id":"space","name":"Personal","root":{"id":"root","webDavUrl":"https://cloud.example.test/dav/spaces/space"}}]}"#
    let transport = FixtureTransport([
      json(graph), folder(root, "root"), folder(base, "backup"),
      HTTPResponse(status: 404, body: Data()), folder(base, "backup"),
      HTTPResponse(status: 201, body: Data()), folder(target, "target"),
    ])
    let client = OpenCloudClient(
      account: account, transport: transport, networkPolicy: .unmeteredOnly)
    _ = try await client.listSpaces(credential: credential)
    try await client.prepareBackupUploadFolder(
      target, under: base, in: space, credential: credential)

    let requests = await transport.recorded()
    XCTAssertEqual(
      requests.map(\.httpMethod),
      ["GET", "PROPFIND", "PROPFIND", "PROPFIND", "PROPFIND", "MKCOL", "PROPFIND"])
    XCTAssertTrue(requests.allSatisfy { !$0.allowsCellularAccess })
    #if canImport(Darwin)
      XCTAssertTrue(requests.allSatisfy { !$0.allowsExpensiveNetworkAccess })
    #endif
  }

  func testStandardClientKeepsDefaultNetworkAccessForGraphRequests() async throws {
    let transport = FixtureTransport([SearchFixtures.spaces([space])])
    _ = try await OpenCloudClient(account: account, transport: transport).listSpaces(
      credential: credential)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 1)
    XCTAssertTrue(requests[0].allowsCellularAccess)
    #if canImport(Darwin)
      XCTAssertTrue(requests[0].allowsExpensiveNetworkAccess)
    #endif
  }

  func testSpacePresentationDoesNotChangeIdentityOrPersistence() async throws {
    let payload =
      #"{"value":[{"id":"space","name":"Personal","description":"Project documents","owner":{"user":{"displayName":"Design team"}},"quota":{"total":100,"used":18,"remaining":82},"root":{"id":"root","webDavUrl":"https://cloud.example.test/dav/spaces/space"}}]}"#
    let transport = FixtureTransport([json(payload)])
    let spaces = try await OpenCloudClient(account: account, transport: transport).listSpaces(
      credential: credential)
    let parsed = try XCTUnwrap(spaces.first)
    XCTAssertEqual(parsed.presentation?.description, "Project documents")
    XCTAssertEqual(parsed.presentation?.ownerName, "Design team")
    XCTAssertEqual(parsed.presentation?.usedBytes, 18)
    XCTAssertEqual(parsed.presentation?.remainingBytes, 82)
    XCTAssertEqual(parsed.presentation?.totalBytes, 100)
    XCTAssertEqual(parsed, space)
    XCTAssertEqual(Set([parsed, space]).count, 1)
    let encoded = try JSONEncoder().encode(parsed)
    let restored = try JSONDecoder().decode(CloudSpace.self, from: encoded)
    XCTAssertEqual(restored, space)
    XCTAssertNil(restored.presentation)
    let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    XCTAssertNil(keys["presentation"])
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(requests.first?.url?.path, "/graph/v1.0/me/drives")
    XCTAssertNil(requests.first?.url?.query)
  }

  func testMalformedSpacePresentationDoesNotRejectValidSpace() async throws {
    let hints = [
      #""description":42,"owner":false,"quota":{"total":true,"used":-1,"remaining":"82"}"#,
      #""description":"line\ncontrol","owner":{"user":{"displayName":42}},"quota":{"total":100,"used":101,"remaining":102}"#,
      "\"description\":\"\(String(repeating: "x", count: 513))\",\"owner\":{\"user\":{\"displayName\":\"\(String(repeating: "y", count: 129))\"}},\"quota\":false",
    ]
    for hint in hints {
      let payload =
        "{\"value\":[{\"id\":\"space\",\"name\":\"Personal\",\(hint),\"root\":{\"id\":\"root\",\"webDavUrl\":\"https://cloud.example.test/dav/spaces/space\"}}]}"
      let transport = FixtureTransport([json(payload)])
      let spaces = try await OpenCloudClient(account: account, transport: transport).listSpaces(
        credential: credential)
      let parsed = try XCTUnwrap(spaces.first)
      XCTAssertEqual(parsed, space)
      XCTAssertNil(parsed.presentation?.description)
      XCTAssertNil(parsed.presentation?.ownerName)
      XCTAssertNil(parsed.presentation?.usedBytes)
      XCTAssertNil(parsed.presentation?.remainingBytes)
    }
  }

  func testForeignPaginationNeverReceivesCredential() async throws {
    let payload =
      #"{"value":[],"@odata.nextLink":"https://other.example.test/graph/v1.0/me/drives"}"#
    let transport = FixtureTransport([json(payload)])
    do {
      _ = try await OpenCloudClient(account: account, transport: transport).listSpaces(
        credential: credential)
      XCTFail("Foreign pagination accepted")
    } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 1)
  }

  func testPersonalSpaceRequiresTheExplicitGraphDriveType() async throws {
    let types = [
      ("personal", "Home"), ("virtual", "Personal"), ("project", "Team"), ("custom", "Old"),
    ]
    let drives = types.enumerated().map { index, type in
      #"{"id":"space\#(index)","name":"\#(type.1)","driveType":"\#(type.0)","root":{"id":"root\#(index)","webDavUrl":"https://cloud.example.test/dav/spaces/space\#(index)"}}"#
    }
    let transport = FixtureTransport([json("{\"value\":[\(drives.joined(separator: ","))]}")])
    let spaces = try await OpenCloudClient(account: account, transport: transport).listSpaces(
      credential: credential)
    XCTAssertEqual(spaces.filter { $0.isPersonal == true }.map(\.name), ["Home"])
    XCTAssertEqual(spaces.first { $0.name == "Personal" }?.isPersonal, false)
    XCTAssertNil(spaces.first { $0.name == "Old" }?.isPersonal)
  }

  func testDuplicateSpacesFailEntireSnapshot() async throws {
    let drive =
      #"{"id":"space","name":"Personal","root":{"id":"root","webDavUrl":"https://cloud.example.test/dav/spaces/space"}}"#
    let transport = FixtureTransport([json("{\"value\":[\(drive),\(drive)]}")])
    do {
      _ = try await OpenCloudClient(account: account, transport: transport).listSpaces(
        credential: credential)
      XCTFail("Duplicate space accepted")
    } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
  }

  func testDAVListingParsesRealPropertiesAndExcludesEncryptedChildren() async throws {
    let payload = multistatus([
      response(href: "/dav/spaces/space/", id: "root", folder: true),
      response(href: "/dav/spaces/space/A%20%26%20B.txt", id: "file", folder: false),
      response(href: "/dav/spaces/space/secret", id: "secret", folder: true, marker: "token"),
    ])
    let transport = FixtureTransport([xml(payload)])
    let items = try await OpenCloudClient(account: account, transport: transport).children(
      in: space, credential: credential)
    XCTAssertEqual(items.count, 1)
    XCTAssertEqual(items[0].name, "A & B.txt")
    XCTAssertEqual(items[0].size, 12)
    XCTAssertEqual(items[0].etag, "\"v1\"")
    XCTAssertEqual(items[0].modifiedAt, Date(timeIntervalSince1970: 784_111_777))
    let requests = await transport.recorded()
    XCTAssertEqual(requests.first?.httpMethod, "PROPFIND")
    XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Depth"), "1")
    let body = try XCTUnwrap(requests.first?.httpBody)
    XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("<d:creationdate/>"))
  }

  func testFolderPresentationHintsComeFromDAVWithoutChangingItemIdentityOrEncoding() throws {
    let base = response(href: "/dav/spaces/space/report.jpg", id: "file", folder: false)
    let serverPDF = base.replacingOccurrences(
      of: "<d:getcontenttype>text/plain</d:getcontenttype>",
      with: """
        <d:getcontenttype> Application/PDF ; charset=utf-8 </d:getcontenttype>
        <d:creationdate>2000-01-01T00:00:00Z</d:creationdate>
        """)
    let rootRow = response(href: "/dav/spaces/space/", id: "root", folder: true)
    let unknown = try XCTUnwrap(parse(multistatus([rootRow, base])).first)
    let typed = try XCTUnwrap(parse(multistatus([rootRow, serverPDF])).first)
    XCTAssertNil(unknown.listedFileType)
    XCTAssertNil(unknown.listedCreationDate)
    XCTAssertEqual(unknown.listedContentType, "text/plain")
    XCTAssertEqual(typed.listedFileType, .pdf)
    XCTAssertEqual(typed.listedContentType, "application/pdf")
    XCTAssertEqual(typed.listedCreationDate, Date(timeIntervalSince1970: 946_684_800))
    XCTAssertEqual(typed, unknown)
    XCTAssertEqual(Set([typed, unknown]).count, 1)

    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    XCTAssertEqual(try encoder.encode(typed), try encoder.encode(unknown))
    let decoded = try JSONDecoder().decode(CloudItem.self, from: encoder.encode(typed))
    XCTAssertEqual(decoded, typed)
    XCTAssertNil(decoded.listedFileType)
    XCTAssertNil(decoded.listedContentType)
    XCTAssertNil(decoded.listedCreationDate)
  }

  func testOrdinarySpaceRootAcceptsOnlyTheDAVRepeatOfItsGraphRootID() async throws {
    let graphID = "storage$space"
    let davID = "storage$space!space"
    let root = server.appendingPathComponent("dav/spaces/" + graphID)
    let space = CloudSpace(id: graphID, name: "Personal", davRoot: root, rootItemID: graphID)
    let selfRow = response(href: root.path + "/", id: davID, folder: true)
    let note = response(href: root.path + "/Note.txt", id: "file", folder: false)
    let transport = FixtureTransport([
      SearchFixtures.spaces([space]), xml(multistatus([selfRow, note])),
      xml(multistatus([selfRow])),
    ])
    let client = OpenCloudClient(account: account, transport: transport)

    let discovered = try await client.listSpaces(credential: credential)
    let ordinarySpace = try XCTUnwrap(discovered.first)
    let children = try await client.children(in: ordinarySpace, credential: credential)
    XCTAssertEqual(children.map(\.id), ["file"])
    try await client.checkOrdinaryUploadFolder(root, in: ordinarySpace, credential: credential)

    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PROPFIND", "PROPFIND"])
    XCTAssertEqual(Array(requests.dropFirst().map(\.url)), [root, root])
    XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Depth") }, [nil, "1", "0"])
  }

  func testDAVRootAliasCannotReplaceAnotherLocationOrAChildID() async throws {
    let graphID = "storage$space"
    let root = server.appendingPathComponent("dav/spaces/" + graphID)
    let folder = root.appendingPathComponent("Folder")
    let space = CloudSpace(id: graphID, name: "Personal", davRoot: root, rootItemID: graphID)
    let invalidRootRows: [(String, CloudError)] = [
      (response(href: root.path, id: "storage$space!other-space", folder: true), .invalidResponse),
      (response(href: root.path, id: "other-storage$space!space", folder: true), .invalidResponse),
      (
        response(href: "/dav/spaces/storage$other-space", id: "storage$space!space", folder: true),
        .invalidResponse
      ),
      (
        response(href: root.path, id: "storage$space!space", folder: true, marker: "encrypted"),
        .vaultUnsupported
      ),
    ]
    for (row, expectedError) in invalidRootRows {
      let transport = FixtureTransport([xml(multistatus([row]))])
      do {
        _ = try await OpenCloudClient(account: account, transport: transport)
          .children(in: space, credential: credential)
        XCTFail("An unrelated or encrypted collection matched the ordinary Space root")
      } catch { XCTAssertEqual(error as? CloudError, expectedError) }
    }

    let child = response(href: folder.path, id: "storage$space!space", folder: true)
    let transport = FixtureTransport([xml(multistatus([child]))])
    do {
      _ = try await OpenCloudClient(account: account, transport: transport)
        .verifiedFolderChildren(at: folder, expectedID: graphID, in: space, credential: credential)
      XCTFail("A child matched an alias that is valid only at the Space root")
    } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
  }

  func testSavedFolderListingRejectsADeviceLocalShortcutToAReplacedFolder() async throws {
    let folder = root.appendingPathComponent("Saved")
    let payload = multistatus([
      response(href: "/dav/spaces/space/Saved/", id: "replacement", folder: true),
      response(href: "/dav/spaces/space/Saved/child.txt", id: "child", folder: false),
    ])
    let transport = FixtureTransport([xml(payload)])
    let client = OpenCloudClient(account: account, transport: transport)
    do {
      _ = try await client.verifiedFolderChildren(
        at: folder, expectedID: "saved", in: space, credential: credential)
      XCTFail("A listing from a different folder identity was accepted")
    } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.url), [folder])
    XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Depth"), "1")
  }

  func testVerifiedFolderCreationChecksExactParentAndReadsBackOneExactChild() async throws {
    let parent = root.appendingPathComponent("Backup")
    let child = parent.appendingPathComponent("2026")
    let transport = FixtureTransport([
      xml(multistatus([response(href: parent.path, id: "backup", folder: true)])),
      HTTPResponse(status: 201, body: Data()),
      xml(multistatus([response(href: parent.path, id: "backup", folder: true)])),
      xml(multistatus([response(href: child.path + "/", id: "new-folder", folder: true)])),
    ])
    let current = CurrentScopeChecks()
    let created = try await OpenCloudClient(account: account, transport: transport)
      .createVerifiedFolder(
        name: "2026", parent: parent, expectedParentID: "backup", in: space,
        credential: credential, requireCurrent: { try await current.requireCurrent() })

    XCTAssertEqual(created.id, "new-folder")
    XCTAssertEqual(created.name, "2026")
    XCTAssertTrue(EncryptedRootMetadata.sameCollection(created.url, child))
    XCTAssertTrue(created.isFolder)
    let guardCount = await current.count()
    XCTAssertEqual(guardCount, 5)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["PROPFIND", "MKCOL", "PROPFIND", "PROPFIND"])
    XCTAssertEqual(requests.map(\.url), [parent, child, parent, child])
    XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Depth") }, ["0", nil, "0", "0"])
    XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
    XCTAssertNil(requests[1].httpBody)
  }

  func testVerifiedFolderCreationRefusesStaleParentBeforeMutation() async throws {
    let parent = root.appendingPathComponent("Backup")
    let child = parent.appendingPathComponent("2026")
    let transport = FixtureTransport([
      xml(multistatus([response(href: parent.path, id: "replacement", folder: true)]))
    ])
    let current = CurrentScopeChecks()
    do {
      _ = try await OpenCloudClient(account: account, transport: transport).createVerifiedFolder(
        name: "2026", parent: parent, expectedParentID: "reviewed", in: space,
        credential: credential, requireCurrent: { try await current.requireCurrent() })
      XCTFail("A replacement parent was allowed to receive MKCOL")
    } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.url), [parent])
    XCTAssertFalse(requests.contains(where: { $0.httpMethod == "MKCOL" && $0.url == child }))
  }

  func testVerifiedFolderCreationDoesNotRetryKnownConflict() async throws {
    let parent = root.appendingPathComponent("Backup")
    let child = parent.appendingPathComponent("2026")
    for status in [405, 409] {
      let transport = FixtureTransport([
        xml(multistatus([response(href: parent.path, id: "backup", folder: true)])),
        HTTPResponse(status: status, body: Data()),
      ])
      do {
        _ = try await OpenCloudClient(account: account, transport: transport).createVerifiedFolder(
          name: "2026", parent: parent, expectedParentID: "backup", in: space,
          credential: credential, requireCurrent: {})
        XCTFail("An existing or replaced target was accepted")
      } catch {
        XCTAssertEqual(error as? VerifiedFolderCreationError, .conflict)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.url), [parent, child])
      XCTAssertEqual(requests.filter { $0.httpMethod == "MKCOL" }.count, 1)
    }
  }

  func testVerifiedFolderCreationMarksDispatchAndReadbackFailuresUncertain() async throws {
    let parent = root.appendingPathComponent("Backup")
    let child = parent.appendingPathComponent("2026")
    let parentRow = xml(multistatus([response(href: parent.path, id: "backup", folder: true)]))

    let lostResponse = FixtureTransport([parentRow])
    do {
      _ = try await OpenCloudClient(account: account, transport: lostResponse).createVerifiedFolder(
        name: "2026", parent: parent, expectedParentID: "backup", in: space,
        credential: credential, requireCurrent: {})
      XCTFail("A lost MKCOL response was treated as a safe retry")
    } catch { XCTAssertEqual(error as? VerifiedFolderCreationError, .outcomeUncertain) }
    let lostRequests = await lostResponse.recorded()
    XCTAssertEqual(lostRequests.filter { $0.httpMethod == "MKCOL" }.count, 1)

    let invalidReadback = FixtureTransport([
      parentRow,
      HTTPResponse(status: 201, body: Data()),
      parentRow,
      xml(multistatus([response(href: child.path, id: "created", folder: false)])),
    ])
    do {
      _ = try await OpenCloudClient(account: account, transport: invalidReadback)
        .createVerifiedFolder(
          name: "2026", parent: parent, expectedParentID: "backup", in: space,
          credential: credential, requireCurrent: {})
      XCTFail("An unverified readback was accepted")
    } catch { XCTAssertEqual(error as? VerifiedFolderCreationError, .outcomeUncertain) }
    let readbackRequests = await invalidReadback.recorded()
    XCTAssertEqual(readbackRequests.filter { $0.httpMethod == "MKCOL" }.count, 1)

    let reusedParentIdentity = FixtureTransport([
      parentRow,
      HTTPResponse(status: 201, body: Data()),
      parentRow,
      xml(multistatus([response(href: child.path, id: "backup", folder: true)])),
    ])
    do {
      _ = try await OpenCloudClient(account: account, transport: reusedParentIdentity)
        .createVerifiedFolder(
          name: "2026", parent: parent, expectedParentID: "backup", in: space,
          credential: credential, requireCurrent: {})
      XCTFail("The parent identity was accepted as a distinct new child")
    } catch { XCTAssertEqual(error as? VerifiedFolderCreationError, .outcomeUncertain) }
    let reusedRequests = await reusedParentIdentity.recorded()
    XCTAssertEqual(reusedRequests.filter { $0.httpMethod == "MKCOL" }.count, 1)
  }

  func testVerifiedFolderCreationScopeLossAfterDispatchIsUncertain() async throws {
    let parent = root.appendingPathComponent("Backup")
    let child = parent.appendingPathComponent("2026")
    let transport = FixtureTransport([
      xml(multistatus([response(href: parent.path, id: "backup", folder: true)])),
      HTTPResponse(status: 201, body: Data()),
    ])
    let current = CurrentScopeChecks(failingCall: 3)
    do {
      _ = try await OpenCloudClient(account: account, transport: transport).createVerifiedFolder(
        name: "2026", parent: parent, expectedParentID: "backup", in: space,
        credential: credential, requireCurrent: { try await current.requireCurrent() })
      XCTFail("A scope loss after MKCOL was reported as a safe no-op")
    } catch { XCTAssertEqual(error as? VerifiedFolderCreationError, .outcomeUncertain) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["PROPFIND", "MKCOL"])
    XCTAssertEqual(requests.map(\.url), [parent, child])
  }

  func testVerifiedFolderCreationScopeChangeBeforeDispatchIsKnownNoMutation() async throws {
    let parent = root.appendingPathComponent("Backup")
    let child = parent.appendingPathComponent("2026")
    let transport = FixtureTransport([
      xml(multistatus([response(href: parent.path, id: "backup", folder: true)]))
    ])
    let current = CurrentScopeChecks(failingCall: 2)
    do {
      _ = try await OpenCloudClient(account: account, transport: transport).createVerifiedFolder(
        name: "2026", parent: parent, expectedParentID: "backup", in: space,
        credential: credential, requireCurrent: { try await current.requireCurrent() })
      XCTFail("A stale picker scope reached MKCOL")
    } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.url), [parent])
    XCTAssertFalse(requests.contains(where: { $0.httpMethod == "MKCOL" && $0.url == child }))
  }

  func testBackupCreatesOnlyMissingChildAndRequiresFreshOrdinaryMetadata() async throws {
    let base = root.appendingPathComponent("Backup")
    let target = base.appendingPathComponent("2026")
    func folder(_ url: URL, _ id: String, marker: String = "") -> HTTPResponse {
      xml(multistatus([response(href: url.path, id: id, folder: true, marker: marker)]))
    }
    let transport = FixtureTransport([
      folder(root, "root"), folder(base, "backup"), HTTPResponse(status: 404, body: Data()),
      folder(base, "backup"), HTTPResponse(status: 201, body: Data()),
      folder(target, "encrypted", marker: "synthetic-encryption-marker"),
    ])
    do {
      try await OpenCloudClient(account: account, transport: transport).prepareBackupUploadFolder(
        target, under: base, in: space, credential: credential)
      XCTFail("Newly created directory bypassed the fresh ordinary metadata check")
    } catch {
      XCTAssertEqual(error as? CloudError, .vaultUnsupported)
    }
    let requests = await transport.recorded()
    XCTAssertEqual(
      requests.map(\.httpMethod),
      ["PROPFIND", "PROPFIND", "PROPFIND", "PROPFIND", "MKCOL", "PROPFIND"])
    XCTAssertEqual(requests.map(\.url), [root, base, target, base, target, target])
  }

  func testBackupRefusesDifferentSubtreeBeforeTransport() async throws {
    let base = root.appendingPathComponent("Backup")
    let target = root.appendingPathComponent("Backup-other/date")
    let transport = FixtureTransport([])
    do {
      try await OpenCloudClient(account: account, transport: transport).prepareBackupUploadFolder(
        target, under: base, in: space, credential: credential)
      XCTFail("A different destination subtree reached the backup transport")
    } catch {
      XCTAssertEqual(error as? CloudError, .invalidEndpoint)
    }
    let requests = await transport.recorded()
    XCTAssertTrue(requests.isEmpty)
  }

  func testBackupRefusesReplacementAtTheReviewedFolderURL() async throws {
    let base = root.appendingPathComponent("Backup")
    let target = base.appendingPathComponent("2026")
    let transport = FixtureTransport([
      xml(multistatus([response(href: root.path, id: "root", folder: true)])),
      xml(multistatus([response(href: base.path, id: "replacement", folder: true)])),
    ])
    do {
      try await OpenCloudClient(account: account, transport: transport).prepareBackupUploadFolder(
        target, under: base, expectedBaseID: "reviewed", in: space, credential: credential)
      XCTFail("A replaced destination folder reached backup creation")
    } catch {
      XCTAssertEqual(error as? CloudError, .invalidResponse)
    }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["PROPFIND", "PROPFIND"])
    XCTAssertEqual(requests.map(\.url), [root, base])
  }

  func testDAVRejectsMissingSelfForeignHrefDuplicatesAndFailedResourceType() throws {
    let selfEntry = response(href: "/dav/spaces/space", id: "root", folder: true)
    let child = response(href: "/dav/spaces/space/file", id: "file", folder: false)
    let invalidListings = [
      multistatus([child]),
      multistatus([
        selfEntry,
        response(
          href: "https://other.example.test/dav/spaces/space/file", id: "file", folder: false),
      ]),
      multistatus([selfEntry, child, child]),
      multistatus([
        selfEntry,
        child.replacingOccurrences(of: "HTTP/1.1 200 OK", with: "HTTP/1.1 403 Forbidden"),
      ]),
      multistatus([
        selfEntry, response(href: "/dav/spaces/space/deep/file", id: "file", folder: false),
      ]),
    ]
    for fixture in invalidListings {
      XCTAssertThrowsError(try parse(fixture))
    }
  }

  func testDAVRejectsEntitiesOversizeAndVaultRoot() throws {
    XCTAssertThrowsError(
      try parse("<!DOCTYPE x [<!ENTITY x SYSTEM 'file:///private/example'>]><x>&x;</x>"))
    XCTAssertThrowsError(
      try parse(
        multistatus([
          response(href: "/dav/spaces/space", id: "root", folder: true, marker: "encrypted")
        ]))
    ) {
      XCTAssertEqual($0 as? CloudError, .vaultUnsupported)
    }
    let policy = try EndpointPolicy(server: server)
    XCTAssertThrowsError(
      try DavMultistatus.parse(
        Data(repeating: 32, count: DavMultistatus.maximumBytes + 1),
        requested: root, root: root, policy: policy, children: true)
    ) {
      XCTAssertEqual($0 as? CloudError, .responseTooLarge)
    }
  }

  func testDAVAcceptsOwnCloudSizeAndCDATAAndRefusesNestedVaultMarker() throws {
    let selfEntry = response(href: "/dav/spaces/space", id: "root", folder: true)
    let child = response(href: "/dav/spaces/space/file", id: "file", folder: false)
      .replacingOccurrences(
        of: "<d:getcontentlength>12</d:getcontentlength>", with: "<oc:size><![CDATA[12]]></oc:size>"
      )
    XCTAssertEqual(try parse(multistatus([selfEntry, child])).first?.size, 12)
    let malformed = child.replacingOccurrences(
      of: "<v:integrity-id></v:integrity-id>",
      with: "<v:integrity-id><v:token>encrypted</v:token></v:integrity-id>")
    XCTAssertThrowsError(try parse(multistatus([selfEntry, malformed])))
  }

  func testGraphAcceptsEmptyDeletedFacetWithoutHidingOrdinarySpace() async throws {
    let payload =
      #"{"value":[{"id":"space","name":"Personal","root":{"id":"root","webDavUrl":"https://cloud.example.test/dav/spaces/space","deleted":{}}}]}"#
    let transport = FixtureTransport([json(payload)])
    let spaces = try await OpenCloudClient(account: account, transport: transport).listSpaces(
      credential: credential)
    XCTAssertEqual(spaces, [space])
  }

  func testEndpointPolicyRefusesCredentialsTraversalInsecureAndVaultPaths() throws {
    for value in [
      "http://cloud.example.test", "https://user:password@cloud.example.test",
      "https://cloud.example.test?secret=x",
      "https://cloud.example.test/dav/%2e%2e/private",
      "https://cloud.example.test/dav/%252e%252e/private",
      "https://cloud.example.test/dav/a%2Fb",
    ] {
      XCTAssertThrowsError(try EndpointPolicy(server: URL(string: value)!))
    }
    let client = OpenCloudClient(account: account)
    for name in ["..", ".", "a/b", "a\\b", "bad\nname", "key.VAULT"] {
      XCTAssertThrowsError(try client.childURL(name: name, parent: root, in: space))
    }
    XCTAssertEqual(
      try client.childURL(name: "A & B.txt", parent: root, in: space).lastPathComponent, "A & B.txt"
    )
    XCTAssertEqual(
      try client.childURL(name: "100% complete.txt", parent: root, in: space).lastPathComponent,
      "100% complete.txt")
  }

  func testConditionalRequestsNeverAllowUnconditionalOverwrite() throws {
    let client = OpenCloudClient(account: account)
    let destination = root.appendingPathComponent("file")
    let create = try client.uploadRequest(
      to: destination, in: space, length: 12, contentType: "text/plain",
      condition: .createOnly, credential: credential)
    XCTAssertEqual(create.value(forHTTPHeaderField: "If-None-Match"), "*")
    let replace = try client.uploadRequest(
      to: destination, in: space, length: 12, contentType: "text/plain",
      condition: .replace(expectedETag: "\"v1\""), credential: credential)
    XCTAssertEqual(replace.value(forHTTPHeaderField: "If-Match"), "\"v1\"")
    for invalid in ["*", "W/\"v1\"", "\"one\", \"two\"", "\"bad\nvalue\""] {
      XCTAssertThrowsError(
        try client.uploadRequest(
          to: destination, in: space, length: 12, contentType: "text/plain",
          condition: .replace(expectedETag: invalid), credential: credential))
    }
    let item = CloudItem(
      id: "file", name: "file", url: destination, isFolder: false, size: 12, modifiedAt: nil,
      etag: "\"v1\"")
    let download = try client.downloadRequest(for: item, in: space, credential: credential)
    XCTAssertEqual(download.value(forHTTPHeaderField: "If-Match"), "\"v1\"")
    XCTAssertEqual(download.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
  }

  func testDeleteRefreshesIdentityAndVersionAndSendsConditionalMutation() async throws {
    let item = CloudItem(
      id: "file", name: "file", url: root.appendingPathComponent("file"), isFolder: false,
      size: 12, modifiedAt: nil, etag: "\"v1\"")
    let stat = multistatus([response(href: "/dav/spaces/space/file", id: "file", folder: false)])
    let transport = FixtureTransport([xml(stat), HTTPResponse(status: 204, body: Data())])
    try await OpenCloudClient(account: account, transport: transport).delete(
      item: item, in: space, credential: credential)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["PROPFIND", "DELETE"])
    XCTAssertEqual(requests[1].value(forHTTPHeaderField: "If-Match"), "\"v1\"")
  }

  func testChangedVersionStopsMutation() async throws {
    let item = CloudItem(
      id: "file", name: "file", url: root.appendingPathComponent("file"), isFolder: false,
      size: 12, modifiedAt: nil, etag: "\"older\"")
    let transport = FixtureTransport([
      xml(multistatus([response(href: "/dav/spaces/space/file", id: "file", folder: false)]))
    ])
    do {
      try await OpenCloudClient(account: account, transport: transport).delete(
        item: item, in: space, credential: credential)
      XCTFail("Stale deletion accepted")
    } catch { XCTAssertEqual(error as? CloudError, .preconditionRequired) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 1)
  }

  func testRenameVerifiesParentAndNeverOverwritesDestination() async throws {
    let item = CloudItem(
      id: "file", name: "file", url: root.appendingPathComponent("file"), isFolder: false,
      size: 12, modifiedAt: nil, etag: "\"v1\"")
    let transport = FixtureTransport([
      xml(multistatus([response(href: "/dav/spaces/space/file", id: "file", folder: false)])),
      xml(multistatus([response(href: "/dav/spaces/space", id: "root", folder: true)])),
      HTTPResponse(status: 201, body: Data()),
    ])
    try await OpenCloudClient(account: account, transport: transport).rename(
      item: item, name: "renamed.txt", in: space,
      credential: credential)
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["PROPFIND", "PROPFIND", "MOVE"])
    XCTAssertEqual(requests[2].value(forHTTPHeaderField: "Overwrite"), "F")
    XCTAssertEqual(requests[2].value(forHTTPHeaderField: "If-Match"), "\"v1\"")
    XCTAssertEqual(
      requests[2].value(forHTTPHeaderField: "Destination"),
      root.appendingPathComponent("renamed.txt").absoluteString)
  }

  func testSpaceRootAndVaultItemsCannotBeDeleted() async throws {
    let transport = FixtureTransport([])
    let client = OpenCloudClient(account: account, transport: transport)
    let protectedItems = [
      CloudItem(
        id: "root", name: "Personal", url: root, isFolder: true, size: nil, modifiedAt: nil,
        etag: "\"v1\""),
      CloudItem(
        id: "vault", name: "secret", url: root.appendingPathComponent("secret"), isFolder: true,
        size: nil, modifiedAt: nil, etag: "\"v1\"", isEncryptedBoundary: true),
    ]
    for item in protectedItems {
      do {
        try await client.delete(item: item, in: space, credential: credential)
        XCTFail("Protected item deletion accepted")
      } catch { XCTAssertTrue(error is CloudError) }
    }
    let requests = await transport.recorded()
    XCTAssertTrue(requests.isEmpty)
  }

  private func parse(_ text: String) throws -> [CloudItem] {
    try DavMultistatus.parse(
      Data(text.utf8), requested: root, root: root,
      policy: EndpointPolicy(server: server), children: true, expectedID: "root")
  }

  private func json(_ text: String) -> HTTPResponse {
    HTTPResponse(status: 200, body: Data(text.utf8))
  }
  private func xml(_ text: String) -> HTTPResponse {
    HTTPResponse(status: 207, body: Data(text.utf8))
  }
  private func multistatus(_ entries: [String]) -> String {
    "<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\" xmlns:v=\"ocrclone\">\(entries.joined())</d:multistatus>"
  }
  private func response(href: String, id: String, folder: Bool, marker: String = "") -> String {
    """
    <d:response><d:href>\(href)</d:href><d:propstat><d:prop>
    <oc:fileid>\(id)</oc:fileid><d:resourcetype>\(folder ? "<d:collection/>" : "")</d:resourcetype>
    <d:getcontentlength>12</d:getcontentlength><d:getetag>"v1"</d:getetag>
    <d:getlastmodified>Sun, 06 Nov 1994 08:49:37 GMT</d:getlastmodified>
    <d:getcontenttype>\(folder ? "httpd/unix-directory" : "text/plain")</d:getcontenttype>
    <v:integrity-id>\(marker)</v:integrity-id></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
    """
  }
}
