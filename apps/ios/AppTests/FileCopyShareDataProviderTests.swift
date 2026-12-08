import Foundation
import UIKit
import UniformTypeIdentifiers
import XCTest

@testable import Raiun

@MainActor
final class FileCopyShareDataProviderTests: XCTestCase {
  @MainActor private final class Owner {
    var isAdmitted = true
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
      _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
        continuation.resume(returning: (data, error))
      }
    }
  }
}
