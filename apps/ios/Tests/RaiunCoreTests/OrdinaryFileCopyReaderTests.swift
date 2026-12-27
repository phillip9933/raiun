import Foundation
import XCTest

@testable import RaiunCore

private actor OrdinaryCopyTransportFixture: FileDownloadTransport {
  enum Step: Sendable {
    case headers(FileDownloadMetadata)
    case ignoreRejectedHeaders(FileDownloadMetadata)
    case body(Data)
    case retire
  }

  let steps: [Step]
  private(set) var requests: [URLRequest] = []
  private(set) var retired = false

  init(_ steps: [Step]) { self.steps = steps }

  func receive(
    _ request: URLRequest, validate: @Sendable (FileDownloadMetadata) async throws -> Void,
    consume: @Sendable (Data) async throws -> Void
  ) async throws {
    requests.append(request)
    for step in steps {
      switch step {
      case .headers(let headers): try await validate(headers)
      case .ignoreRejectedHeaders(let headers): _ = try? await validate(headers)
      case .body(let bytes): try await consume(bytes)
      case .retire: retired = true
      }
    }
  }
}

final class OrdinaryFileCopyReaderTests: XCTestCase {
  func testFreshVersionAndExactBinaryBytesWithoutALocalFile() async throws {
    let item = item(size: 5)
    let first = Data([0xef, 0xbb, 0xbf])
    let last = Data([0xff, 0x00])
    let proof = SearchFixtureTransport(FileVersionsFixtures.metadata(current: item))
    let body = OrdinaryCopyTransportFixture([.headers(headers(item)), .body(first), .body(last)])
    let result = try await reader(proof, body).read(
      for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential,
      requireCurrent: {})
    XCTAssertEqual(result.name, item.name)
    XCTAssertEqual(result.bytes, first + last)
    let lookups = await proof.recorded()
    let downloads = await body.requests
    XCTAssertEqual(lookups.map(\.httpMethod), ["GET", "PROPFIND"])
    XCTAssertEqual(downloads.count, 1)
    XCTAssertEqual(downloads.first?.value(forHTTPHeaderField: "If-Match"), "\"copy-v1\"")
    XCTAssertEqual(downloads.first?.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
  }

  func testRefusesAnUnsupportedSizeBeforeLookingUpCredentialsOrNetwork() async throws {
    let item = item(size: Int64(OrdinaryFileCopyReader.maximumBytes + 1))
    let proof = SearchFixtureTransport(FileVersionsFixtures.metadata(current: item))
    let body = OrdinaryCopyTransportFixture([])
    do {
      _ = try await reader(proof, body).read(
        for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential,
        requireCurrent: { XCTFail("No admission callback should run for an oversized file") })
      XCTFail("An oversized file entered the copy reader")
    } catch { XCTAssertEqual(error as? CloudError, .responseTooLarge) }
    let lookups = await proof.recorded()
    let requests = await body.requests
    XCTAssertTrue(lookups.isEmpty)
    XCTAssertTrue(requests.isEmpty)
  }

  func testWrongVersionAndInvalidByteCountCannotReachTheShareSurface() async throws {
    let item = item(size: 3)
    let cases: [[OrdinaryCopyTransportFixture.Step]] = [
      [.headers(headers(item, tag: "\"wrong\"")), .body(Data([1, 2, 3]))],
      [.ignoreRejectedHeaders(headers(item, tag: "\"wrong\"")), .headers(headers(item))],
      [.headers(headers(item)), .body(Data([1, 2]))],
      [.headers(headers(item)), .body(Data([1, 2, 3, 4]))],
      [.body(Data([1, 2, 3]))],
    ]
    for steps in cases {
      let proof = SearchFixtureTransport(FileVersionsFixtures.metadata(current: item))
      let body = OrdinaryCopyTransportFixture(steps)
      do {
        _ = try await reader(proof, body).read(
          for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential,
          requireCurrent: {})
        XCTFail("The reader published an invalid response")
      } catch { XCTAssertTrue(error is FileDownloadError) }
    }
  }

  func testAnAccountOrWindowChangeStopsAResponseWithPreviouslyAcceptedBytes() async throws {
    let item = item(size: 3)
    let proof = SearchFixtureTransport(FileVersionsFixtures.metadata(current: item))
    let body = OrdinaryCopyTransportFixture([
      .headers(headers(item)), .body(Data([0])), .retire, .body(Data([1, 2])),
    ])
    do {
      _ = try await reader(proof, body).read(
        for: item, in: FileVersionsFixtures.space, credential: FileVersionsFixtures.credential,
        requireCurrent: {
          if await body.retired { throw CancellationError() }
        })
      XCTFail("Data crossed the retired scope")
    } catch { XCTAssertTrue(error is CancellationError) }
  }

  func testBulkCopyReadsTheExactVersionUnderTheReviewedParent() async throws {
    let file = item(size: 2)
    let space = FileVersionsFixtures.space
    let root = SearchFixtures.row(space.davRoot.absoluteString, id: space.rootItemID, folder: true)
    let child = FileVersionsFixtures.sourceRow(file)
    let proof = EchoOrdinaryCopyProof([
      SearchFixtures.report([root]), SearchFixtures.report([root, child]),
      SearchFixtures.spaces([space]), SearchFixtures.report([root, child]),
    ])
    let bytes = Data([0x00, 0xff])
    let body = OrdinaryCopyTransportFixture([.headers(headers(file)), .body(bytes)])
    let reader = OrdinaryFileCopyReader(
      account: FileVersionsFixtures.account, metadataTransport: proof, transport: body)
    let copy = try await reader.read(
      for: file, in: space, credential: FileVersionsFixtures.credential,
      expectedParentID: space.rootItemID,
      requireCurrent: {})
    XCTAssertEqual(copy.bytes, bytes)
    let downloads = await body.requests
    XCTAssertEqual(downloads.map { $0.value(forHTTPHeaderField: "If-Match") }, [file.etag])
  }

  func testBulkCopyRejectsAParentReplacedBetweenInitialProofAndHydration() async throws {
    let space = FileVersionsFixtures.space
    let directory = space.davRoot.appendingPathComponent("Folder", isDirectory: true)
    let file = CloudItem(
      id: "file", name: "Summary.pdf", url: directory.appendingPathComponent("Summary.pdf"),
      isFolder: false, size: 1, modifiedAt: nil, etag: "\"copy-v1\"")
    let root = SearchFixtures.row(space.davRoot.absoluteString, id: space.rootItemID, folder: true)
    let before = SearchFixtures.row(directory.absoluteString, id: "original", folder: true)
    let after = SearchFixtures.row(directory.absoluteString, id: "replaced", folder: true)
    let child = FileVersionsFixtures.sourceRow(file)
    let responses = [
      SearchFixtures.report([root]), SearchFixtures.report([before]),
      SearchFixtures.report([before, child]), SearchFixtures.spaces([space]),
      SearchFixtures.report([root, after]), SearchFixtures.report([after, child]),
    ]
    let proof = EchoOrdinaryCopyProof(responses)
    let body = OrdinaryCopyTransportFixture([.headers(headers(file)), .body(Data([0]))])
    let reader = OrdinaryFileCopyReader(
      account: FileVersionsFixtures.account, metadataTransport: proof, transport: body)
    do {
      _ = try await reader.read(
        for: file, in: space, credential: FileVersionsFixtures.credential,
        expectedParentID: "original",
        requireCurrent: {})
      XCTFail("A file under a replacement folder was admitted.")
    } catch { XCTAssertEqual(error as? CloudError, .preconditionRequired) }
    let remaining = await proof.remaining()
    let requests = await body.requests
    XCTAssertEqual(remaining, 0)
    XCTAssertTrue(requests.isEmpty)
  }

  func testNativePreviewChecksScopeBeforeReading() throws {
    let root = FileVersionsFixtures.space
    let space = CloudSpace(
      id: root.id, name: root.name, davRoot: root.davRoot, rootItemID: root.rootItemID,
      isPersonal: true)
    func file(_ path: String, size: Int64 = 1, version: String = "\"v1\"") -> CloudItem {
      let url = root.davRoot.appendingPathComponent(path)
      return CloudItem(
        id: "source", name: url.lastPathComponent, url: url, isFolder: false, size: size,
        modifiedAt: nil, etag: version)
    }
    XCTAssertTrue(NativeFilePreview.supports(file("Plans.ZIP", size: 8_388_608), in: space))
    XCTAssertFalse(NativeFilePreview.supports(file("Plans.ZIP", size: 8_388_609), in: space))
    XCTAssertTrue(NativeFilePreview.supports(file("Logo.excalidraw"), in: space))
    XCTAssertFalse(NativeFilePreview.supports(file("Form.ocform", size: 2_097_153), in: space))
    XCTAssertFalse(NativeFilePreview.supports(file("Secret.vault/Form.ocform"), in: space))
    XCTAssertFalse(NativeFilePreview.supports(file("Old.tar", version: "W/\"old\""), in: space))
    XCTAssertFalse(NativeFilePreview.supports(file("Logo.excalidraw"), in: root))
    XCTAssertFalse(NativeFilePreview.supports(file("Unrelated.txt"), in: space))
  }

  func testNativePreviewReadsOneExactVersionAndRejectsLateReplacement() async throws {
    let original = FileVersionsFixtures.space
    let space = CloudSpace(
      id: original.id, name: original.name, davRoot: original.davRoot,
      rootItemID: original.rootItemID,
      isPersonal: true)
    let bytes = Data(#"{"schemaVersion":1,"title":"Survey","description":"","fields":[]}"#.utf8)
    func form(_ version: String) -> CloudItem {
      CloudItem(
        id: "source", name: "Survey.ocform",
        url: space.davRoot.appendingPathComponent("Survey.ocform"),
        isFolder: false, size: Int64(bytes.count), modifiedAt: nil, etag: version)
    }
    let file = form("\"copy-v1\"")
    let root = SearchFixtures.row(space.davRoot.absoluteString, id: space.rootItemID, folder: true)
    let child = FileVersionsFixtures.sourceRow(file)
    for replaced in [false, true] {
      let final = replaced ? FileVersionsFixtures.sourceRow(form("\"copy-v2\"")) : child
      let proof = EchoOrdinaryCopyProof([
        SearchFixtures.report([root]), SearchFixtures.report([root, child]),
        SearchFixtures.spaces([space]), SearchFixtures.report([root, child]),
        SearchFixtures.spaces([space]), SearchFixtures.report([root, final]),
      ])
      let body = OrdinaryCopyTransportFixture([.headers(headers(file)), .body(bytes)])
      let reader = OrdinaryFileCopyReader(
        account: FileVersionsFixtures.account, metadataTransport: proof, transport: body)
      do {
        let result = try await reader.preview(
          for: file, in: space, credential: FileVersionsFixtures.credential,
          expectedParentID: space.rootItemID, requireCurrent: {})
        guard case .form(let preview) = result else { return XCTFail("Wrong preview type") }
        XCTAssertFalse(replaced)
        XCTAssertEqual(preview.title, "Survey")
      } catch CloudError.preconditionRequired {
        XCTAssertTrue(replaced)
      }
      let remaining = await proof.remaining()
      let requests = await body.requests
      XCTAssertEqual(remaining, 0)
      XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "If-Match") }, [file.etag])
    }
  }

  func testArchivePreviewAndExtractionUseTheVersionBoundReader() async throws {
    let original = FileVersionsFixtures.space
    let space = CloudSpace(
      id: original.id, name: original.name, davRoot: original.davRoot,
      rootItemID: original.rootItemID, isPersonal: true)
    let archiveName = "archive.TAR.GZ"
    let bytes = try XCTUnwrap(
      Data(
        base64Encoded:
          "H4sIAAAAAAAC/+3NMQqDQBAF0DmKJwgrmNzHws6grBvw+K5WYh8h5L3mD/8Xk4d5yuVR1hJfk6pX1x1ZXXNf"
          + "T3ft25TaZzQpbvBZSp/r+/hPS/+exyEAAAAAAAAAAAD4MRtgSMH8ACgAAA=="))
    let file = CloudItem(
      id: "source", name: archiveName, url: space.davRoot.appendingPathComponent(archiveName),
      isFolder: false, size: Int64(bytes.count), modifiedAt: nil, etag: "\"copy-v1\"")
    let root = SearchFixtures.row(space.davRoot.absoluteString, id: space.rootItemID, folder: true)
    let child = FileVersionsFixtures.sourceRow(file)
    let initialProof = [
      SearchFixtures.report([root]), SearchFixtures.report([root, child]),
      SearchFixtures.spaces([space]), SearchFixtures.report([root, child]),
    ]
    let freshProof = [SearchFixtures.spaces([space]), SearchFixtures.report([root, child])]
    let proof = EchoOrdinaryCopyProof(initialProof + freshProof)
    let body = OrdinaryCopyTransportFixture([.headers(headers(file)), .body(bytes)])
    let reader = OrdinaryFileCopyReader(
      account: FileVersionsFixtures.account, metadataTransport: proof, transport: body)
    let result = try await reader.preview(
      for: file, in: space, credential: FileVersionsFixtures.credential,
      expectedParentID: space.rootItemID, requireCurrent: {})
    guard case .archive(let members) = result else { return XCTFail("Wrong preview type") }
    let member = try XCTUnwrap(members.first)
    XCTAssertEqual(members, [ArchiveMember(path: "report.txt", isFolder: false, size: 6)])
    let requests = await body.requests
    XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "If-Match") }, [file.etag])

    let replacement = CloudItem(
      id: file.id, name: file.name, url: file.url, isFolder: false, size: file.size,
      modifiedAt: nil, etag: "\"copy-v2\"")
    let replacedProof = [
      SearchFixtures.spaces([space]),
      SearchFixtures.report([root, FileVersionsFixtures.sourceRow(replacement)]),
    ]
    for replaced in [false, true] {
      let metadata = EchoOrdinaryCopyProof(initialProof + (replaced ? replacedProof : freshProof))
      let download = OrdinaryCopyTransportFixture([.headers(headers(file)), .body(bytes)])
      let extract = OrdinaryFileCopyReader(
        account: FileVersionsFixtures.account, metadataTransport: metadata, transport: download)
      do {
        let payload = try await extract.extract(
          member, for: file, in: space, credential: FileVersionsFixtures.credential,
          expectedParentID: space.rootItemID, requireCurrent: {})
        XCTAssertFalse(replaced)
        XCTAssertEqual(payload, Data("sample".utf8))
      } catch CloudError.preconditionRequired {
        XCTAssertTrue(replaced)
      }
      let remaining = await metadata.remaining()
      let downloads = await download.requests
      XCTAssertEqual(remaining, 0)
      XCTAssertEqual(downloads.map { $0.value(forHTTPHeaderField: "If-Match") }, [file.etag])
    }
  }

  func testExtractionRefusesFoldersOversizedMembersAndNonArchivesBeforeNetwork() async throws {
    let proof = SearchFixtureTransport([])
    let body = OrdinaryCopyTransportFixture([])
    let archive = drawioFile(name: "Archive.zip", size: 20)
    let ordinary = drawioFile(size: 20)
    let invalid: [(CloudItem, ArchiveMember, String)] = [
      (archive, ArchiveMember(path: "folder", isFolder: true, size: 0), drawioSpace.rootItemID),
      (
        archive,
        ArchiveMember(path: "file", isFolder: false, size: Int64(ArchiveCatalog.maximumBytes + 1)),
        drawioSpace.rootItemID
      ),
      (ordinary, ArchiveMember(path: "file", isFolder: false, size: 1), drawioSpace.rootItemID),
      (archive, ArchiveMember(path: "file", isFolder: false, size: 1), ""),
    ]
    for (file, member, parent) in invalid {
      do {
        _ = try await reader(proof, body).extract(
          member, for: file, in: drawioSpace, credential: FileVersionsFixtures.credential,
          expectedParentID: parent, requireCurrent: { XCTFail("Rejected before admission") })
        XCTFail("Unexpected extraction")
      } catch {
        XCTAssertTrue(error is ArchiveCatalogError || error is FileDownloadError)
      }
    }
    let lookups = await proof.recorded()
    let downloads = await body.requests
    XCTAssertTrue(lookups.isEmpty)
    XCTAssertTrue(downloads.isEmpty)
  }

  func testDrawioPreviewRejectsUnsupportedTypesSizesAndVersionsBeforeNetwork() async throws {
    let space = drawioSpace
    let maximum: Int64 = 2_097_152
    let boundary = drawioFile(size: maximum)
    XCTAssertTrue(NativeFilePreview.supports(boundary, in: space))
    let proof = SearchFixtureTransport([])
    let body = OrdinaryCopyTransportFixture([])
    let reader = reader(proof, body)
    let rejected = [
      drawioFile(name: "Diagram.vsdx", size: 1),
      drawioFile(name: "Diagram.drawio.txt", size: 1),
      drawioFile(size: 0),
      drawioFile(size: maximum + 1),
      drawioFile(size: 1, version: "W/\"copy-v1\""),
    ]
    for file in rejected {
      do {
        _ = try await reader.preview(
          for: file, in: space, credential: FileVersionsFixtures.credential,
          expectedParentID: space.rootItemID,
          requireCurrent: { XCTFail("An unsupported file entered the read scope") })
        XCTFail("Unsupported Draw.io preview was admitted for \(file.name)")
      } catch { XCTAssertEqual(error as? FileDownloadError, .invalidRequest) }
    }
    let lookups = await proof.recorded()
    let requests = await body.requests
    XCTAssertTrue(lookups.isEmpty)
    XCTAssertTrue(requests.isEmpty)
  }

  func testDrawioPreviewReadsTheExactVersionAndRejectsReplacementOrWrongBody() async throws {
    let space = drawioSpace
    let sceneBytes = Data(
      """
      <mxfile><diagram><mxGraphModel><root><mxCell id="0"/><mxCell id="1" parent="0"/>
      <mxCell id="2" parent="1" vertex="1" value="Release checklist">
        <mxGeometry width="80" height="24" as="geometry"/>
      </mxCell></root></mxGraphModel></diagram></mxfile>
      """.utf8)
    let scenarios = [
      (bytes: sceneBytes, replaced: false, drawing: true),
      (bytes: sceneBytes, replaced: true, drawing: true),
      (bytes: Data("%PDF-1.7".utf8), replaced: false, drawing: false),
    ]
    for scenario in scenarios {
      let size = Int64(scenario.bytes.count)
      let file = drawioFile(size: size)
      let root = SearchFixtures.row(
        space.davRoot.absoluteString, id: space.rootItemID, folder: true)
      let child = FileVersionsFixtures.sourceRow(file)
      let final =
        scenario.replaced
        ? FileVersionsFixtures.sourceRow(drawioFile(size: size, version: "\"copy-v2\"")) : child
      let proof = EchoOrdinaryCopyProof([
        SearchFixtures.report([root]), SearchFixtures.report([root, child]),
        SearchFixtures.spaces([space]), SearchFixtures.report([root, child]),
        SearchFixtures.spaces([space]), SearchFixtures.report([root, final]),
      ])
      let body = OrdinaryCopyTransportFixture([
        .headers(headers(file, contentType: "application/octet-stream")), .body(scenario.bytes),
      ])
      let reader = OrdinaryFileCopyReader(
        account: FileVersionsFixtures.account, metadataTransport: proof, transport: body)
      do {
        let result = try await reader.preview(
          for: file, in: space, credential: FileVersionsFixtures.credential,
          expectedParentID: space.rootItemID, requireCurrent: {})
        guard case .drawing(let drawing) = result else { return XCTFail("Wrong preview type") }
        XCTAssertFalse(scenario.replaced)
        XCTAssertTrue(scenario.drawing)
        XCTAssertEqual(drawing.elements.map(\.kind), [.rectangle, .text])
        XCTAssertEqual(drawing.elements.last?.text, "Release checklist")
      } catch CloudError.preconditionRequired {
        XCTAssertTrue(scenario.replaced)
      } catch DrawioSceneError.invalidDrawing {
        XCTAssertFalse(scenario.replaced)
        XCTAssertFalse(scenario.drawing)
      }
      let remaining = await proof.remaining()
      let requests = await body.requests
      XCTAssertEqual(remaining, 0)
      XCTAssertEqual(requests.map(\.url), [file.url])
      XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "If-Match") }, [file.etag])
    }
  }

  private var drawioSpace: CloudSpace {
    let original = FileVersionsFixtures.space
    return CloudSpace(
      id: original.id, name: original.name, davRoot: original.davRoot,
      rootItemID: original.rootItemID, isPersonal: true)
  }

  private func drawioFile(
    name: String = "Diagram.DRAWIO", size: Int64, version: String = "\"copy-v1\""
  ) -> CloudItem {
    CloudItem(
      id: "source", name: name, url: drawioSpace.davRoot.appendingPathComponent(name),
      isFolder: false, size: size, modifiedAt: nil, etag: version)
  }

  private func reader(
    _ proof: SearchFixtureTransport, _ body: OrdinaryCopyTransportFixture
  ) -> OrdinaryFileCopyReader {
    OrdinaryFileCopyReader(
      account: FileVersionsFixtures.account, metadataTransport: proof, transport: body)
  }

  private func item(size: Int64) -> CloudItem {
    let name = "Summary.pdf"
    return CloudItem(
      id: "file-1", name: name,
      url: FileVersionsFixtures.space.davRoot.appendingPathComponent(name),
      isFolder: false, size: size, modifiedAt: nil, etag: "\"copy-v1\"")
  }

  private func headers(
    _ item: CloudItem, tag: String = "\"copy-v1\"", contentType: String = "application/pdf"
  ) -> FileDownloadMetadata {
    return FileDownloadMetadata(
      url: item.url, status: 200,
      headers: [
        "ETag": tag, "Content-Length": String(item.size ?? 0), "Content-Type": contentType,
      ])
  }
}

private actor EchoOrdinaryCopyProof: HTTPTransport {
  private var responses: [HTTPResponse]

  init(_ responses: [HTTPResponse]) { self.responses = responses }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    guard !responses.isEmpty else { throw CloudError.network }
    let response = responses.removeFirst()
    return HTTPResponse(status: response.status, body: response.body, url: request.url)
  }

  func remaining() -> Int { responses.count }
}
