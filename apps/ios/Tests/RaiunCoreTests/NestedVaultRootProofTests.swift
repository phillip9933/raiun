import Foundation
import XCTest

@testable import RaiunCore

final class NestedVaultRootProofTests: XCTestCase {
  private let account = SearchFixtures.account
  private let space = SearchFixtures.space
  private var archive: URL { space.davRoot.appendingPathComponent("Archive") }
  private var parent: URL { archive.appendingPathComponent("2026") }
  private var target: URL { parent.appendingPathComponent("Private.vault") }

  func testDedicatedInventoryExposesOnlyFolderVaultsWithoutChangingOrdinaryListing() async throws {
    let tokenFolder = parent.appendingPathComponent("Other")
    let ordinary = parent.appendingPathComponent("Documents")
    let listing = SearchFixtures.report([
      SearchFixtures.row(parent.absoluteString, id: "selected-parent", folder: true),
      SearchFixtures.row(target.absoluteString, id: "suffix", folder: true),
      SearchFixtures.row(
        tokenFolder.absoluteString, id: "token", folder: true, integrity: "opaque"),
      SearchFixtures.row(ordinary.absoluteString, id: "ordinary", folder: true),
    ])
    let transport = SearchFixtureTransport(ordinaryAncestry() + [listing, listing])
    let client = OpenCloudClient(account: account, transport: transport)
    let vaults = try await client.encryptedFolders(
      at: parent, parentID: "selected-parent", in: space, credential: SearchFixtures.credential)
    let ordinaryChildren = try await client.children(
      in: space, folder: parent, credential: SearchFixtures.credential)
    XCTAssertEqual(vaults.map(\.targetID), ["suffix", "token"])
    XCTAssertEqual(ordinaryChildren.map(\.id), ["ordinary"])
  }

  func testNestedDirectoryMintsHandlesOnlyInsideTheSelectedVault() async throws {
    let plain = parent.appendingPathComponent("Other")
    let encoded = target.appendingPathComponent("0123AB")
    let extra = "<d:getcontentlength>49</d:getcontentlength><d:getetag>&quot;v1&quot;</d:getetag>"
    let transport = SearchFixtureTransport(
      ordinaryAncestry() + [
        proof(at: target),
        SearchFixtures.report([
          SearchFixtures.row(target.absoluteString, id: "selected-vault", folder: true),
          SearchFixtures.row(encoded.absoluteString, id: "encoded-file", extra: extra),
        ]),
        SearchFixtures.report([
          SearchFixtures.row(target.absoluteString, id: "selected-vault", folder: true),
          SearchFixtures.row(plain.absoluteString, id: "outside", folder: true),
        ]),
      ])
    let proof = try await fetch(selection(), account: account, transport: transport)
    let root = EncryptedDirectory(root: proof)
    let reader = EncryptedSpaceDirectoryClient(account: account, transport: transport)
    let entries = try await reader.children(
      of: root, credential: SearchFixtures.credential, sessionEpoch: UUID(), requireSession: {})
    XCTAssertEqual(entries.count, 1)
    XCTAssertNotNil(entries.first?.file)
    do {
      _ = try await reader.children(
        of: root, credential: SearchFixtures.credential, sessionEpoch: UUID(), requireSession: {})
      XCTFail("An ordinary sibling escaped the selected vault boundary")
    } catch {
      XCTAssertEqual(error as? CloudError, .invalidEndpoint)
    }
  }

  func testExactNestedCollectionReturnsOnlyOpaqueProof() async throws {
    for url in [target, parent.appendingPathComponent("Token marked")] {
      let transport = SearchFixtureTransport(
        ordinaryAncestry() + [proof(at: url, href: url.absoluteString + "/")])
      let proofClient = EncryptedFolderRootProofClient(account: account, transport: transport)
      let result = try await proofClient.fetch(
        for: selection(target: url), credential: SearchFixtures.credential)
      XCTAssertEqual(result.locator.target, url)
      XCTAssertEqual(result.opaqueProof, Data(EncryptedSpaceFixtures.token.utf8))

      let requests = await transport.recorded()
      XCTAssertEqual(
        requests.map(\.httpMethod), ["GET", "PROPFIND", "PROPFIND", "PROPFIND", "PROPFIND"])
      XCTAssertEqual(Array(requests.dropFirst().map(\.url)), [space.davRoot, archive, parent, url])
      XCTAssertTrue(
        requests.dropFirst().allSatisfy { $0.value(forHTTPHeaderField: "Depth") == "0" })
      let bounds = await transport.recordedBounds()
      XCTAssertEqual(bounds.last, 64 * 1_024)
    }
  }

