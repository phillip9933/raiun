#if DEBUG
  import Combine
  import Foundation
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  final class GuestPermissionsControllerTests: XCTestCase {
    func testRealParsedLoadedAndEmptyRefreshReplacePriorRows() async throws {
      let h = GuestPermissionsHarness()
      let context = try h.context()
      let model = GuestPermissionsController()
      await model.load(using: h.services(context: context, list: { try await h.listing() }))?.value
      XCTAssertEqual(model.phase, .loaded)
      XCTAssertEqual(model.listing?.guests.count, 1)
      XCTAssertFalse(model.busy)
      let gate = FileVersionsTestGate<GuestPermissionsListing>()
      let refresh = model.load(using: h.services(context: context, list: { await gate.value() }))
      XCTAssertNil(model.listing)
      XCTAssertTrue(model.busy)
      try await fileVersionsWait { await gate.hasEntered() }
      await gate.release(try await h.listing(empty: true))
      await refresh?.value
      XCTAssertEqual(model.phase, .loaded)
      XCTAssertTrue(model.listing?.guests.isEmpty == true)
      XCTAssertNil(model.failure)
    }

    func testCancelRetainsBusyUntilActualTaskSettlesAndCannotReviveOldRows() async throws {
      let h = GuestPermissionsHarness()
      let context = try h.context()
      let model = GuestPermissionsController()
      let gate = FileVersionsTestGate<GuestPermissionsListing>()
      let old = model.load(using: h.services(context: context, list: { await gate.value() }))
      try await fileVersionsWait { await gate.hasEntered() }
      model.cancel()
      XCTAssertEqual(model.phase, .cancelled)
      XCTAssertTrue(model.busy)
      XCTAssertNil(model.listing)
      XCTAssertNil(
        model.load(
          using: h.services(
            context: context,
            list: {
              XCTFail("A second check cannot begin while cancelled work remains active")
              return try await h.listing()
            })))
      await gate.release(try await h.listing())
      await old?.value
      XCTAssertFalse(model.busy)
      XCTAssertNil(model.listing)
      XCTAssertEqual(model.phase, .cancelled)
      await model.load(
        using: h.services(context: context, list: { try await h.listing(empty: true) }))?.value
      XCTAssertEqual(model.phase, .loaded)
      XCTAssertTrue(model.listing?.guests.isEmpty == true)
    }

    func testStorePublicationClearsRowsSynchronouslyAndContextCannotBeReadmitted() async throws {
      let h = GuestPermissionsHarness()
      let context = try h.context()
      let model = GuestPermissionsController()
      await model.load(using: h.services(context: context, list: { try await h.listing() }))?.value
      XCTAssertNotNil(model.listing)
      h.store.publishRelocationItems([], generation: h.store.contextGeneration)
      XCTAssertNil(model.listing)
      XCTAssertNil(model.failure)
      XCTAssertEqual(model.phase, .unavailable)
      h.store.adoptUITest(
        account: h.data.account, space: h.data.space, items: [h.data.item], sampleMode: false)
      XCTAssertNil(
        model.load(
          using: h.services(
            context: context,
            list: {
              XCTFail("An invalidated presentation cannot restart under a restored context")
              return try await h.listing()
            })))
    }

    func testLateErrorAfterInvalidationStaysHiddenThroughDrain() async throws {
      let h = GuestPermissionsHarness()
      let context = try h.context()
      let model = GuestPermissionsController()
      let gate = FileVersionsTestGate<Bool>()
      let work = model.load(
        using: h.services(
          context: context,
          list: {
            _ = await gate.value()
            throw NSError(
              domain: "SyntheticPrivateError", code: 1,
              userInfo: [NSLocalizedDescriptionKey: "https://private.invalid/token"])
          }))
      try await fileVersionsWait { await gate.hasEntered() }
      model.invalidate()
      XCTAssertTrue(model.busy)
      XCTAssertNil(model.listing)
      await gate.release(true)
      await model.drain()
      await work?.value
      XCTAssertFalse(model.busy)
      XCTAssertEqual(model.phase, .unavailable)
      XCTAssertNil(model.failure)
    }

    func testCompetingOperationAndSynchronousInvalidationRefuseBeforeService() async throws {
      let h = GuestPermissionsHarness()
      let context = try h.context()
      let model = GuestPermissionsController()
      XCTAssertNil(
        model.load(
          using: h.services(
            context: context, canBegin: { false },
            list: {
              XCTFail("Competing sharing operation must stop before inventory")
              return try await h.listing()
            })))
      let observer = model.objectWillChange.sink { if model.busy { model.invalidate() } }
      defer { observer.cancel() }
      let work = model.load(
        using: h.services(
          context: context,
          list: {
            XCTFail("Synchronous invalidation must cancel before service entry")
            return try await h.listing()
          }))
      await work?.value
      XCTAssertEqual(model.phase, .unavailable)
      XCTAssertFalse(model.busy)
      XCTAssertNil(model.listing)
      XCTAssertNil(model.failure)
    }

    func testWrongTargetFailureIsSafeAndRetryDoesNotExposePriorRows() async throws {
      let h = GuestPermissionsHarness()
      let context = try h.context()
      let valid = try await h.listing()
      let model = GuestPermissionsController()
      let foreign = GuestPermissionsListing(
        accountID: "other", server: valid.server, space: valid.space, item: valid.item,
        guests: valid.guests, roles: valid.roles)
      await model.load(using: h.services(context: context, list: { foreign }))?.value
      XCTAssertEqual(model.phase, .failed)
      XCTAssertNil(model.listing)
      XCTAssertNotNil(model.failure)
      XCTAssertFalse(model.failure?.contains("private.invalid") == true)
      await model.load(
        using: h.services(context: context, list: { throw ItemSharingError.unsupported }))?.value
      XCTAssertEqual(model.phase, .failed)
      XCTAssertEqual(model.failure, "Guest invitations are unavailable or disabled on this server.")
      XCTAssertNil(model.listing)
    }

    func testTerminalPublicationCannotClearReentrantlyStartedCheck() async throws {
      let h = GuestPermissionsHarness()
      let context = try h.context()
      let model = GuestPermissionsController()
      let gate = FileVersionsTestGate<GuestPermissionsListing>()
      var began = false
      var restarted = false
      var next: Task<Void, Never>?
      let observer = model.objectWillChange.sink {
        if model.busy { began = true }
        if began && !model.busy && !restarted {
          restarted = true
          next = model.load(using: h.services(context: context, list: { await gate.value() }))
        }
      }
      defer { observer.cancel() }
      await model.load(using: h.services(context: context, list: { try await h.listing() }))?.value
      try await fileVersionsWait { await gate.hasEntered() }
      XCTAssertTrue(restarted)
      XCTAssertTrue(model.busy)
      XCTAssertEqual(model.phase, .loading)
      XCTAssertNil(model.listing)
      await gate.release(try await h.listing(empty: true))
      await next?.value
      XCTAssertFalse(model.busy)
      XCTAssertTrue(model.listing?.guests.isEmpty == true)
    }
  }
#endif
