import Foundation
import RaiunCore
import UIKit
import UniformTypeIdentifiers
import XCTest

@testable import Raiun

@MainActor
final class FileCopyShareDataProviderTests: XCTestCase {
  @MainActor private final class Owner {
    var isAdmitted = true
  }

  private struct LinkFixture: HTTPTransport {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
      let response = """
        <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone">
          <d:response><d:href>/dav/spaces/space/item.txt</d:href>
            <d:propstat><d:prop>
              <d:resourcetype/><d:getcontenttype>text/plain</d:getcontenttype>
              <oc:fileid>item</oc:fileid><d:getetag>"v1"</d:getetag>
              <oc:privatelink>https://cloud.example.test/f/item</oc:privatelink>
            </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
            <d:propstat><d:prop><v:integrity-id/></d:prop>
              <d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>
          </d:response>
        </d:multistatus>
        """
      return HTTPResponse(status: 207, body: Data(response.utf8), url: request.url)
    }
  }

  func testVerifiedLinkSharesOnlyPlainTextAndRevokesOnOwnerLoss() async throws {
    let server = try XCTUnwrap(URL(string: "https://cloud.example.test"))
    let parent = server.appendingPathComponent("dav/spaces/space")
    let account = CloudAccount(id: "test", server: server, displayName: "Test")
    let space = CloudSpace(
      id: "space", name: "Space", davRoot: parent, rootItemID: "root", isPersonal: true)
    let file = CloudItem(
      id: "item", name: "item.txt", url: parent.appendingPathComponent("item.txt"),
      isFolder: false, size: 2, modifiedAt: nil, etag: "\"v1\"")
    let link = try await PermanentFileLinkClient(account: account, transport: LinkFixture())
      .retrieve(
        for: file, parent: parent, in: space, credential: .bearer("fixture-only"),
        requireCurrent: {})
    let owner = Owner()
    let session = try FileCopyShareDataProvider(link: link) { owner.isAdmitted }
    let provider = session.makeItemProvider()
    XCTAssertNil(provider.suggestedName)
    XCTAssertEqual(provider.preferredPresentationStyle, .inline)
    XCTAssertEqual(provider.registeredTypeIdentifiers, [UTType.utf8PlainText.identifier])
    let (bytes, error) = await load(provider, type: session.typeIdentifier)
    XCTAssertNil(error)
    XCTAssertEqual(bytes, Data("https://cloud.example.test/f/item".utf8))
    owner.isAdmitted = false
    let (denied, failure) = await load(provider, type: session.typeIdentifier)
    XCTAssertNil(denied)
    XCTAssertNotNil(failure)
    XCTAssertThrowsError(try FileCopyShareDataProvider(link: link) { false })
    withExtendedLifetime(session) {}
  }

  func testNativeDataProviderReturnsExactBytesAndSuggestsAttachmentName() async throws {
    let bytes = Data([0x00, 0xFF, 0x2F, 0x0A, 0x00])
    let session = try FileCopyShareDataProvider(data: bytes, name: "Café.pdf") { true }
    let provider = session.makeItemProvider()

    XCTAssertEqual(provider.suggestedName, "Café.pdf")
    XCTAssertEqual(provider.preferredPresentationStyle, .attachment)
    XCTAssertEqual(provider.registeredTypeIdentifiers, [UTType.pdf.identifier])
    let (providedData, error) = await load(provider, type: session.typeIdentifier)
    withExtendedLifetime(session) {}
    XCTAssertEqual(providedData, bytes)
    XCTAssertNil(error)
  }

  func testNativeDataProviderRejectsReadAfterExplicitInvalidation() async throws {
    let session = try FileCopyShareDataProvider(data: Data([42]), name: "test.txt") { true }
    let provider = session.makeItemProvider()
    session.invalidate()

    let (providedData, error) = await load(provider, type: session.typeIdentifier)
    XCTAssertNil(providedData)
    XCTAssertNotNil(error)
  }

  func testNativeDataProviderRevokesOnOwnerLossEvenIfOwnerReappears() async throws {
    let owner = Owner()
    let session = try FileCopyShareDataProvider(data: Data([42]), name: "test.txt") {
      owner.isAdmitted
    }
    let provider = session.makeItemProvider()
    owner.isAdmitted = false

    let (deniedData, deniedError) = await load(provider, type: session.typeIdentifier)
    XCTAssertNil(deniedData)
    XCTAssertNotNil(deniedError)

    owner.isAdmitted = true
    let (retryData, retryError) = await load(provider, type: session.typeIdentifier)
    XCTAssertNil(retryData)
    XCTAssertNotNil(retryError)
  }

  func testKnownUIKitCompletionFinishesAndRevokesFutureReads() async throws {
    let session = try FileCopyShareDataProvider(data: Data([42]), name: "test.txt") { true }
    let provider = session.makeItemProvider()
    let outcome: FileCopyShareDataProvider.Outcome = try await withCheckedThrowingContinuation {
      continuation in
      do {
        let controller = try session.makeActivityViewController {
          continuation.resume(returning: $0)
        }
        let complete = try XCTUnwrap(controller.completionWithItemsHandler)
        complete(nil, false, nil, nil)
      } catch {
        continuation.resume(throwing: error)
      }
    }
    XCTAssertEqual(outcome, .cancelled)

    let (providedData, error) = await load(provider, type: session.typeIdentifier)
    XCTAssertNil(providedData)
    XCTAssertNotNil(error)
  }

  func testRejectsInvalidFilenameAndOversizedData() throws {
    for name in ["", "../leaf.txt", "folder\\leaf.txt", "a\u{0000}.txt"] {
      XCTAssertThrowsError(try FileCopyShareDataProvider(data: Data(), name: name) { true }) {
        XCTAssertEqual($0 as? FileCopyShareDataProvider.AdmissionError, .invalidName)
      }
    }
    let oversized = Data(count: FileCopyShareDataProvider.maximumBytes + 1)
    XCTAssertThrowsError(try FileCopyShareDataProvider(data: oversized, name: "valid.txt") { true })
    {
      XCTAssertEqual($0 as? FileCopyShareDataProvider.AdmissionError, .tooLarge)
    }
  }

  func testUnknownExtensionKeepsTheOriginalNameAndProvidesGenericData() async throws {
    let bytes = Data([7, 11])
    let session = try FileCopyShareDataProvider(data: bytes, name: "name.unknown!") { true }
    let provider = session.makeItemProvider()
    XCTAssertEqual(session.typeIdentifier, UTType.data.identifier)
    XCTAssertEqual(provider.suggestedName, "name.unknown!")
    let (providedData, error) = await load(provider, type: session.typeIdentifier)
    XCTAssertNil(error)
    XCTAssertEqual(providedData, bytes)
  }

  private func load(_ provider: NSItemProvider, type: String) async -> (Data?, (any Error)?) {
    await withCheckedContinuation { continuation in
      // Foundation may deliver either outcome on a background queue. Do not
      // inherit the XCTestCase's main-actor isolation in this callback.
      _ = provider.loadDataRepresentation(forTypeIdentifier: type) { @Sendable data, error in
        continuation.resume(returning: (data, error))
      }
    }
  }
}
