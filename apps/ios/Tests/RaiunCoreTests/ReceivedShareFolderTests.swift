import Foundation
import XCTest

@testable import RaiunCore

final class ReceivedShareFolderTests: XCTestCase {
  private let account = SearchFixtures.account
  private let credential = SearchFixtures.credential
  private let drive = "storage$team!team"
  private let item = "storage$team!folder"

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
    omitMarker: Bool = false
  ) -> String {
    let path = (href ?? folder.path).replacingOccurrences(of: " ", with: "%20")
    let type = isFolder ? "<d:collection/>" : ""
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
      <d:getcontentlength>12</d:getcontentlength><d:getcontenttype>text/plain</d:getcontenttype>
      \(markerValue)
      </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
      \(missingMarker)
      </d:response>
      """
  }

  private func response(_ text: String, url: URL, status: Int = 200) -> HTTPResponse {
    HTTPResponse(status: status, body: Data(text.utf8), url: url)
  }
}