  func testWrongAccountAndNonChildPathStopBeforeRequests() async throws {
    let transport = SearchFixtureTransport([])
    let candidates = [
      selection(accountID: "other-account"),
      selection(target: archive.appendingPathComponent("Sibling.vault")),
      selection(target: target.appendingPathComponent("Descendant.vault")),
      selection(target: URL(string: "https://other.example.test" + target.path)!),
    ]
    for candidate in candidates {
      do {
        _ = try await fetch(candidate, account: account, transport: transport)
        XCTFail("A selection outside the account or direct parent was admitted")
      } catch {
        XCTAssertTrue(error is EncryptedSpaceProofError || error is CloudError)
      }
    }
    let requests = await transport.recorded()
    XCTAssertTrue(requests.isEmpty)
  }

  func testChangedGraphRootOrEncryptedAncestorStopsBeforeTarget() async throws {
    let staleSpace = CloudSpace(
      id: space.id, name: space.name, davRoot: space.davRoot, rootItemID: "replaced-root")
    let encryptedAlias = EncryptedSpaceFixtures.drive(id: "different-drive", url: space.davRoot)
    let ordinaryDrive = EncryptedSpaceFixtures.drive(
      id: space.id, rootID: space.rootItemID, url: space.davRoot, encrypted: false)
    let ambiguousGraph = try EncryptedSpaceFixtures.page([ordinaryDrive, encryptedAlias])
    let scenarios: [([HTTPResponse], Int)] = [
      ([SearchFixtures.spaces([staleSpace])], 1),
      ([ambiguousGraph], 1),
      (Array(ordinaryAncestry().prefix(2)) + [folder(archive, id: "archive", marker: "opaque")], 3),
      (Array(ordinaryAncestry().prefix(3)) + [folder(parent, id: "replaced-parent")], 4),
    ]
    for (responses, expectedCount) in scenarios {
      let transport = SearchFixtureTransport(responses)
      do {
        _ = try await fetch(selection(), account: account, transport: transport)
        XCTFail("A stale Space, encrypted ancestor or replaced parent was admitted")
      } catch {
        XCTAssertTrue(error is EncryptedSpaceProofError || error is CloudError)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, expectedCount)
      XCTAssertFalse(requests.contains { $0.url == target })
    }
  }

  func testUnavailableOrMisboundProofNeverFallsBackToDescendants() async throws {
    let wrongHref = archive.appendingPathComponent("Private.vault")
    let descendant = target.appendingPathComponent("opaque-child")
    let extraResponse = SearchFixtures.row(descendant.absoluteString, id: "opaque-child")
    let withDescendant =
      EncryptedSpaceFixtures
      .xml(href: target.absoluteString, id: "selected-vault")
      .replacingOccurrences(of: "</d:multistatus>", with: extraResponse + "</d:multistatus>")
    let invalid = [
      proof(at: target, id: "replaced-vault"),
      proof(at: target, href: wrongHref.absoluteString),
      proof(at: target, token: "not-base64"),
      proof(at: target, xml: withDescendant),
      proof(at: target, url: wrongHref),
      HTTPResponse(status: 207, body: folder(target, id: "selected-vault").body, url: target),
    ]
    for response in invalid {
      let transport = SearchFixtureTransport(ordinaryAncestry() + [response])
      do {
        _ = try await fetch(selection(), account: account, transport: transport)
        XCTFail("Unavailable or misbound proof was admitted")
      } catch {
        XCTAssertTrue(error is EncryptedSpaceProofError || error is CloudError)
      }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.count, 5)
      XCTAssertEqual(requests.last?.url, target)
      XCTAssertTrue(
        requests.dropFirst().allSatisfy { $0.value(forHTTPHeaderField: "Depth") == "0" })
    }

