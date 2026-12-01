#if DEBUG
  import Combine
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class FileVersionsControllerTests: XCTestCase {
    func testLoadedHistoryAndEmptyRefreshReplacePriorMetadata() async throws {
      let h = FileVersionsTestHarness()
      let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      let model = FileVersionsController()
      let changes = PassthroughSubject<Void, Never>()
      let initial = model.load(
        using: FileVersionsServices(
          context: context, current: { true }, invalidations: changes.eraseToAnyPublisher(),
          list: {
            h.listing(versions: [RemoteFileVersion(id: "revision", modifiedAt: nil, size: nil)])
          }))
      await initial?.value
      XCTAssertEqual(model.phase, .loaded)
      XCTAssertEqual(model.listing?.versions.count, 1)
      let gate = FileVersionsTestGate<FileVersionListing>()
      let refresh = model.load(
        using: FileVersionsServices(
          context: context, current: { true }, invalidations: changes.eraseToAnyPublisher(),
          list: { await gate.value() }))
      XCTAssertEqual(model.phase, .loading)
      XCTAssertNil(model.listing)
      XCTAssertNil(model.failure)
      try await fileVersionsWait { await gate.hasEntered() }
      await gate.release(h.listing())
      await refresh?.value
      XCTAssertEqual(model.phase, .loaded)
      XCTAssertTrue(model.listing?.versions.isEmpty == true)
    }

    func testAppStorePublicationClearsMetadataSynchronously() async throws {
      let h = FileVersionsTestHarness()
      let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      let real = try h.store.fileVersionsServices(context: context)
      let model = FileVersionsController()
      let initial = model.load(
        using: FileVersionsServices(
          context: context, current: real.current, invalidations: real.invalidations,
          list: {
            h.listing(versions: [RemoteFileVersion(id: "revision", modifiedAt: nil, size: 1)])
          }))
      await initial?.value
      XCTAssertEqual(model.phase, .loaded)
      h.store.publishRelocationItems(
        [h.file(etag: "\"new\"")], generation: h.store.contextGeneration)
      // No await: source publication must clear the old metadata immediately.
      XCTAssertEqual(model.phase, .unavailable)
      XCTAssertNil(model.listing)
      XCTAssertNil(model.failure)
    }

    func testCancelledCompletionCannotOverwriteNewLoadAndDuplicatesAreRefused() async throws {
      let h = FileVersionsTestHarness()
      let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      let changes = PassthroughSubject<Void, Never>()
      let model = FileVersionsController()
      let first = FileVersionsTestGate<FileVersionListing>()
      let second = FileVersionsTestGate<FileVersionListing>()
      let old = model.load(
        using: FileVersionsServices(
          context: context, current: { true }, invalidations: changes.eraseToAnyPublisher(),
          list: { await first.value() }))
      try await fileVersionsWait { await first.hasEntered() }
      XCTAssertNil(
        model.load(
          using: FileVersionsServices(
            context: context, current: { true }, invalidations: changes.eraseToAnyPublisher(),
            list: {
              XCTFail("Duplicate load reached service")
              return h.listing()
            })))
      model.cancel()
      XCTAssertEqual(model.phase, .cancelled)
      let new = model.load(
        using: FileVersionsServices(
          context: context, current: { true }, invalidations: changes.eraseToAnyPublisher(),
          list: { await second.value() }))
      try await fileVersionsWait { await second.hasEntered() }
      await first.release(
        h.listing(versions: [RemoteFileVersion(id: "old", modifiedAt: nil, size: 1)]))
      await old?.value
      XCTAssertEqual(model.phase, .loading)
      XCTAssertNil(model.listing)
      await second.release(h.listing())
      await new?.value
      XCTAssertEqual(model.phase, .loaded)
      XCTAssertTrue(model.listing?.versions.isEmpty == true)
    }

    func testLateErrorsAfterInvalidationCannotRestoreFailureMetadata() async throws {
      let h = FileVersionsTestHarness()
      let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      let changes = PassthroughSubject<Void, Never>()
      let model = FileVersionsController()
      let gate = FileVersionsTestGate<Bool>()
      let old = model.load(
        using: FileVersionsServices(
          context: context, current: { true }, invalidations: changes.eraseToAnyPublisher(),
          list: {
            _ = await gate.value()
            throw NSError(
              domain: "SyntheticPrivateError", code: 1,
              userInfo: [NSLocalizedDescriptionKey: "https://private.invalid/token"])
          }))
      try await fileVersionsWait { await gate.hasEntered() }
      model.invalidate()
      await gate.release(true)
      await old?.value
      XCTAssertEqual(model.phase, .unavailable)
      XCTAssertNil(model.listing)
      XCTAssertNil(model.failure)
    }

    func testUnavailableForeignAndUnknownErrorsAreNotEmptySuccess() async throws {
      let h = FileVersionsTestHarness()
      let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      let changes = PassthroughSubject<Void, Never>()
      let model = FileVersionsController()
      XCTAssertNil(
        model.load(
          using: FileVersionsServices(
            context: context, current: { false }, invalidations: changes.eraseToAnyPublisher(),
            list: {
              XCTFail("Unavailable source reached service")
              return h.listing()
            })))
      XCTAssertEqual(model.phase, .unavailable)
      let operations: [@MainActor () async throws -> FileVersionListing] = [
        { throw FileVersionsError.unavailable },
        { h.listing(item: h.file(etag: "\"foreign\"")) },
        { throw URLError(.badURL) },
      ]
      for operation in operations {
        await model.load(
          using: FileVersionsServices(
            context: context, current: { true }, invalidations: changes.eraseToAnyPublisher(),
            list: operation))?.value
        XCTAssertEqual(model.phase, .failed)
        XCTAssertNil(model.listing)
        XCTAssertNotNil(model.failure)
      }
      XCTAssertEqual(
        model.failure,
        "Version history could not be checked. Check your connection and account, then refresh.")
    }

    func testLostAdmissionAfterNoncooperativeCompletionIsUnavailable() async throws {
      let h = FileVersionsTestHarness()
      let context = try XCTUnwrap(h.store.fileVersionsContext(for: h.item))
      let changes = PassthroughSubject<Void, Never>()
      let model = FileVersionsController()
      let gate = FileVersionsTestGate<FileVersionListing>()
      let admission = FileVersionsTestAdmission()
      let work = model.load(
        using: FileVersionsServices(
          context: context, current: { admission.current },
          invalidations: changes.eraseToAnyPublisher(),
          list: { await gate.value() }))
      try await fileVersionsWait { await gate.hasEntered() }
      admission.current = false
      await gate.release(h.listing())
      await work?.value
      XCTAssertEqual(model.phase, .unavailable)
      XCTAssertNil(model.listing)
      XCTAssertNil(model.failure)
    }
  }

  @MainActor
  private final class FileVersionsTestAdmission {
    var current = true
  }
#endif
