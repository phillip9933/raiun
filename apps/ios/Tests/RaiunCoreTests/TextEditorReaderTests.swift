import Foundation
import XCTest

@testable import RaiunCore

private actor TextBodyTransport: FileDownloadTransport {
  enum Step: Sendable {
    case metadata(FileDownloadMetadata)
    case chunk(Data)
    case cancelTask, cancelledURL
    case ignoredInvalidMetadata(FileDownloadMetadata)
  }
  private let steps: [Step]
  private var requests: [URLRequest] = []
  private var acceptedChunks = 0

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
      case .chunk(let bytes):
        try await consume(bytes)
        acceptedChunks += 1
      case .cancelTask: withUnsafeCurrentTask { $0?.cancel() }
      case .cancelledURL: throw URLError(.cancelled)
      case .ignoredInvalidMetadata(let response):
        do {
          try await validate(response)
        } catch {
          // Deliberately misbehaving adapter.
        }
      }
    }
  }

  func effects() -> ([URLRequest], Int) { (requests, acceptedChunks) }
}

final class TextEditorReaderTests: XCTestCase {
  func testPreparedHistoricalTextUsesAdmittedRevisionURLAndPreservesBytes() async throws {
    let bytes = Data([0xef, 0xbb, 0xbf]) + Data("Past\r\n日本語".utf8)
    let historical = item(name: "Plan.Markdown", size: Int64(bytes.count))
    let url = FileVersionsFixtures.collection.appendingPathComponent("1700000000")
    let metadata = SearchFixtureTransport([])
    let body = TextBodyTransport([
      .metadata(response(historical, url: url)), .chunk(bytes),
    ])
    let copy = try await reader(metadata, body).readPreparedVersion(
      conditionalVersionRequest(url), for: historical)
    XCTAssertEqual(copy.encodedBytes, bytes)
    XCTAssertEqual(copy.baseETag, "\"v1\"")
    XCTAssertTrue(copy.hasUTF8BOM)
    let metadataRequests = await metadata.recorded()
    XCTAssertTrue(metadataRequests.isEmpty)
    let (requests, chunks) = await body.effects()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    XCTAssertEqual(requests.first?.url?.absoluteString, url.absoluteString)
    XCTAssertEqual(chunks, 1)
  }

  func testPreparedNoteReadbackRequiresExactResponseURLAndPreservesBytes() async throws {
    let bytes = Data("{ \"type\": \"doc\", \"content\": [] }\r\n".utf8)
    let note = item(name: "Review.ocnote", size: Int64(bytes.count))
    let valid = TextBodyTransport([
      .metadata(response(note, extra: ["Content-Type": "application/octet-stream"])),
      .chunk(bytes),
    ])
    let downloaded = try await reader(SearchFixtureTransport([]), valid).readPreparedCloudNote(
      conditionalVersionRequest(note.url), for: note)
    XCTAssertEqual(downloaded.encodedBytes, bytes)

    let sibling = note.url.deletingLastPathComponent().appendingPathComponent("Different.ocnote")
    let altered = TextBodyTransport([.metadata(response(note, url: sibling)), .chunk(bytes)])
    do {
      _ = try await reader(SearchFixtureTransport([]), altered).readPreparedCloudNote(
        conditionalVersionRequest(note.url), for: note)
      XCTFail("A different location must not verify the uploaded note")
    } catch {
      XCTAssertEqual(error as? FileDownloadError, .invalidResponse)
    }
  }

  func testPreparedHistoricalTextRejectsAlteredURLOrVersionAndUnverifiedBody() async throws {
    let historical = item(size: 3)
    let url = FileVersionsFixtures.collection.appendingPathComponent("1700000000")
    let sibling = FileVersionsFixtures.collection.appendingPathComponent("1700000001")
    let altered = URL(string: url.absoluteString + "?different=1")!
    let alias = URL(string: url.absoluteString.dropLast(10) + "%31700000000")!
    XCTAssertEqual(alias.path, url.path)
    let cases: [([TextBodyTransport.Step], any Error)] = [
      ([.metadata(response(historical, url: sibling))], FileDownloadError.invalidResponse),
      ([.metadata(response(historical, url: altered))], FileDownloadError.invalidResponse),
      ([.metadata(response(historical, url: alias))], FileDownloadError.invalidResponse),
      (
        [.metadata(response(historical, url: url, extra: ["ETag": "\"wrong\""]))],
        FileDownloadError.versionMismatch
      ),
      (
        [.metadata(response(historical, url: url)), .chunk(Data("ab".utf8))],
        FileDownloadError.sizeMismatch
      ),
      (
        [.metadata(response(historical, url: url)), .chunk(Data([0x61, 0x62, 0x00]))],
        TextEditorError.binaryContent
      ),
    ]
    for (steps, expected) in cases {
      let body = TextBodyTransport(steps)
      do {
        _ = try await reader(SearchFixtureTransport([]), body).readPreparedVersion(
          conditionalVersionRequest(url), for: historical)
        XCTFail("Unverified historical content became a draft document")
      } catch {
        if let expected = expected as? TextEditorError {
          XCTAssertEqual(error as? TextEditorError, expected)
        } else {
          XCTAssertEqual(error as? FileDownloadError, expected as? FileDownloadError)
        }
      }
    }
  }

