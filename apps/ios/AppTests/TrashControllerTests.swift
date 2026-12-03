#if DEBUG
  import Combine
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class TrashControllerTests: XCTestCase {
    func testSuccessEmptyAndExplicitRefreshClearPriorRows() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let model = TrashController()
      let changes = PassthroughSubject<Void, Never>()
      let services = TrashServices(
        context: context, current: { true }, invalidations: changes.eraseToAnyPublisher(),
        inventory: { h.listing(entries: [h.entry()]) })
      await model.load(using: services)?.value
      XCTAssertEqual(model.phase, .loaded)
      XCTAssertEqual(model.listing?.entries.count, 1)
      let gate = TrashTestGate<TrashListing>()
      let refresh = model.load(
        using: TrashServices(
          context: context, current: { true }, invalidations: changes.eraseToAnyPublisher(),
          inventory: { await gate.value() }))
      XCTAssertEqual(model.phase, .loading)
      XCTAssertNil(model.listing)
      try await trashWait { await gate.hasEntered() }
      await gate.release(h.listing())
      await refresh?.value
      XCTAssertEqual(model.phase, .loaded)
      XCTAssertTrue(model.listing?.entries.isEmpty == true)
      XCTAssertNil(model.failure)
    }

    func testAppStorePublicationClearsImmediatelyBeforeAccountChange() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let model = TrashController()
      let real = try h.store.trashServices(context: context)
      await model.load(
        using: TrashServices(
          context: context, current: real.current, invalidations: real.invalidations,
          inventory: { h.listing(entries: [h.entry()]) }))?.value
      XCTAssertEqual(model.listing?.entries.count, 1)
      h.store.adoptUITest(account: h.otherAccount, space: h.space, items: [], sampleMode: true)
      // No await: metadata must disappear synchronously with invalidation.
      XCTAssertEqual(model.phase, .unavailable)
      XCTAssertNil(model.listing)
      XCTAssertNil(model.failure)
    }

    func testLateResultAfterInvalidationCannotPublishAndDoesNotRestoreAccount() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let model = TrashController()
      let real = try h.store.trashServices(context: context)
      let gate = TrashTestGate<TrashListing>()
      let load = model.load(
        using: TrashServices(
          context: context, current: real.current, invalidations: real.invalidations,
          inventory: { await gate.value() }))
      try await trashWait { await gate.hasEntered() }
      h.store.adoptUITest(account: h.otherAccount, space: h.space, items: [], sampleMode: true)
      XCTAssertEqual(model.phase, .unavailable)
      await gate.release(h.listing(entries: [h.entry()]))
      await load?.value
      XCTAssertNil(model.listing)
      XCTAssertNil(model.failure)
      XCTAssertEqual(model.phase, .unavailable)
      XCTAssertEqual(h.store.selectedAccount, h.otherAccount)
    }

    func testCancelledOldCompletionCannotClearNewLoadOrOverwriteItsResult() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let model = TrashController()
      let changes = PassthroughSubject<Void, Never>()
      let first = TrashTestGate<TrashListing>()
      let second = TrashTestGate<TrashListing>()
      let old = model.load(
        using: TrashServices(
          context: context, current: { true }, invalidations: changes.eraseToAnyPublisher(),
          inventory: { await first.value() }))
      try await trashWait { await first.hasEntered() }
      XCTAssertNil(
        model.load(
          using: TrashServices(
            context: context, current: { true }, invalidations: changes.eraseToAnyPublisher(),
            inventory: {
              XCTFail("Concurrent duplicate load")
              return h.listing()
            })))
      model.cancel()
      XCTAssertEqual(model.phase, .cancelled)
      XCTAssertNil(model.listing)
      let new = model.load(
        using: TrashServices(
          context: context, current: { true }, invalidations: changes.eraseToAnyPublisher(),
          inventory: { await second.value() }))
      try await trashWait { await second.hasEntered() }
      await first.release(h.listing(entries: [h.entry()]))
      await old?.value
      XCTAssertEqual(model.phase, .loading)
      XCTAssertNil(model.listing)
      await second.release(h.listing())
      await new?.value
      XCTAssertEqual(model.phase, .loaded)
      XCTAssertTrue(model.listing?.entries.isEmpty == true)
    }

    func testLateErrorAfterInvalidationIsDiscardedAndUnknownErrorsAreSanitized() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let model = TrashController()
      let changes = PassthroughSubject<Void, Never>()
      let gate = TrashTestGate<Bool>()
      let load = model.load(
        using: TrashServices(
          context: context, current: { true }, invalidations: changes.eraseToAnyPublisher(),
          inventory: {
            _ = await gate.value()
            throw NSError(
              domain: "SyntheticPrivateError", code: 1,
              userInfo: [NSLocalizedDescriptionKey: "https://private.invalid/token"])
          }))
      try await trashWait { await gate.hasEntered() }
      model.invalidate()
      await gate.release(true)
      await load?.value
      XCTAssertEqual(model.phase, .unavailable)
      XCTAssertNil(model.failure)
      await model.load(
        using: TrashServices(
          context: context, current: { true }, invalidations: changes.eraseToAnyPublisher(),
          inventory: { throw URLError(.badURL) }))?.value
      XCTAssertEqual(model.phase, .failed)
      XCTAssertEqual(
        model.failure,
        "Deleted files could not be checked. Check your connection and account, then refresh.")
      XCTAssertNil(model.listing)
    }

    func testUnavailableAndForeignResultsNeverAppearAsEmptySuccess() async throws {
      let h = TrashTestHarness()
      let context = try XCTUnwrap(h.store.trashContext())
      let changes = PassthroughSubject<Void, Never>()
      let model = TrashController()
      XCTAssertNil(
        model.load(
          using: TrashServices(
            context: context, current: { false }, invalidations: changes.eraseToAnyPublisher(),
            inventory: {
              XCTFail("Unavailable context must not load")
              return h.listing()
            })))
      XCTAssertEqual(model.phase, .unavailable)
      let operations: [@MainActor () async throws -> TrashListing] = [
        { throw TrashInventoryError.unsupported },
        { h.listing(entries: [h.entry(spaceID: "other")]) },
      ]
      for operation in operations {
        await model.load(
          using: TrashServices(
            context: context, current: { true }, invalidations: changes.eraseToAnyPublisher(),
            inventory: operation))?.value
        XCTAssertEqual(model.phase, .failed)
        XCTAssertNotNil(model.failure)
        XCTAssertNil(model.listing)
      }
    }
  }
#endif
