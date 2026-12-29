import Foundation
import XCTest

@testable import RaiunCore

final class ReceivedShareFolderTests: XCTestCase {
  private let account = SearchFixtures.account
  private let credential = SearchFixtures.credential
  private let drive = "storage$team!team"
  private let item = "storage$team!folder"
  private let shareJail =
    "a0ca6a90-a365-4782-871e-d44447bbc668$a0ca6a90-a365-4782-871e-d44447bbc668"

  private var visibilityEndpoint: URL {
    account.server.appendingPathComponent("graph/v1beta1/drives")
      .appendingPathComponent(shareJail).appendingPathComponent("items")
      .appendingPathComponent(shareJail + "!storage:team:grant")
  }

  private var shares: URL {
    account.server.appendingPathComponent("graph/v1beta1/me/drive/sharedWithMe")
  }

  private var graph: URL {
    var parts = URLComponents(
      url: account.server.appendingPathComponent("graph/v1.0/drives"),
      resolvingAgainstBaseURL: false)!
    parts.percentEncodedPath += "/\(drive)/items/\(item)"
    parts.queryItems = [
      URLQueryItem(name: "$select", value: "@libre.graph.permissions.actions.allowedValues")
    ]
    return parts.url!
  }

  private var mounts: URL {
    var parts = URLComponents(
      url: account.server.appendingPathComponent("graph/v1beta1/me/drives"),
      resolvingAgainstBaseURL: false)!
    parts.queryItems = [URLQueryItem(name: "$filter", value: "driveType eq mountpoint")]
    return parts.url!
  }

  private var folder: URL {
    account.server.appendingPathComponent("dav/spaces/\(drive)/Team Docs")
  }