    // A child with an alias-shaped name and ID still requires an exact child ID.
    let aliasTarget = parent.appendingPathComponent("storage$child")
    let aliasTransport = SearchFixtureTransport(
      ordinaryAncestry() + [proof(at: aliasTarget, id: "storage$child!child")])
    do {
      _ = try await fetch(
        selection(target: aliasTarget, targetID: "storage$child"),
        account: account, transport: aliasTransport)
      XCTFail("A Graph Space root alias was accepted for a nested child")
    } catch {
      XCTAssertEqual(error as? CloudError, .invalidResponse)
    }
    let aliasRequests = await aliasTransport.recorded()
    XCTAssertEqual(aliasRequests.count, 5)
    XCTAssertEqual(aliasRequests.last?.url, aliasTarget)
  }

  func testOrdinaryAncestryUsesOnlyTheExactGraphRootAlias() async throws {
    let graphID = "storage$space"
    let root = account.server.appendingPathComponent("dav/spaces/" + graphID)
    let graph = CloudSpace(id: graphID, name: space.name, davRoot: root, rootItemID: graphID)
    let directChild = root.appendingPathComponent("Private.vault")
    let selected = EncryptedFolderLocator(
      accountID: account.id, server: account.server, space: graph, parent: root,
      parentID: graphID, target: directChild, targetID: "selected-vault")

    let valid = SearchFixtureTransport([
      SearchFixtures.spaces([graph]), folder(root, id: "storage$space!space"),
      proof(at: directChild),
    ])
    let verified = try await fetch(selected, account: account, transport: valid)
    XCTAssertEqual(verified.opaqueProof, Data(EncryptedSpaceFixtures.token.utf8))
    let validRequests = await valid.recorded()
    XCTAssertEqual(validRequests.count, 3)
    XCTAssertEqual(validRequests.last?.url, directChild)

    let invalid = SearchFixtureTransport([
      SearchFixtures.spaces([graph]), folder(root, id: "storage$space!other-space"),
    ])
    do {
      _ = try await fetch(selected, account: account, transport: invalid)
      XCTFail("An unrecognized root ID reached the nested folder")
    } catch {
      XCTAssertEqual(error as? CloudError, .invalidResponse)
    }
    let invalidRequests = await invalid.recorded()
    XCTAssertEqual(invalidRequests.count, 2)
    XCTAssertEqual(invalidRequests.last?.url, root)
  }

  func testCancellationDuringProofLeavesNoTokenOrFollowUpRequest() async throws {
    let transport = SearchFixtureTransport(
      ordinaryAncestry() + [proof(at: target)], cancelAtRequest: 5)
    let selected = selection()
    let fixtureAccount = account
    let task = Task {
      try await EncryptedFolderRootProofClient(account: fixtureAccount, transport: transport)
        .fetch(for: selected, credential: SearchFixtures.credential)
    }
    do {
      _ = try await task.value
      XCTFail("Cancelled proof was published")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.count, 5)
    XCTAssertEqual(requests.last?.url, target)
  }

  private func fetch(
    _ locator: EncryptedFolderLocator, account: CloudAccount, transport: SearchFixtureTransport
  ) async throws -> EncryptedFolderRootProof {
    try await EncryptedFolderRootProofClient(account: account, transport: transport)
      .fetch(for: locator, credential: SearchFixtures.credential)
  }

  private func selection(
    accountID: String = SearchFixtures.account.id, target candidate: URL? = nil,
    targetID: String = "selected-vault"
  ) -> EncryptedFolderLocator {
    EncryptedFolderLocator(
      accountID: accountID, server: account.server, space: space, parent: parent,
      parentID: "selected-parent", target: candidate ?? target, targetID: targetID)
  }

  private func ordinaryAncestry() -> [HTTPResponse] {
    [
      SearchFixtures.spaces(), folder(space.davRoot, id: space.rootItemID),
      folder(archive, id: "archive"), folder(parent, id: "selected-parent"),
    ]
  }

  private func folder(_ url: URL, id: String, marker: String = "") -> HTTPResponse {
    let row = """
      <d:response><d:href>\(FileVersionsFixtures.escape(url.absoluteString))</d:href>
      <d:propstat><d:prop><oc:fileid>\(id)</oc:fileid><d:resourcetype><d:collection/></d:resourcetype>
      \(marker.isEmpty ? "" : "<v:integrity-id>\(marker)</v:integrity-id>")</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
      <d:propstat><d:prop><d:getcontenttype/>\(marker.isEmpty ? "<v:integrity-id/>" : "")</d:prop>
      <d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>
      """
    return SearchFixtures.report([row])
  }

  private func proof(
    at target: URL, href: String? = nil, id: String = "selected-vault",
    token: String = EncryptedSpaceFixtures.token, xml: String? = nil, url: URL? = nil
  ) -> HTTPResponse {
    let body =
      xml
      ?? EncryptedSpaceFixtures.xml(
        href: href ?? target.absoluteString, id: id, proof: token)
    return HTTPResponse(status: 207, body: Data(body.utf8), url: url ?? target)
  }
}