  private func conditionalVersionRequest(_ url: URL) -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue("\"v1\"", forHTTPHeaderField: "If-Match")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    return request
  }

  func testFreshIdentityPrecedesConditionalGETAndExactTypedDocument() async throws {
    let bytes = Data([0xef, 0xbb, 0xbf]) + Data("Line\r\n日本語\n".utf8)
    let item = item(size: Int64(bytes.count))
    let metadata = SearchFixtureTransport(FileVersionsFixtures.metadata(current: item))
    let body = TextBodyTransport([
      .metadata(response(item)), .chunk(Data(bytes.prefix(4))), .chunk(Data(bytes.dropFirst(4))),
    ])
    let document = try await reader(metadata, body).read(
      for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
    XCTAssertEqual(document.encodedBytes, bytes)
    XCTAssertEqual(Data(document.text.utf8), Data("Line\r\n日本語\n".utf8))
    XCTAssertTrue(document.hasUTF8BOM)
    XCTAssertFalse(document.hasChanges)
    let lookup = await metadata.recorded()
    XCTAssertEqual(lookup.map(\.httpMethod), ["GET", "PROPFIND"])
    let (requests, chunks) = await body.effects()
    let request = try XCTUnwrap(requests.first)
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(chunks, 2)
    XCTAssertEqual(request.url, item.url)
    XCTAssertEqual(request.httpMethod, "GET")
    XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"v1\"")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    XCTAssertEqual(
      request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-versions-token")
  }

  func testResponseContentTypeAdmitsExtensionlessTextButRefusesNonTextBeforeBody() async throws {
    let item = item(name: "README", size: 3)
    for contentType in ["text/plain; charset=utf-8", "application/octet-stream"] {
      let metadata = SearchFixtureTransport(FileVersionsFixtures.metadata(current: item))
      let body = TextBodyTransport([
        .metadata(response(item, extra: ["Content-Type": contentType])), .chunk(Data("abc".utf8)),
      ])
      do {
        let document = try await reader(metadata, body).read(
          for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
        XCTAssertTrue(contentType.hasPrefix("text/"))
        XCTAssertEqual(document.text, "abc")
      } catch {
        XCTAssertEqual(contentType, "application/octet-stream")
        XCTAssertEqual(error as? TextEditorError, .notEditable)
        let (_, chunks) = await body.effects()
        XCTAssertEqual(chunks, 0)
      }
    }
  }

  func testSharedResponseGuardsRefuseWrongMetadataBeforeAnyBody() async throws {
    let item = item(size: 3)
    let invalid: [(FileDownloadMetadata, Error)] = [
      (response(item, status: 302), CloudError.http(302)),
      (
        response(item, url: URL(string: "https://other.example.test/Plan.txt")!),
        CloudError.invalidEndpoint
      ),
      (
        response(item, url: item.url.appendingPathComponent("other")),
        FileDownloadError.invalidResponse
      ),
      (response(item, extra: ["ETag": "\"v2\""]), FileDownloadError.versionMismatch),
      (
        FileDownloadMetadata(url: item.url, status: 200, headers: [:]),
        FileDownloadError.versionMismatch
      ),
      (response(item, extra: ["etag": "\"v1\""]), FileDownloadError.invalidResponse),
      (response(item, extra: ["Content-Range": "bytes 0-2/3"]), FileDownloadError.invalidResponse),
      (response(item, extra: ["Content-Encoding": "gzip"]), FileDownloadError.unexpectedEncoding),
      (response(item, extra: ["Content-Length": "2"]), FileDownloadError.sizeMismatch),
      (response(item, extra: ["Content-Length": " 3"]), FileDownloadError.sizeMismatch),
      (
        response(item, extra: ["Content-Type": "text/plain", "content-type": "text/plain"]),
        FileDownloadError.invalidResponse
      ),
    ]
    for (response, expected) in invalid {
      let metadata = SearchFixtureTransport(FileVersionsFixtures.metadata(current: item))
      let body = TextBodyTransport([.metadata(response), .chunk(Data("abc".utf8))])
      do {
        _ = try await reader(metadata, body).read(
          for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
        XCTFail("Invalid response became an editable document")
      } catch {
        if let expected = expected as? CloudError {
          XCTAssertEqual(error as? CloudError, expected)
        } else {
          XCTAssertEqual(error as? FileDownloadError, expected as? FileDownloadError)
        }
      }
      let (_, chunks) = await body.effects()
      XCTAssertEqual(chunks, 0)
    }
  }

  func testMissingRepeatedAndOutOfOrderMetadataCannotPublishEvenAnEmptyDocument() async throws {
    let item = item(size: 0)
    let valid = response(item)
    let sequences: [[TextBodyTransport.Step]] = [
      [], [.chunk(Data())], [.metadata(valid), .metadata(valid)],
      [.chunk(Data()), .metadata(valid)],
      [.ignoredInvalidMetadata(response(item, status: 302)), .metadata(valid)],
    ]
    for steps in sequences {
      let metadata = SearchFixtureTransport(FileVersionsFixtures.metadata(current: item))
      let body = TextBodyTransport(steps)
      do {
        _ = try await reader(metadata, body).read(
          for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
        XCTFail("Missing, duplicate or rejected metadata published a document")
      } catch { XCTAssertEqual(error as? FileDownloadError, .invalidResponse) }
    }
  }

  func testShortExcessAndBeyondCeilingChunksCannotPublish() async throws {
    let lengths = [
      (3, 2), (3, 4), (TextEditorDocument.maximumBytes, TextEditorDocument.maximumBytes + 1),
    ]
    for (length, count) in lengths {
      let item = item(size: Int64(length))
      let metadata = SearchFixtureTransport(FileVersionsFixtures.metadata(current: item))
      let body = TextBodyTransport([
        .metadata(response(item)), .chunk(Data(repeating: 0x61, count: count)),
      ])
      do {
        _ = try await reader(metadata, body).read(
          for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
        XCTFail("An incorrect byte count published")
      } catch { XCTAssertEqual(error as? FileDownloadError, .sizeMismatch) }
    }
  }

  func testEmptyAndMaximumReadsStillVerifyTheBodyWhenContentLengthIsAbsent() async throws {
    for count in [0, TextEditorDocument.maximumBytes] {
      let item = item(size: Int64(count))
      let bytes = Data(repeating: 0x61, count: count)
      let metadata = SearchFixtureTransport(FileVersionsFixtures.metadata(current: item))
      let response = FileDownloadMetadata(url: item.url, status: 200, headers: ["ETag": "\"v1\""])
      let body = TextBodyTransport([.metadata(response), .chunk(bytes)])
      let document = try await reader(metadata, body).read(
        for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
      XCTAssertEqual(document.encodedBytes, bytes)
      XCTAssertFalse(document.hasChanges)
    }
  }

  func testExactWireLengthStillRequiresStrictUTF8AndNonBinaryContent() async throws {
    for bytes in [Data([0xc3]), Data([0x00])] {
      let item = item(size: 1)
      let metadata = SearchFixtureTransport(FileVersionsFixtures.metadata(current: item))
      let body = TextBodyTransport([.metadata(response(item)), .chunk(bytes)])
      do {
        _ = try await reader(metadata, body).read(
          for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
        XCTFail("Invalid text published")
      } catch {
        XCTAssertEqual(
          error as? TextEditorError, bytes.first == 0 ? .binaryContent : .malformedUTF8)
      }
    }
  }

  func testCancellationAfterCompleteBytesCannotPublish() async throws {
    for finish in [TextBodyTransport.Step.cancelTask, .cancelledURL] {
      let item = item(size: 3)
      let metadata = SearchFixtureTransport(FileVersionsFixtures.metadata(current: item))
      let body = TextBodyTransport([.metadata(response(item)), .chunk(Data("abc".utf8)), finish])
      let client = reader(metadata, body)
      let operation = Task {
        try await client.read(
          for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
      }
      do {
        _ = try await operation.value
        XCTFail("Cancelled content published")
      } catch { XCTAssertTrue(error is CancellationError) }
    }
  }

  func testIneligibleOrChangedSourceNeverStartsTheBodyTransport() async throws {
    for item in [item(size: Int64(TextEditorDocument.maximumBytes + 1)), item(size: 3)] {
      let changed = FileVersionsFixtures.item(size: 4)
      let metadata = SearchFixtureTransport(FileVersionsFixtures.metadata(current: changed))
      let body = TextBodyTransport([])
      do {
        _ = try await reader(metadata, body).read(
          for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
        XCTFail("Unverified source reached the reader")
      } catch {
        if item.size == 3 {
          XCTAssertEqual(error as? CloudError, .preconditionRequired)
        } else {
          XCTAssertEqual(error as? TextEditorError, .oversized)
          let requests = await metadata.recorded()
          XCTAssertTrue(requests.isEmpty)
        }
      }
      let (requests, _) = await body.effects()
      XCTAssertTrue(requests.isEmpty)
    }
  }

  func testCloudNoteReturnsOriginalBytesUsingCheckedConditionalGET() async throws {
    let bytes = Data(#"{"type":"doc","content":[{"type":"paragraph"}]}"#.utf8)
    let note = item(name: "Plan.OCNOTE", size: Int64(bytes.count))
    let metadata = SearchFixtureTransport(FileVersionsFixtures.metadata(current: note))
    let body = TextBodyTransport([
      .metadata(response(note, extra: ["Content-Type": "application/octet-stream"])),
      .chunk(bytes),
    ])
    let result = try await reader(metadata, body).readCloudNote(
      for: note, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
    XCTAssertEqual(result, bytes)
    let lookup = await metadata.recorded()
    XCTAssertEqual(lookup.map(\.httpMethod), ["GET", "PROPFIND"])
    let (requests, chunks) = await body.effects()
    XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    XCTAssertEqual(requests.first?.url, note.url)
    XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "If-Match"), "\"v1\"")
    XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
    XCTAssertEqual(chunks, 1)
  }

  func testCloudNoteRefusesOtherExtensionsBeforeNetwork() async throws {
    let other = item(name: "Plan.json", size: 3)
    let metadata = SearchFixtureTransport([])
    let body = TextBodyTransport([])
    do {
      _ = try await reader(metadata, body).readCloudNote(
        for: other, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
      XCTFail("Opened a non-note")
    } catch {
      XCTAssertEqual(error as? TextEditorError, .notEditable)
    }
    let lookup = await metadata.recorded()
    XCTAssertTrue(lookup.isEmpty)
    let (requests, _) = await body.effects()
    XCTAssertTrue(requests.isEmpty)
  }

  func testCloudNoteRejectsWrongMediaTypeAndMalformedUTF8() async throws {
    for (mediaType, bytes, expected) in [
      ("text/html", Data("abc".utf8), TextEditorError.notEditable),
      ("application/json", Data([0xc3]), .malformedUTF8),
      ("application/json", Data([0xef, 0xbb, 0xbf]), .malformedUTF8),
    ] {
      let note = item(name: "Plan.ocnote", size: Int64(bytes.count))
      let metadata = SearchFixtureTransport(FileVersionsFixtures.metadata(current: note))
      let body = TextBodyTransport([
        .metadata(response(note, extra: ["Content-Type": mediaType])), .chunk(bytes),
      ])
      do {
        _ = try await reader(metadata, body).readCloudNote(
          for: note, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential)
        XCTFail("Opened invalid note data")
      } catch {
        XCTAssertEqual(error as? TextEditorError, expected)
      }
      let (_, chunks) = await body.effects()
      XCTAssertEqual(chunks, expected == .notEditable ? 0 : 1)
    }
  }

  private func reader(
    _ metadata: SearchFixtureTransport, _ body: TextBodyTransport
  ) -> TextEditorReader {
    TextEditorReader(
      account: FileVersionsFixtures.account, metadataTransport: metadata, downloadTransport: body)
  }

  private func item(name: String = "Plan.txt", size: Int64) -> CloudItem {
    CloudItem(
      id: FileVersionsFixtures.fileID, name: name,
      url: FileVersionsFixtures.space.davRoot.appendingPathComponent(name), isFolder: false,
      size: size, modifiedAt: nil, etag: "\"v1\"")
  }

  private func response(
    _ item: CloudItem, status: Int = 200, url: URL? = nil, extra: [String: String] = [:]
  ) -> FileDownloadMetadata {
    var headers = ["ETag": "\"v1\"", "Content-Length": String(item.size ?? 0)]
    headers.merge(extra) { _, replacement in replacement }
    return FileDownloadMetadata(url: url ?? item.url, status: status, headers: headers)
  }
}