  func testFolderVisibilityUsesOnlyTheOuterMountThenPublishesConfirmedInventory() async throws {
    for desired in [true, false] {
      let selected = try await visibilitySelection(hidden: !desired)
      let transport = SearchFixtureTransport([
        visibilityInventory(hidden: !desired), effective(address: folder.absoluteString),
        dav(row()),
        response(visibilityRow(hidden: desired), url: visibilityEndpoint),
        visibilityInventory(hidden: desired),
      ])
      let rows = try await client(transport)
        .setHidden(desired, for: selected, credential: credential) {}
      XCTAssertEqual(rows.map(\.isHidden), [desired])
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.url), [shares, graph, folder, visibilityEndpoint, shares])
      XCTAssertEqual(
        requests.map(\.httpMethod), ["GET", "GET", "PROPFIND", "PATCH", "GET"])
      let patch = try XCTUnwrap(requests.first { $0.httpMethod == "PATCH" })
      XCTAssertEqual(patch.url?.lastPathComponent, shareJail + "!storage:team:grant")
      XCTAssertEqual(patch.value(forHTTPHeaderField: "Content-Type"), "application/json")
      XCTAssertFalse(patch.httpShouldHandleCookies)
      let body = try XCTUnwrap(patch.httpBody)
      XCTAssertEqual(
        try JSONDecoder().decode([String: Bool].self, from: body), ["@UI.Hidden": desired])
    }
  }

  func testMissingAndMalformedOuterDriveStayReadOnly() async throws {
    for parent in ["null", "[]", #"{"driveId":"owner-drive","driveType":"virtual"}"#] {
      let selected = try await visibilitySelection(hidden: false, parent: parent)
      XCTAssertFalse(selected.canChangeVisibility)
      let noRequests = SearchFixtureTransport([])
      await assertVisibilityFailure(.unavailable, selected: selected, transport: noRequests)
      let requests = await noRequests.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testChangedMountRemoteIdentityOrVisibilityRejectsBeforeAnyMutation() async throws {
    let selected = try await visibilitySelection(hidden: false)
    for inventory in [
      visibilityInventory(hidden: false, outerID: shareJail + "!storage:team:replacement"),
      visibilityInventory(hidden: false, parent: "null"),
      visibilityInventory(hidden: false, remoteID: "storage$team!replacement"),
      visibilityInventory(hidden: true),
    ] {
      let transport = SearchFixtureTransport([inventory])
      await assertVisibilityFailure(.changed, selected: selected, transport: transport)
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }
  }

  func testUnprovenOrdinaryFolderCannotChangeVisibility() async throws {
    let selected = try await visibilitySelection(hidden: false)
    let transport = SearchFixtureTransport([
      visibilityInventory(hidden: false), effective(address: folder.absoluteString),
      dav(row(marker: "opaque")),
    ])
    do {
      _ = try await client(transport).setHidden(true, for: selected, credential: credential) {}
      XCTFail("An encrypted root was admitted")
    } catch { XCTAssertEqual(error as? CloudError, .vaultUnsupported) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "PROPFIND"])
  }

  func testUnexpectedAcknowledgementOrMismatchedReadbackIsUncertainWithoutRetry() async throws {
    let selected = try await visibilitySelection(hidden: false)
    let preflight = [
      visibilityInventory(hidden: false), effective(address: folder.absoluteString), dav(row()),
    ]
    let acknowledgement = response(visibilityRow(hidden: true), url: visibilityEndpoint)
    for outcome in [
      [response("", url: visibilityEndpoint, status: 204)],
      [response(visibilityRow(hidden: false), url: visibilityEndpoint)],
      [response(visibilityRow(hidden: true, remoteID: "replacement"), url: visibilityEndpoint)],
      [response(visibilityRow(hidden: true), url: graph)],
      [acknowledgement, visibilityInventory(hidden: false)],
    ] {
      let transport = SearchFixtureTransport(preflight + outcome)
      await assertVisibilityFailure(.outcomeUncertain, selected: selected, transport: transport)
      let methods = await transport.recorded().map(\.httpMethod)
      XCTAssertEqual(
        methods, ["GET", "GET", "PROPFIND", "PATCH"] + (outcome.count == 2 ? ["GET"] : []))
    }
  }

  func testVisibilityAdmissionLossBeforeAndAfterDispatchNeverPublishes() async throws {
    let selected = try await visibilitySelection(hidden: false)
    for stopAfter in [3, 4] {
      let transport = SearchFixtureTransport([
        visibilityInventory(hidden: false), effective(address: folder.absoluteString), dav(row()),
        response(visibilityRow(hidden: true), url: visibilityEndpoint),
      ])
      do {
        _ = try await client(transport).setHidden(true, for: selected, credential: credential) {
          guard await transport.recorded().count < stopAfter else { throw CancellationError() }
        }
        XCTFail("A revoked scene produced a visibility result")
      } catch {
        if stopAfter == 3 {
          XCTAssertTrue(error is CancellationError)
        } else {
          XCTAssertEqual(error as? ReceivedShareVisibilityError, .outcomeUncertain)
        }
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, stopAfter)
    }
  }

  func testFreshOpenCloudMountResolvesRemoteRootAndListsOrdinaryChildren() async throws {
    let selected = try await selection()
    let mountPage2 = try XCTUnwrap(URL(string: "?page=2", relativeTo: mounts)?.absoluteURL)
    let transport = SearchFixtureTransport([
      inventory(),
      effective(),
      response(#"{"value":[],"@odata.nextLink":"?page=2"}"#, url: mounts),
      mount(url: mountPage2),
      dav(row()),
      dav(
        row()
          + row(href: folder.path + "/Child", id: "child")
          + row(href: folder.path + "/Draft%20notes.txt", id: "file", isFolder: false)
          + row(href: folder.path + "/Private.vault", id: "vault", marker: "opaque")),
    ])
    let entries = try await client(transport).browseFolder(selected, credential: credential)
    XCTAssertEqual(entries.map(\.id), ["child", "file"].map { Data($0.utf8) })
    XCTAssertEqual(entries.map(\.name), ["Child", "Draft notes.txt"])
    XCTAssertEqual(entries.map(\.isFolder), [true, false])
    XCTAssertEqual(entries.map(\.size), [nil, 12])
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.url), [shares, graph, mounts, mountPage2, folder, folder])
    XCTAssertEqual(
      requests.map(\.httpMethod), ["GET", "GET", "GET", "GET", "PROPFIND", "PROPFIND"])
    XCTAssertEqual(
      requests.map { $0.value(forHTTPHeaderField: "Depth") }, [nil, nil, nil, nil, "0", "1"])
    XCTAssertTrue(
      requests.allSatisfy {
        !$0.httpShouldHandleCookies && $0.value(forHTTPHeaderField: "Cache-Control") == "no-store"
          && $0.value(forHTTPHeaderField: "Authorization") != nil
      })
  }

  func testOnlyMatchingCollectionWithExplicitEffectivePermissionMayList() async throws {
    let selected = try await selection()
    let rejected: [(HTTPResponse, CloudError)] = [
      (effective(actions: #"["libre.graph/driveItem/content/read"]"#), .http(403)),
      (effective(id: "replacement"), .http(404)),
      (effective(parent: "storage$foreign"), .http(404)),
      (effective(address: "https://other.example.test/dav/spaces/other"), .invalidEndpoint),
      (
        effective(address: account.server.absoluteString + "/dav/spaces/storage$foreign/folder"),
        .invalidEndpoint
      ),
      (response("", url: graph, status: 410), .http(410)),
    ]
    for (graphResponse, error) in rejected {
      let transport = SearchFixtureTransport([inventory(), graphResponse])
      await assertFailure(error, selected: selected, transport: transport)
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.url), [shares, graph])
    }
  }

  func testStaleSelectionAndMissingMountStopBeforeDAV() async throws {
    let selected = try await selection()
    let changed = SearchFixtureTransport([inventory(remoteID: "storage$team!new")])
    await assertFailure(.http(404), selected: selected, transport: changed)
    let changedRequests = await changed.recorded()
    XCTAssertEqual(changedRequests.map(\.url), [shares])

    for mountReply in [
      response(#"{"value":[]}"#, url: mounts),
      mount(rootID: "storage$foreign!foreign"),
      response(#"{"value":[],"@odata.nextLink":"https://other.example.test/drives"}"#, url: mounts),
    ] {
      let transport = SearchFixtureTransport([inventory(), effective(), mountReply])
      do {
        _ = try await client(transport).browseFolder(selected, credential: credential)
        XCTFail("An unsupported mount produced a listing")
      } catch { XCTAssertTrue(error is CloudError) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.url), [shares, graph, mounts])
    }
  }

  func testOwnIdentityAndOrdinaryMarkersAreRequiredBeforeListingOrPublishing() async throws {
    let selected = try await selection()
    let prefix = [inventory(), effective(address: folder.absoluteString)]
    for (proof, expected) in [
      (dav(row(id: "replacement")), CloudError.http(404)),
      (dav(row(id: "storage$team")), CloudError.http(404)),
      (dav(row(marker: "opaque")), CloudError.vaultUnsupported),
      (dav(row(omitMarker: true)), CloudError.invalidResponse),
      (dav(row().replacingOccurrences(of: "oc:fileid", with: "oc:id")), CloudError.invalidResponse),
    ] {
      let transport = SearchFixtureTransport(prefix + [proof])
      await assertFailure(expected, selected: selected, transport: transport)
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.url), [shares, graph, folder])
    }

    for badRow in [
      row(href: folder.path + "/Nested/Grandchild", id: "too-deep"),
      row(href: folder.path + "/%2e%2e/Other", id: "escaped"),
      row(href: "https://other.example.test\(folder.path)/Foreign", id: "foreign"),
      row(href: folder.path + "/Different-path", id: item),
    ] {
      let transport = SearchFixtureTransport(prefix + [dav(row()), dav(row() + badRow)])
      do {
        _ = try await client(transport).browseFolder(selected, credential: credential)
        XCTFail("A malformed listing produced items")
      } catch { XCTAssertTrue(error is CloudError) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.url), [shares, graph, folder, folder])
    }

    let replaced = SearchFixtureTransport(prefix + [dav(row()), dav(row(id: "replacement"))])
    await assertFailure(.http(404), selected: selected, transport: replaced)
    let requests = await replaced.recorded()
    XCTAssertEqual(requests.map(\.url), [shares, graph, folder, folder])
  }

  func testSceneAdmissionBeforeListingAndBeforePublication() async throws {
    let selected = try await selection()
    for stopAfter in [3, 4] {
      let transport = SearchFixtureTransport([
        inventory(), effective(address: folder.absoluteString), dav(row()), dav(row()),
      ])
      do {
        _ = try await client(transport).browseFolder(selected, credential: credential) {
          guard await transport.recorded().count < stopAfter else { throw CancellationError() }
        }
        XCTFail("A revoked scene produced a listing")
      } catch { XCTAssertTrue(error is CancellationError) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, stopAfter)
    }
  }

  func testDescendantHandleIsBoundToTheShareAndExactParent() async throws {
    let selected = try await selection()
    let otherShare = try await selection(shareID: "different-grant")
    let child = folder.appendingPathComponent("Child")
    let sibling = folder.appendingPathComponent("Sibling")
    let grandchild = child.appendingPathComponent("Grandchild")
    let rootListing =
      row() + row(href: child.path, id: "child")
      + row(href: sibling.path, id: "sibling")
    let childRow = row(href: child.path, id: "child")
    let transport = SearchFixtureTransport([
      inventory(), effective(address: folder.absoluteString), dav(row()), dav(rootListing),
      inventory(), effective(address: folder.absoluteString), dav(row()), dav(rootListing),
      dav(childRow, url: child),
      dav(childRow + row(href: grandchild.path, id: "grandchild"), url: child),
    ])
    let received = client(transport)
    let root = try await received.browseNavigableFolder(
      selected, credential: credential, requireCurrent: {})
    let childHandle = try XCTUnwrap(root.first { $0.entry.name == "Child" }?.descendant)
    let siblingHandle = try XCTUnwrap(root.first { $0.entry.name == "Sibling" }?.descendant)
    let children = try await received.browseNavigableFolder(
      selected, parent: nil, opening: childHandle, credential: credential, requireCurrent: {})
    XCTAssertEqual(children.map(\.entry.name), ["Grandchild"])
    let grandchildHandle = try XCTUnwrap(children.first?.descendant)
    let wrongSelections: [(ReceivedShare, ReceivedShareDescendant?, ReceivedShareDescendant)] = [
      (otherShare, nil, childHandle),
      (selected, nil, grandchildHandle),
      (selected, siblingHandle, grandchildHandle),
    ]
    for (share, parent, handle) in wrongSelections {
      do {
        _ = try await received.browseNavigableFolder(
          share, parent: parent, opening: handle, credential: credential, requireCurrent: {})
        XCTFail("A handle outside its original share or parent opened")
      } catch { XCTAssertEqual(error as? CloudError, .http(404)) }
    }
    let requests = await transport.recorded()
    XCTAssertEqual(
      requests.map(\.url),
      [shares, graph, folder, folder, shares, graph, folder, folder, child, child])
    XCTAssertEqual(
      requests.suffix(6).map { $0.value(forHTTPHeaderField: "Depth") },
      [nil, nil, "0", "1", "0", "1"])

    let grandchildRow = row(href: grandchild.path, id: "grandchild")
    let reopened = SearchFixtureTransport([
      inventory(), effective(address: folder.absoluteString), dav(row()),
      dav(childRow, url: child), dav(childRow + grandchildRow, url: child),
      dav(grandchildRow, url: grandchild),
      dav(
        grandchildRow + row(href: grandchild.path + "/File.txt", id: "file", isFolder: false),
        url: grandchild),
    ])
    let files = try await client(reopened).browseNavigableFolder(
      selected, parent: childHandle, opening: grandchildHandle,
      credential: credential, requireCurrent: {})
    XCTAssertEqual(files.map(\.entry.name), ["File.txt"])
    XCTAssertNil(files.first?.descendant)
    let reopenedRequests = await reopened.recorded()
    XCTAssertEqual(
      reopenedRequests.map(\.url), [shares, graph, folder, child, child, grandchild, grandchild])

    let encryptedAncestor = SearchFixtureTransport([
      inventory(), effective(address: folder.absoluteString), dav(row()),
      dav(row(href: child.path, id: "child", marker: "opaque"), url: child),
    ])
    do {
      _ = try await client(encryptedAncestor).browseNavigableFolder(
        selected, parent: childHandle, opening: grandchildHandle,
        credential: credential, requireCurrent: {})
      XCTFail("A descendant beneath an encrypted ancestor opened")
    } catch { XCTAssertEqual(error as? CloudError, .vaultUnsupported) }
    let refusedRequests = await encryptedAncestor.recorded()
    XCTAssertEqual(refusedRequests.map(\.url), [shares, graph, folder, child])
  }

  func testDescendantRejectsChangedRootOrReplacedChild() async throws {
    let selected = try await selection()
    let child = folder.appendingPathComponent("Child")
    let childRow = row(href: child.path, id: "child")
    let rootReplies = [inventory(), effective(address: folder.absoluteString), dav(row())]
    let transport = SearchFixtureTransport(rootReplies + [dav(row() + childRow)])
    let rows = try await client(transport).browseNavigableFolder(
      selected, credential: credential, requireCurrent: {})
    let handle = try XCTUnwrap(rows.first?.descendant)

    let relocated = folder.appendingPathComponent("Relocated")
    let rejected: [([HTTPResponse], [URL], CloudError)] = [
      ([response(#"{"value":[]}"#, url: shares)], [shares], .http(404)),
      ([inventory(), effective(actions: "[]")], [shares, graph], .http(403)),
      (
        [inventory(), effective(address: "https://foreign.example.test/dav/spaces/untrusted")],
        [shares, graph], .invalidEndpoint
      ),
      ([inventory(), effective(address: relocated.absoluteString)], [shares, graph], .http(404)),
      (
        rootReplies + [dav(row() + row(href: child.path, id: "replacement"))],
        [shares, graph, folder, folder], .http(404)
      ),
      (
        rootReplies + [dav(row() + row(href: folder.path + "/Moved", id: "child"))],
        [shares, graph, folder, folder], .http(404)
      ),
      (
        rootReplies + [
          dav(row() + childRow), dav(row(href: child.path, id: "replacement"), url: child),
        ],
        [shares, graph, folder, folder, child], .http(404)
      ),
      (
        rootReplies + [
          dav(row() + childRow), dav(childRow, url: child),
          dav(row(href: child.path, id: "replacement"), url: child),
        ],
        [shares, graph, folder, folder, child, child], .http(404)
      ),
    ]
    for (replies, expectedURLs, expectedError) in rejected {
      let changed = SearchFixtureTransport(replies)
      do {
        _ = try await client(changed).browseNavigableFolder(
          selected, parent: nil, opening: handle, credential: credential, requireCurrent: {})
        XCTFail("A stale descendant opened")
      } catch { XCTAssertEqual(error as? CloudError, expectedError) }
      let requests = await changed.recorded()
      XCTAssertEqual(requests.map(\.url), expectedURLs)
    }
  }

  func testDescendantStopsWhenSceneAdmissionIsRevoked() async throws {
    let selected = try await selection()
    let child = folder.appendingPathComponent("Child")
    let childRow = row(href: child.path, id: "child")
    let rootReplies = [
      inventory(), effective(address: folder.absoluteString), dav(row()), dav(row() + childRow),
    ]
    let rows = try await client(SearchFixtureTransport(rootReplies))
      .browseNavigableFolder(selected, credential: credential, requireCurrent: {})
    let handle = try XCTUnwrap(rows.first?.descendant)
    for stopAfter in [4, 5, 6] {
      let transport = SearchFixtureTransport(
        rootReplies + [dav(childRow, url: child), dav(childRow, url: child)])
      do {
        _ = try await client(transport).browseNavigableFolder(
          selected, parent: nil, opening: handle, credential: credential
        ) {
          guard await transport.recorded().count < stopAfter else { throw CancellationError() }
        }
        XCTFail("A revoked scene produced a descendant listing")
      } catch { XCTAssertTrue(error is CancellationError) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, stopAfter)
    }
  }

  private func selection(shareID: String? = nil) async throws -> ReceivedShare {
    let values = try await client(SearchFixtureTransport([inventory(shareID: shareID)]))
      .list(credential: credential)
    return try XCTUnwrap(values.first)
  }

  private func visibilitySelection(
    hidden: Bool, parent: String? = nil
  ) async throws -> ReceivedShare {
    let transport = SearchFixtureTransport([visibilityInventory(hidden: hidden, parent: parent)])
    let values = try await client(transport).list(credential: credential)
    return try XCTUnwrap(values.first)
  }

  private func visibilityInventory(
    hidden: Bool, outerID: String? = nil, parent: String? = nil, remoteID: String? = nil
  ) -> HTTPResponse {
    let row = visibilityRow(hidden: hidden, outerID: outerID, parent: parent, remoteID: remoteID)
    return response("{\"value\":[\(row)]}", url: shares)
  }

  private func visibilityRow(
    hidden: Bool, outerID: String? = nil, parent: String? = nil, remoteID: String? = nil
  ) -> String {
    let id = outerID ?? shareJail + "!storage:team:grant"
    let mountParent = parent ?? "{\"driveId\":\"\(shareJail)\",\"driveType\":\"virtual\"}"
    return """
      {"id":"\(id)","name":"Team Docs","@UI.Hidden":\(hidden),"parentReference":\(mountParent),
        "remoteItem":{"id":"\(remoteID ?? item)","folder":{},
          "parentReference":{"driveId":"\(drive)"}}}
      """
  }

  private func assertVisibilityFailure(
    _ expected: ReceivedShareVisibilityError, selected: ReceivedShare,
    transport: SearchFixtureTransport
  ) async {
    do {
      _ = try await client(transport).setHidden(true, for: selected, credential: credential) {}
      XCTFail("The visibility action unexpectedly succeeded")
    } catch { XCTAssertEqual(error as? ReceivedShareVisibilityError, expected) }
  }

  private func assertFailure(
    _ expected: CloudError, selected: ReceivedShare, transport: SearchFixtureTransport
  ) async {
    do {
      _ = try await client(transport).browseFolder(selected, credential: credential)
      XCTFail("The folder unexpectedly opened")
    } catch {
      XCTAssertEqual(error as? CloudError, expected)
    }
  }

  private func client(_ transport: SearchFixtureTransport) -> ReceivedSharesClient {
    ReceivedSharesClient(account: account, transport: transport)
  }

  private func inventory(remoteID: String? = nil, shareID: String? = nil) -> HTTPResponse {
    response(
      """
      {"value":[{"id":"\(shareID ?? "sharejail$mounts!grant")","name":"Team Docs",
        "remoteItem":{"id":"\(remoteID ?? item)","folder":{},"parentReference":{"driveId":"\(drive)"}}}]}
      """, url: shares)
  }

  private func effective(
    id: String? = nil, parent: String = "storage$team",
    actions: String = #"["libre.graph/driveItem/children/read"]"#, address: String? = nil
  ) -> HTTPResponse {
    let urlProperty = address.map { ",\"webDavUrl\":\"\($0)\"" } ?? ""
    return response(
      """
      {"id":"\(id ?? item)","folder":{},"parentReference":{"driveId":"\(parent)"},
        "@libre.graph.permissions.actions.allowedValues":\(actions)\(urlProperty)}
      """, url: graph)
  }

  private func mount(url: URL? = nil, rootID: String? = nil) -> HTTPResponse {
    response(
      """
      {"value":[{"id":"mount-drive","driveType":"mountpoint","root":{"id":"mount-drive",
        "remoteItem":{"id":"\(item)","folder":{},"rootId":"\(rootID ?? drive)",
          "webDavUrl":"\(folder.absoluteString)"}}}]}
      """, url: url ?? mounts)
  }

  private func dav(_ body: String, url: URL? = nil) -> HTTPResponse {
    response(
      """
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
      \(body)
      </d:multistatus>
      """, url: url ?? folder, status: 207)
  }

  private func row(
    href: String? = nil, id: String? = nil, isFolder: Bool = true, marker: String? = nil,
    omitMarker: Bool = false, etag: String? = nil, mediaType: String = "text/plain",
    length: Int = 12
  ) -> String {
    let path = (href ?? folder.path).replacingOccurrences(of: " ", with: "%20")
    let type = isFolder ? "<d:collection/>" : ""
    let version = etag.map { "<d:getetag>\($0)</d:getetag>" } ?? ""
    let markerValue = marker.map { "<v:integrity-id>\($0)</v:integrity-id>" } ?? ""
    let missingMarker =
      marker == nil && !omitMarker
      ? """
      <d:propstat><d:prop><v:integrity-id/></d:prop>
      <d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>
      """ : ""
    return """
      <d:response><d:href>\(path)</d:href><d:propstat><d:prop>
      <d:resourcetype>\(type)</d:resourcetype><oc:fileid>\(id ?? item)</oc:fileid>
      <d:getcontentlength>\(length)</d:getcontentlength><d:getcontenttype>\(mediaType)</d:getcontenttype>
      \(markerValue)\(version)
      </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
      \(missingMarker)
      </d:response>
      """
  }

  private func response(_ text: String, url: URL, status: Int = 200) -> HTTPResponse {
    HTTPResponse(status: status, body: Data(text.utf8), url: url)
  }
}

extension ReceivedShareFolderTests {
  private var previewID: String { "storage$team!document" }
  private var previewURL: URL { folder.appendingPathComponent("Preview.txt") }
  private var previewGraphURL: URL {
    var parts = URLComponents(url: graph, resolvingAgainstBaseURL: false)!
    parts.percentEncodedPath =
      String(parts.percentEncodedPath.dropLast(item.utf8.count)) + previewID
    return parts.url!
  }

  private func previewReplies(
    tag: String, contentAllowed: Bool = true, fileID: String? = nil
  ) -> [HTTPResponse] {
    let fileRow = row(href: previewURL.path, id: fileID ?? previewID, isFolder: false, etag: tag)
    let action = contentAllowed ? #""libre.graph/driveItem/content/read""# : ""
    return [
      inventory(), effective(address: folder.absoluteString), dav(row()), dav(row() + fileRow),
      response(
        """
        {"id":"\(previewID)","file":{},"parentReference":{"driveId":"storage$team"},
          "@libre.graph.permissions.actions.allowedValues":[\(action)]}
        """, url: previewGraphURL),
    ]
  }

  private func previewHandle(
    _ share: ReceivedShare, tag: String = #""old""#
  ) async throws -> ReceivedShareTextFile? {
    let transport = SearchFixtureTransport(Array(previewReplies(tag: tag).prefix(4)))
    let rows = try await client(transport).browseNavigableFolder(
      share, credential: credential, requireCurrent: {})
    XCTAssertEqual(rows.map(\.entry.name), ["Preview.txt"])
    return rows.first?.textPreview
  }

  private func previewMetadata(
    id: String? = nil, tag: String = #""current""#, status: Int = 200,
    includeLength: Bool = true, url: URL? = nil
  ) -> FileDownloadMetadata {
    var headers = [
      "OC-FileId": id ?? previewID, "ETag": tag,
      "Content-Type": "text/plain; charset=UTF-8",
    ]
    if includeLength { headers["Content-Length"] = "12" }
    return FileDownloadMetadata(url: url ?? previewURL, status: status, headers: headers)
  }

  func testReceivedTextUsesFreshFileVersionAndExactDownloadIdentity() async throws {
    let share = try await selection()
    let issued = try await previewHandle(share)
    let handle = try XCTUnwrap(issued)
    let listing = SearchFixtureTransport(previewReplies(tag: #""current""#))
    let download = ReceivedTextDownloadFixture(metadata: previewMetadata())
    let received = ReceivedSharesClient(
      account: account, transport: listing, downloadTransport: download)
    let text = try await received.previewText(
      handle, in: share, parent: nil, credential: credential, requireCurrent: {})
    XCTAssertEqual(text, "hello world\n")
    let requests = await listing.recorded()
    XCTAssertEqual(requests.map(\.url), [shares, graph, folder, folder, previewGraphURL])
    let sentRequest = await download.request
    let request = try XCTUnwrap(sentRequest)
    XCTAssertEqual(request.url, previewURL)
    XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), #""current""#)
    XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    XCTAssertFalse(request.httpShouldHandleCookies)
  }

  func testReceivedTextDeniesOtherGrantReplacedChildAndChildContentPermission() async throws {
    let share = try await selection()
    let other = try await selection(shareID: "other-grant")
    let issued = try await previewHandle(share)
    let handle = try XCTUnwrap(issued)
    let cases: [(ReceivedShare, [HTTPResponse], Int, CloudError)] = [
      (other, [], 0, .http(404)),
      (
        share, previewReplies(tag: #""current""#, fileID: "storage$team!replacement"), 4, .http(404)
      ),
      (share, previewReplies(tag: #""current""#, contentAllowed: false), 5, .http(403)),
    ]
    for (chosen, replies, requestCount, failure) in cases {
      let listing = SearchFixtureTransport(replies)
      let download = ReceivedTextDownloadFixture(metadata: previewMetadata())
      let received = ReceivedSharesClient(
        account: account, transport: listing, downloadTransport: download)
      do {
        _ = try await received.previewText(
          handle, in: chosen, parent: nil, credential: credential, requireCurrent: {})
        XCTFail("A denied received file returned text")
      } catch { XCTAssertEqual(error as? CloudError, failure) }
      let requests = await listing.recorded()
      let bodyRequest = await download.request
      XCTAssertEqual(requests.count, requestCount)
      XCTAssertNil(bodyRequest)
    }
  }

  func testReceivedTextRejectsUnsupportedVersionOrReadResponse() async throws {
    let share = try await selection()
    let weak = try await previewHandle(share, tag: #"W/"old""#)
    XCTAssertNil(weak)
    let issued = try await previewHandle(share)
    let handle = try XCTUnwrap(issued)
    let cases = [
      (previewMetadata(id: "document"), Data("hello world\n".utf8), false),
      (previewMetadata(id: "storage$team!replacement"), Data("hello world\n".utf8), false),
      (previewMetadata(tag: #""newer""#), Data("hello world\n".utf8), false),
      (previewMetadata(status: 403), Data("hello world\n".utf8), false),
      (previewMetadata(includeLength: false), Data("hello world\n".utf8), false),
      (previewMetadata(url: folder.appendingPathComponent("Other.txt")), Data(), false),
      (previewMetadata(), Data("short".utf8), true),
      (previewMetadata(), Data("too many bytes".utf8), true),
      (previewMetadata(), Data(repeating: 0xFF, count: 12), true),
    ]
    for (metadata, bytes, reachedBody) in cases {
      let listing = SearchFixtureTransport(previewReplies(tag: #""current""#))
      let download = ReceivedTextDownloadFixture(metadata: metadata, bytes: bytes)
      let received = ReceivedSharesClient(
        account: account, transport: listing, downloadTransport: download)
      do {
        _ = try await received.previewText(
          handle, in: share, parent: nil, credential: credential, requireCurrent: {})
        XCTFail("An invalid received file response returned text")
      } catch { XCTAssertTrue(error is FileDownloadError || error is CloudError) }
      let delivered = await download.reachedBody
      XCTAssertEqual(delivered, reachedBody)
    }
  }

  func testNestedReceivedTextRequiresExactIssuedParentAndFreshAncestry() async throws {
    let share = try await selection()
    let nested = folder.appendingPathComponent("Nested")
    let nestedFile = nested.appendingPathComponent("Preview.txt")
    let nestedID = "storage$team!nested"
    let nestedRow = row(href: nested.path, id: nestedID)
    let folderReplies = [
      inventory(), effective(address: folder.absoluteString), dav(row()), dav(row() + nestedRow),
    ]
    let root = try await client(SearchFixtureTransport(folderReplies))
      .browseNavigableFolder(share, credential: credential, requireCurrent: {})
    let parent = try XCTUnwrap(root.first?.descendant)
    let textRow = row(href: nestedFile.path, id: previewID, isFolder: false, etag: #""current""#)
    let nestedReplies =
      folderReplies + [
        dav(nestedRow, url: nested), dav(nestedRow + textRow, url: nested),
      ]
    let nestedRows = try await client(SearchFixtureTransport(nestedReplies)).browseNavigableFolder(
      share, parent: nil, opening: parent, credential: credential, requireCurrent: {})
    let file = try XCTUnwrap(nestedRows.first?.textPreview)
    let graphProof = try XCTUnwrap(previewReplies(tag: #""current""#).last)
    let listing = SearchFixtureTransport(nestedReplies + [graphProof])
    let body = ReceivedTextDownloadFixture(metadata: previewMetadata(url: nestedFile))
    let received = ReceivedSharesClient(
      account: account, transport: listing, downloadTransport: body)
    do {
      _ = try await received.previewText(
        file, in: share, parent: nil, credential: credential, requireCurrent: {})
      XCTFail("An issued nested file opened from the share root")
    } catch { XCTAssertEqual(error as? CloudError, .http(404)) }
    let beforeOpen = await listing.recorded()
    XCTAssertTrue(beforeOpen.isEmpty)
    let text = try await received.previewText(
      file, in: share, parent: parent, credential: credential, requireCurrent: {})
    XCTAssertEqual(text, "hello world\n")
    let requests = await listing.recorded()
    XCTAssertEqual(
      requests.map(\.url), [shares, graph, folder, folder, nested, nested, previewGraphURL])
  }

  func testReceivedTextCannotPublishAfterSceneWithdrawal() async throws {
    let share = try await selection()
    let issued = try await previewHandle(share)
    let handle = try XCTUnwrap(issued)
    let listing = SearchFixtureTransport(previewReplies(tag: #""current""#))
    let download = ReceivedTextDownloadFixture(metadata: previewMetadata())
    let received = ReceivedSharesClient(
      account: account, transport: listing, downloadTransport: download)
    do {
      _ = try await received.previewText(
        handle, in: share, parent: nil, credential: credential
      ) {
        guard !(await download.finishedBody) else { throw CancellationError() }
      }
      XCTFail("A withdrawn scene received text")
    } catch { XCTAssertTrue(error is CancellationError) }
  }
}

extension ReceivedShareFolderTests {
  private var imageID: String { "storage$team!photo" }
  private var imageURL: URL { folder.appendingPathComponent("Photo.jpg") }
  private var imageGraphURL: URL {
    var parts = URLComponents(url: graph, resolvingAgainstBaseURL: false)!
    parts.percentEncodedPath =
      String(parts.percentEncodedPath.dropLast(item.utf8.count)) + imageID
    return parts.url!
  }

  private func imageReplies(
    tag: String = #""old""#, contentAllowed: Bool = true,
    fileID: String? = nil, mediaType: String = "image/jpeg"
  ) -> [HTTPResponse] {
    let fileRow = row(
      href: imageURL.path, id: fileID ?? imageID, isFolder: false, etag: tag,
      mediaType: mediaType, length: 8)
    let action = contentAllowed ? #""libre.graph/driveItem/content/read""# : ""
    return [
      inventory(), effective(address: folder.absoluteString), dav(row()), dav(row() + fileRow),
      response(
        """
        {"id":"\(imageID)","file":{},"parentReference":{"driveId":"storage$team"},
          "@libre.graph.permissions.actions.allowedValues":[\(action)]}
        """, url: imageGraphURL),
    ]
  }

  private func imageHandle(
    _ share: ReceivedShare, tag: String = #""old""#, mediaType: String = "image/jpeg"
  ) async throws -> ReceivedShareImageFile? {
    let transport = SearchFixtureTransport(
      Array(imageReplies(tag: tag, mediaType: mediaType).prefix(4)))
    let rows = try await client(transport).browseNavigableFolder(
      share, credential: credential, requireCurrent: {})
    return rows.first?.imagePreview
  }

  private func imageMetadata(
    id: String? = nil, tag: String = #""current""#, status: Int = 200,
    includeLength: Bool = true, url: URL? = nil, mediaType: String = "image/jpeg"
  ) -> FileDownloadMetadata {
    var headers = ["OC-FileId": id ?? imageID, "ETag": tag, "Content-Type": mediaType]
    if includeLength { headers["Content-Length"] = "8" }
    return FileDownloadMetadata(url: url ?? imageURL, status: status, headers: headers)
  }

  func testReceivedImageUsesFreshIdentityPermissionVersionAndBoundedMemoryRead() async throws {
    let share = try await selection()
    let issued = try await imageHandle(share)
    let handle = try XCTUnwrap(issued)
    let listing = SearchFixtureTransport(imageReplies(tag: #""current""#))
    let download = ReceivedImageDownloadFixture(metadata: imageMetadata())
    let received = ReceivedSharesClient(
      account: account, transport: listing, downloadTransport: download)
    let bytes = try await received.previewImage(
      handle, in: share, parent: nil, credential: credential, requireCurrent: {})
    XCTAssertEqual(bytes, Data([0xff, 0xd8, 1, 2, 3, 4, 0xff, 0xd9]))
    let requests = await listing.recorded()
    XCTAssertEqual(requests.map(\.url), [shares, graph, folder, folder, imageGraphURL])
    let sentRequest = await download.request
    let request = try XCTUnwrap(sentRequest)
    XCTAssertEqual(request.url, imageURL)
    XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), #""current""#)
    XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "image/jpeg, image/png")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    XCTAssertFalse(request.httpShouldHandleCookies)
  }

  func testReceivedImageRejectsOtherGrantReplacedChildAndMissingContentPermission() async throws {
    let share = try await selection()
    let other = try await selection(shareID: "other-grant")
    let issued = try await imageHandle(share)
    let handle = try XCTUnwrap(issued)
    for (chosen, replies, count, expected) in [
      (other, [HTTPResponse](), 0, CloudError.http(404)),
      (share, imageReplies(tag: #""current""#, fileID: "storage$team!replacement"), 4, .http(404)),
      (share, imageReplies(tag: #""current""#, contentAllowed: false), 5, .http(403)),
    ] {
      let listing = SearchFixtureTransport(replies)
      let download = ReceivedImageDownloadFixture(metadata: imageMetadata())
      do {
        _ = try await ReceivedSharesClient(
          account: account, transport: listing, downloadTransport: download
        ).previewImage(handle, in: chosen, parent: nil, credential: credential, requireCurrent: {})
        XCTFail("A denied received image returned bytes")
      } catch { XCTAssertEqual(error as? CloudError, expected) }
      let recorded = await listing.recorded()
      let bodyRequest = await download.request
      XCTAssertEqual(recorded.count, count)
      XCTAssertNil(bodyRequest)
    }
  }

  func testReceivedImageRequiresFreshStrongVersionExactResponseAndCompleteBody() async throws {
    let share = try await selection()
    let weak = try await imageHandle(share, tag: #"W/"old""#)
    let heic = try await imageHandle(share, mediaType: "image/heic")
    XCTAssertNil(weak)
    XCTAssertNil(heic)
    let issued = try await imageHandle(share)
    let handle = try XCTUnwrap(issued)
    for (metadata, bytes, reachesBody) in [
      (imageMetadata(id: "storage$team!replacement"), Data("12345678".utf8), false),
      (imageMetadata(tag: #""new""#), Data("12345678".utf8), false),
      (imageMetadata(includeLength: false), Data("12345678".utf8), false),
      (imageMetadata(mediaType: "image/png"), Data("12345678".utf8), false),
      (imageMetadata(), Data("12345678".utf8), true),
      (imageMetadata(), Data("short".utf8), true),
      (imageMetadata(), Data("123456789".utf8), true),
    ] {
      let listing = SearchFixtureTransport(imageReplies(tag: #""current""#))
      let download = ReceivedImageDownloadFixture(metadata: metadata, bytes: bytes)
      do {
        _ = try await ReceivedSharesClient(
          account: account, transport: listing, downloadTransport: download
        ).previewImage(handle, in: share, parent: nil, credential: credential, requireCurrent: {})
        XCTFail("An invalid received image response returned bytes")
      } catch { XCTAssertTrue(error is FileDownloadError || error is CloudError) }
      let didReachBody = await download.reachedBody
      XCTAssertEqual(didReachBody, reachesBody)
    }
  }
}

extension ReceivedShareFolderTests {
  private var uploadActions: String {
    #"["libre.graph/driveItem/children/read","libre.graph/driveItem/upload/create"]"#
  }

  private func transferFolderReplies(actions: String? = nil, extra: String = "") -> [HTTPResponse] {
    [
      inventory(), effective(actions: actions ?? uploadActions, address: folder.absoluteString),
      dav(row()), dav(row() + extra),
    ]
  }

  private func uploadHandle(for share: ReceivedShare) async throws -> ReceivedShareUploadFolder {
    let result = try await client(SearchFixtureTransport(transferFolderReplies()))
      .browseFolderActions(share, parent: nil, opening: nil, credential: credential)
    return try XCTUnwrap(result.uploadFolder)
  }

  func testFolderActionsOnlyAdvertiseAnExplicitUploadGrant() async throws {
    let share = try await selection()
    for actions in [
      #"["libre.graph/driveItem/children/read"]"#,
      #"["libre.graph/driveItem/children/read","libre.graph/driveItem/children/create"]"#,
      uploadActions,
    ] {
      let result = try await client(SearchFixtureTransport(transferFolderReplies(actions: actions)))
        .browseFolderActions(share, parent: nil, opening: nil, credential: credential)
      XCTAssertEqual(result.uploadFolder != nil, actions == uploadActions)
    }
    let restricted = try await client(SearchFixtureTransport(transferFolderReplies()))
      .browseFolderActions(
        share, parent: nil, opening: nil, includeUpload: false, credential: credential)
    XCTAssertNil(restricted.uploadFolder)
  }

  func testChildFolderRequiresItsOwnEffectiveUploadGrant() async throws {
    let share = try await selection()
    let child = folder.appendingPathComponent("Nested")
    let childID = "storage$team!nested"
    let childRow = row(href: child.path, id: childID)
    var childEndpoint = try XCTUnwrap(URLComponents(url: graph, resolvingAgainstBaseURL: false))
    childEndpoint.percentEncodedPath =
      String(childEndpoint.percentEncodedPath.dropLast(item.utf8.count)) + childID
    let childGraph = try XCTUnwrap(childEndpoint.url)
    let root = transferFolderReplies(extra: childRow)
    let rows = try await client(SearchFixtureTransport(root))
      .browseNavigableFolder(share, credential: credential, requireCurrent: {})
    let childHandle = try XCTUnwrap(rows.first?.descendant)
    for route in [child.absoluteString, folder.absoluteString] {
      let writable = response(
        """
        {"id":"\(childID)","folder":{},"parentReference":{"driveId":"\(drive)"},
          "webDavUrl":"\(route)","@libre.graph.permissions.actions.allowedValues":\(uploadActions)}
        """, url: childGraph)
      let listing = try await client(
        SearchFixtureTransport(
          root + [dav(childRow, url: child), dav(childRow, url: child), writable])
      )
      .browseFolderActions(share, parent: nil, opening: childHandle, credential: credential)
      XCTAssertEqual(listing.uploadFolder != nil, route == child.absoluteString)
    }
  }

  func testReceivedUploadUsesOneConditionalPutAndRequiresVerifiedReadback() async throws {
    let share = try await selection()
    let handle = try await uploadHandle(for: share)
    let nonce = UUID()
    let name = try ReceivedSharesClient.uploadCopyName(from: "Plan.txt", nonce: nonce)
    let target = folder.appendingPathComponent(name)
    let added = row(href: target.path, id: "storage$team!new", isFolder: false, etag: #""new""#)
    let preflight =
      transferFolderReplies() + [response("", url: target, status: 404)]
      + transferFolderReplies()
    for extra in [added, ""] {
      let fixture = ReceivedUploadFixture(
        preflight + transferFolderReplies(extra: extra),
        receipt: FileUploadResponse(url: target, status: 201, receivedBytes: 0, etag: #""new""#))
      do {
        try await attemptUpload(share, folder: handle, nonce: nonce, using: fixture)
        XCTAssertEqual(extra, added)
      } catch {
        XCTAssertTrue(extra.isEmpty)
        XCTAssertEqual(error as? ReceivedShareTransferError, .uploadUncertain)
      }
      let puts = await fixture.puts
      XCTAssertEqual(puts.count, 1)
      XCTAssertEqual(puts.first?.url, target)
      XCTAssertEqual(puts.first?.value(forHTTPHeaderField: "If-None-Match"), "*")
      XCTAssertNil(puts.first?.value(forHTTPHeaderField: "If-Match"))
      XCTAssertEqual(puts.first?.httpShouldHandleCookies, false)
    }
  }

  func testRevocationAfterSelectionOrHeadNeverSendsUpload() async throws {
    let share = try await selection()
    let handle = try await uploadHandle(for: share)
    let nonce = UUID()
    let name = try ReceivedSharesClient.uploadCopyName(from: "Plan.txt", nonce: nonce)
    let target = folder.appendingPathComponent(name)
    let denied = transferFolderReplies(actions: #"["libre.graph/driveItem/children/read"]"#)
    for prefix in [[], transferFolderReplies() + [response("", url: target, status: 404)]] {
      let fixture = ReceivedUploadFixture(prefix + denied)
      do {
        try await attemptUpload(share, folder: handle, nonce: nonce, using: fixture)
        XCTFail("Stale upload permission reached PUT")
      } catch { XCTAssertEqual(error as? ReceivedShareTransferError, .permissionDenied) }
      let puts = await fixture.puts
      XCTAssertTrue(puts.isEmpty)
    }
  }

  func testExistingDestinationAndLostReplyNeverTriggerASecondPut() async throws {
    let share = try await selection()
    let handle = try await uploadHandle(for: share)
    let nonce = UUID()
    let name = try ReceivedSharesClient.uploadCopyName(from: "Plan.txt", nonce: nonce)
    let target = folder.appendingPathComponent(name)
    for status in [200, 404] {
      let fixture = ReceivedUploadFixture(
        transferFolderReplies() + [response("", url: target, status: status)]
          + (status == 404 ? transferFolderReplies() : []))
      do {
        try await attemptUpload(share, folder: handle, nonce: nonce, using: fixture)
        XCTFail("Expected collision or lost response")
      } catch {
        if status == 404 {
          XCTAssertEqual(error as? ReceivedShareTransferError, .uploadUncertain)
        } else {
          XCTAssertEqual(error as? FileUploadError, .destinationOccupied)
        }
      }
      let puts = await fixture.puts
      XCTAssertEqual(puts.count, status == 404 ? 1 : 0)
    }
  }

  func testFileCopyChecksSameVersionAndCurrentGrantAroundBody() async throws {
    let share = try await selection()
    let replies = previewReplies(tag: #""current""#)
    let listing = try await client(SearchFixtureTransport(Array(replies.prefix(4))))
      .browseFolderActions(share, parent: nil, opening: nil, credential: credential)
    let file = try XCTUnwrap(listing.rows.first?.transferableFile)
    for revoked in [false, true] {
      let download = ReceivedTextDownloadFixture(metadata: previewMetadata())
      let transport = SearchFixtureTransport(
        replies
          + previewReplies(
            tag: #""current""#, contentAllowed: !revoked))
      let received = ReceivedSharesClient(
        account: account, transport: transport, downloadTransport: download,
        disallowsCellular: true)
      do {
        let result = try await received.readFileCopy(file, in: share, credential: credential) {}
        XCTAssertFalse(revoked)
        XCTAssertEqual(result, Data("hello world\n".utf8))
      } catch {
        XCTAssertTrue(revoked)
        XCTAssertEqual(error as? CloudError, .http(403))
      }
      let requests = await transport.recorded()
      XCTAssertEqual(
        requests.map(\.url),
        [shares, graph, folder, folder, previewGraphURL] + [
          shares, graph, folder, folder, previewGraphURL,
        ])
      let downloaded = await download.finishedBody
      XCTAssertTrue(downloaded)
      XCTAssertTrue(requests.allSatisfy { !$0.allowsCellularAccess })
      let bodyRequest = await download.request
      XCTAssertEqual(bodyRequest?.allowsCellularAccess, false)
    }
  }

  func testFileCopyRefusesVersionReplacementAndCrossGrantBeforeRequestingBytes() async throws {
    let share = try await selection()
    let other = try await selection(shareID: "sharejail$mounts!different")
    let listing = try await client(
      SearchFixtureTransport(Array(previewReplies(tag: #""old""#).prefix(4)))
    )
    .browseFolderActions(share, parent: nil, opening: nil, credential: credential)
    let file = try XCTUnwrap(listing.rows.first?.transferableFile)
    for selected in [share, other] {
      let metadata = SearchFixtureTransport(previewReplies(tag: #""current""#))
      let download = ReceivedTextDownloadFixture(metadata: previewMetadata())
      do {
        _ = try await ReceivedSharesClient(
          account: account, transport: metadata, downloadTransport: download
        )
        .readFileCopy(file, in: selected, credential: credential) {}
        XCTFail("The selection no longer identifies the same granted file version")
      } catch { XCTAssertEqual(error as? ReceivedShareTransferError, .changed) }
      let bodyRequest = await download.request
      XCTAssertNil(bodyRequest)
    }
  }

  private func attemptUpload(
    _ share: ReceivedShare, folder: ReceivedShareUploadFolder, nonce: UUID,
    using fixture: ReceivedUploadFixture
  ) async throws {
    let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let payload = Data("hello world\n".utf8)
    try payload.write(to: source)
    defer { try? FileManager.default.removeItem(at: source) }
    try await ReceivedSharesClient(account: account, transport: fixture).uploadCopy(
      from: source, filename: "Plan.txt", nonce: nonce, length: Int64(payload.count), to: folder,
      in: share, credential: credential, verifySource: {}, requireCurrent: {})
  }
}

private actor ReceivedUploadFixture: HTTPTransport, FileUploadTransport {
  private var responses: [HTTPResponse]
  private let receipt: FileUploadResponse?
  private(set) var puts: [URLRequest] = []

  init(_ responses: [HTTPResponse], receipt: FileUploadResponse? = nil) {
    self.responses = responses
    self.receipt = receipt
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    guard !responses.isEmpty else { throw CloudError.network }
    return responses.removeFirst()
  }

  func upload(_ request: URLRequest, from source: URL, maximumResponseBytes: Int) throws
    -> FileUploadResponse
  {
    puts.append(request)
    guard let receipt else { throw CloudError.network }
    return receipt
  }
}

private actor ReceivedImageDownloadFixture: FileDownloadTransport {
  let metadata: FileDownloadMetadata
  let bytes: Data
  private(set) var request: URLRequest?
  private(set) var reachedBody = false

  init(
    metadata: FileDownloadMetadata,
    bytes: Data = Data([0xff, 0xd8, 1, 2, 3, 4, 0xff, 0xd9])
  ) {
    self.metadata = metadata
    self.bytes = bytes
  }

  func receive(
    _ request: URLRequest, validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    self.request = request
    try await validate(metadata)
    reachedBody = true
    try await consume(bytes)
  }
}

private actor ReceivedTextDownloadFixture: FileDownloadTransport {
  let metadata: FileDownloadMetadata
  let bytes: Data
  private(set) var request: URLRequest?
  private(set) var reachedBody = false
  private(set) var finishedBody = false

  init(metadata: FileDownloadMetadata, bytes: Data = Data("hello world\n".utf8)) {
    self.metadata = metadata
    self.bytes = bytes
  }

  func receive(
    _ request: URLRequest, validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    self.request = request
    try await validate(metadata)
    reachedBody = true
    try await consume(bytes)
    finishedBody = true
  }
}
