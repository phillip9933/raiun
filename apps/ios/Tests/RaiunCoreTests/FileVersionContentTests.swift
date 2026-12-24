import Foundation
import XCTest

@testable import RaiunCore

private actor RevisionHeadTransport: FileDownloadTransport {
  enum Step: Sendable {
    case metadata(FileDownloadMetadata)
    case body, cancelTask, cancelledURL
    case ignoredInvalidMetadata(FileDownloadMetadata)
  }
  private let steps: [Step]
  private var requests: [URLRequest] = []

  init(_ steps: [Step]) { self.steps = steps }

  func receive(
    _ request: URLRequest,
    validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    requests.append(request)
    for step in steps {
      switch step {
      case .metadata(let response): try await validate(response)
      case .body: try await consume(Data([0x61]))
      case .cancelTask: withUnsafeCurrentTask { $0?.cancel() }
      case .cancelledURL: throw URLError(.cancelled)
      case .ignoredInvalidMetadata(let response):
        do {
          try await validate(response)
        } catch {
          // Deliberately ignores a validation refusal.
        }
      }
    }
  }

  func recorded() -> [URLRequest] { requests }
}

final class FileVersionContentTests: XCTestCase {
  func testFreshInventoryAndExactHEADProduceConditionalGETPlanWithoutDownloading() async throws {
    let inventory = lookup([row()])
    let head = RevisionHeadTransport([.metadata(response())])
    let plan = try await prepare(inventory, head)
    XCTAssertEqual(plan.accountID, FileVersionsFixtures.account.id)
    XCTAssertEqual(plan.item, FileVersionsFixtures.item())
    XCTAssertEqual(plan.version.id, "1700000000")
    XCTAssertEqual(plan.expectedLength, 2)
    XCTAssertEqual(plan.expectedETag, "\"revision-v1\"")
    let metadataRequests = await inventory.recorded()
    XCTAssertEqual(metadataRequests.map(\.httpMethod), ["GET", "PROPFIND", "PROPFIND"])
    let properties = try XCTUnwrap(metadataRequests.last?.httpBody)
    XCTAssertTrue(String(decoding: properties, as: UTF8.self).contains("<d:getetag/>"))
    let probes = await head.recorded()
    XCTAssertEqual(probes.count, 1)
    let probe = try XCTUnwrap(probes.first)
    XCTAssertEqual(probe.httpMethod, "HEAD")
    XCTAssertEqual(probe.url, revisionURL())
    XCTAssertEqual(probe.value(forHTTPHeaderField: "If-Match"), "\"revision-v1\"")
    XCTAssertEqual(probe.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    let get = try plan.downloadRequest(credential: FileVersionsFixtures.credential)
    XCTAssertEqual(get.httpMethod, "GET")
    XCTAssertEqual(get.url, probe.url)
    XCTAssertEqual(get.value(forHTTPHeaderField: "If-Match"), "\"revision-v1\"")
    XCTAssertEqual(get.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    XCTAssertEqual(get.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    for request in probes + [get] {
      XCTAssertNil(request.httpBody)
      for name in ["Destination", "Overwrite", "Range", "If-None-Match", "Cookie"] {
        XCTAssertNil(request.value(forHTTPHeaderField: name))
      }
    }
  }

  func testChangedOrMissingInventorySelectionNeverReachesHEAD() async throws {
    let inventories = [
      [], [row(id: "another")], [row(size: "3")], [row(tag: "\"revision-v2\"")],
      [row(date: "Tue, 14 Nov 2023 22:13:20 GMT")], [row(tag: nil)],
    ]
    for rows in inventories {
      let inventory = lookup(rows)
      let head = RevisionHeadTransport([])
      do {
        _ = try await prepare(inventory, head)
        XCTFail("An old selection acquired content authority")
      } catch { XCTAssertEqual(error as? FileVersionContentError, .staleSelection) }
      let requests = await head.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testForeignHrefAndCanonicalRevisionAliasNeverReachHEAD() async throws {
    let foreign = row(href: "https://other.example.test/install/dav/meta/item/v/1700000000")
    for rows in [[foreign], [row(id: "cafe\u{301}")]] {
      let inventory = lookup(rows)
      let head = RevisionHeadTransport([])
      do {
        _ = try await prepare(inventory, head, selection: version(id: "caf\u{e9}"))
        XCTFail("A foreign or byte-distinct revision acquired a plan")
      } catch {
        XCTAssertTrue(error is CloudError || error is FileVersionContentError)
      }
      let requests = await head.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testMissingWeakOrUnknownRevisionMetadataFailsClosedBeforeInventory() async throws {
    for selection in [
      version(tag: nil), version(tag: "W/\"weak\""), version(tag: "unquoted"),
      version(size: nil), version(size: -1),
    ] {
      let inventory = SearchFixtureTransport([])
      let head = RevisionHeadTransport([])
      do {
        _ = try await prepare(inventory, head, selection: selection)
        XCTFail("Unverifiable revision became ready")
      } catch { XCTAssertEqual(error as? FileVersionContentError, .unverifiableRevision) }
      let requests = await inventory.recorded()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testHEADStatusAloneCannotOverrideVersionLengthOriginRangeOrEncoding() async throws {
    let alias = URL(string: revisionURL().absoluteString.dropLast(10) + "%31700000000")!
    XCTAssertEqual(alias.path, revisionURL().path)
    let failures: [(FileDownloadMetadata, Error)] = [
      (response(headers: [:]), FileDownloadError.versionMismatch),
      (
        response(headers: ["ETag": "revision-v1", "Content-Length": "2"]),
        FileDownloadError.versionMismatch
      ),
      (
        response(headers: ["ETag": "\"revision-v2\"", "Content-Length": "2"]),
        FileDownloadError.versionMismatch
      ),
      (response(headers: ["ETag": "\"revision-v1\""]), FileDownloadError.sizeMismatch),
      (
        response(headers: ["ETag": "\"revision-v1\"", "Content-Length": "3"]),
        FileDownloadError.sizeMismatch
      ),
      (
        response(headers: ["ETag": "\"revision-v1\"", "Content-Length": " 2"]),
        FileDownloadError.sizeMismatch
      ),
      (response(status: 206), CloudError.http(206)), (response(status: 302), CloudError.http(302)),
      (response(extra: ["Content-Range": "bytes 0-1/2"]), FileDownloadError.invalidResponse),
      (response(extra: ["Content-Encoding": "gzip"]), FileDownloadError.unexpectedEncoding),
      (response(extra: ["etag": "\"revision-v1\""]), FileDownloadError.invalidResponse),
      (
        response(url: URL(string: "https://foreign.example.test/revision")!),
        CloudError.invalidEndpoint
      ),
      (
        response(url: revisionURL().appendingPathComponent("other")),
        FileDownloadError.invalidResponse
      ),
      (
        response(url: URL(string: revisionURL().absoluteString + "?different=1")!),
        CloudError.invalidEndpoint
      ),
      (response(url: alias), FileDownloadError.invalidResponse),
    ]
    for (response, expected) in failures {
      let inventory = lookup([row()])
      let head = RevisionHeadTransport([.metadata(response)])
      do {
        _ = try await prepare(inventory, head)
        XCTFail("Unverified HEAD became a conditional GET plan")
      } catch {
        if let expected = expected as? CloudError {
          XCTAssertEqual(error as? CloudError, expected)
        } else {
          XCTAssertEqual(error as? FileDownloadError, expected as? FileDownloadError)
        }
      }
    }
  }

  func testMissingDuplicateBodyAndIgnoredInvalidHEADCannotProducePlan() async throws {
    let sequences: [[RevisionHeadTransport.Step]] = [
      [], [.metadata(response()), .metadata(response())], [.body],
      [.metadata(response()), .body],
      [.ignoredInvalidMetadata(response(status: 302)), .metadata(response())],
    ]
    for steps in sequences {
      let inventory = lookup([row()])
      let head = RevisionHeadTransport(steps)
      do {
        _ = try await prepare(inventory, head)
        XCTFail("An incomplete or rejected HEAD became ready")
      } catch { XCTAssertEqual(error as? FileDownloadError, .invalidResponse) }
    }
  }

  func testCancellationAfterHEADMetadataDiscardsReadiness() async throws {
    for finish in [RevisionHeadTransport.Step.cancelTask, .cancelledURL] {
      let inventory = lookup([row()])
      let head = RevisionHeadTransport([.metadata(response()), finish])
      let operationClient = client(inventory, head)
      let selection = version()
      let listing = captured(selection)
      let operation = Task {
        try await operationClient.prepare(
          selection, from: listing, credential: FileVersionsFixtures.credential)
      }
      do {
        _ = try await operation.value
        XCTFail("Cancelled metadata published readiness")
      } catch { XCTAssertTrue(error is CancellationError) }
    }
  }

  func testChangedCurrentFileNeverReachesRevisionHEAD() async throws {
    let inventory = SearchFixtureTransport(
      FileVersionsFixtures.metadata(current: FileVersionsFixtures.item(etag: "\"changed\"")))
    let head = RevisionHeadTransport([])
    do {
      _ = try await prepare(inventory, head)
      XCTFail("A changed current file acquired historical readiness")
    } catch { XCTAssertEqual(error as? CloudError, .preconditionRequired) }
    let requests = await head.recorded()
    XCTAssertTrue(requests.isEmpty)
  }

  func testUnadmittedRevisionPathNeverReachesInventoryOrHEAD() async throws {
    for id in ["..", "bad/name", "bad%252fpath", "bad\\path", "line\nbreak"] {
      let inventory = SearchFixtureTransport([])
      let head = RevisionHeadTransport([])
      do {
        _ = try await prepare(inventory, head, selection: version(id: id))
        XCTFail("An unadmitted revision path reached a request")
      } catch { XCTAssertEqual(error as? CloudError, .invalidEndpoint) }
      let lookups = await inventory.recorded()
      let probes = await head.recorded()
      XCTAssertTrue(lookups.isEmpty)
      XCTAssertTrue(probes.isEmpty)
    }
  }

  func testCancelledFreshInventoryDoesNotReachHEAD() async throws {
    let inventory = SearchFixtureTransport(
      FileVersionsFixtures.metadata() + [FileVersionsFixtures.response([row()])], cancelAtRequest: 3
    )
    let head = RevisionHeadTransport([])
    let operationClient = client(inventory, head)
    let selection = version()
    let listing = captured(selection)
    let operation = Task {
      try await operationClient.prepare(
        selection, from: listing, credential: FileVersionsFixtures.credential)
    }
    do {
      _ = try await operation.value
      XCTFail("Cancelled inventory acquired historical readiness")
    } catch { XCTAssertTrue(error is CancellationError) }
    let probes = await head.recorded()
    XCTAssertTrue(probes.isEmpty)
  }

  func testSelectionMustBelongToTheCapturedAccountAndInventoryBeforeAnyRequest() async throws {
    let selection = version()
    for listing in [
      captured(selection, accountID: "another-account"), captured(version(id: "other")),
    ] {
      let inventory = SearchFixtureTransport([])
      let head = RevisionHeadTransport([])
      do {
        _ = try await client(inventory, head).prepare(
          selection, from: listing, credential: FileVersionsFixtures.credential)
        XCTFail("An unbound selection acquired fresh authority")
      } catch { XCTAssertEqual(error as? FileVersionContentError, .staleSelection) }
      let lookups = await inventory.recorded()
      let probes = await head.recorded()
      XCTAssertTrue(lookups.isEmpty)
      XCTAssertTrue(probes.isEmpty)
    }
  }

  private func prepare(
    _ inventory: SearchFixtureTransport, _ head: RevisionHeadTransport,
    selection: RemoteFileVersion? = nil
  ) async throws -> FileVersionContentPlan {
    let selected = selection ?? version()
    return try await client(inventory, head).prepare(
      selected, from: captured(selected), credential: FileVersionsFixtures.credential)
  }

  private func captured(
    _ selection: RemoteFileVersion, accountID: String = FileVersionsFixtures.account.id
  ) -> FileVersionListing {
    FileVersionListing(
      accountID: accountID, space: FileVersionsFixtures.space, item: FileVersionsFixtures.item(),
      versions: [selection])
  }

  private func client(
    _ inventory: SearchFixtureTransport, _ head: RevisionHeadTransport
  ) -> FileVersionContentClient {
    FileVersionContentClient(
      account: FileVersionsFixtures.account, inventoryTransport: inventory, headTransport: head)
  }

  private func version(
    id: String = "1700000000", size: Int64? = 2, tag: String? = "\"revision-v1\""
  ) -> RemoteFileVersion {
    RemoteFileVersion(id: id, modifiedAt: nil, size: size, etag: tag)
  }

  private func lookup(_ rows: [String]) -> SearchFixtureTransport {
    SearchFixtureTransport(
      FileVersionsFixtures.metadata() + [FileVersionsFixtures.response(rows)])
  }

  private func revisionURL(_ id: String = "1700000000") -> URL {
    FileVersionsFixtures.collection.appendingPathComponent(id)
  }

  private func row(
    id: String = "1700000000", size: String = "2", tag: String? = "\"revision-v1\"",
    date: String? = nil, href: String? = nil
  ) -> String {
    FileVersionsFixtures.row(
      href ?? id, date: date, size: size,
      extra: tag.map { "<d:getetag>\(FileVersionsFixtures.escape($0))</d:getetag>" } ?? "")
  }

  private func response(
    status: Int = 200, url: URL? = nil,
    headers: [String: String] = ["ETag": "\"revision-v1\"", "Content-Length": "2"],
    extra: [String: String] = [:]
  ) -> FileDownloadMetadata {
    FileDownloadMetadata(
      url: url ?? revisionURL(), status: status,
      headers: headers.merging(extra) { _, replacement in replacement })
  }
}
