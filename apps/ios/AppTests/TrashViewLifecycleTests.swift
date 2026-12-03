#if DEBUG
  import Combine
  import SwiftUI
  import UIKit
  import XCTest
  @testable import Raiun
  @testable import RaiunCore

  @MainActor
  private final class TrashLifecycleScene: ObservableObject {
    @Published var phase: ScenePhase = .inactive
  }

  @MainActor
  private final class TrashLifecycleObservations {
    let inactive: XCTestExpectation
    let active: XCTestExpectation
    var inactiveTasks = 0
    var activeTasks = 0
    var serviceSelections = 0
    var inventories = 0

    init(inactive: XCTestExpectation, active: XCTestExpectation) {
      self.inactive = inactive
      self.active = active
    }

    func observed(_ phase: ScenePhase) {
      if phase == .inactive {
        inactiveTasks += 1
        inactive.fulfill()
      } else if phase == .active {
        activeTasks += 1
        active.fulfill()
      }
    }
  }

  @MainActor
  private struct SceneDrivenTrash: View {
    let content: TrashView
    @ObservedObject var scene: TrashLifecycleScene

    var body: some View { content.environment(\.scenePhase, scene.phase) }
  }

  @MainActor
  private final class TrashLifecycleWindow {
    let window: UIWindow
    private let previousKey: UIWindow?

    init(content: TrashView, sceneState: TrashLifecycleScene, store: AppStore) throws {
      let scene = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      previousKey = scene.windows.first { $0.isKeyWindow }
      window = UIWindow(windowScene: scene)
      window.frame = scene.coordinateSpace.bounds
      window.rootViewController = UIHostingController(
        rootView: SceneDrivenTrash(content: content, scene: sceneState).environmentObject(store))
      window.makeKeyAndVisible()
    }

    func close() {
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }
  }

  /// Actual SwiftUI task delivery with a controlled scene environment and real controller.
  /// This is not physical lifecycle, strict accessibility or live inventory acceptance.
  @MainActor
  final class TrashViewLifecycleTests: XCTestCase {
    func testInitialInactiveTaskLoadsOnceWhenActiveAndCancelRejectsLateInventory() async throws {
      let h = TrashTestHarness()
      h.store.adoptUITest(account: h.account, space: h.space, items: [], sampleMode: true)
      let context = try XCTUnwrap(h.store.trashContext())
      let controller = TrashController()
      let scene = TrashLifecycleScene()
      let observations = TrashLifecycleObservations(
        inactive: expectation(description: "Initial inactive task actually ran"),
        active: expectation(description: "Active task actually ran"))
      let entered = expectation(description: "Current inventory started")
      let gate = TrashTestGate<TrashListing>()
      let listing = h.listing(entries: [h.entry()])
      let view = TrashView(
        context: context, testController: controller,
        testServices: {
          observations.serviceSelections += 1
          return TrashServices(
            context: context, current: { h.store.trashContextIsCurrent(context) },
            invalidations: h.store.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            inventory: {
              observations.inventories += 1
              entered.fulfill()
              return await gate.value()
            })
        }, initialTaskObserved: observations.observed)
      let mounted = try TrashLifecycleWindow(content: view, sceneState: scene, store: h.store)
      defer {
        controller.invalidate()
        mounted.close()
        Task { await gate.release(listing) }
      }
      let inactive = await XCTWaiter().fulfillment(of: [observations.inactive], timeout: 5)
      XCTAssertEqual(inactive, .completed)
      XCTAssertEqual(controller.phase, .idle)
      XCTAssertEqual(observations.serviceSelections, 0)
      XCTAssertEqual(observations.inventories, 0)
      scene.phase = .active
      let active = await XCTWaiter().fulfillment(of: [observations.active, entered], timeout: 5)
      XCTAssertEqual(active, .completed)
      XCTAssertEqual(controller.phase, .loading)
      XCTAssertNil(controller.listing)
      XCTAssertEqual(observations.inactiveTasks, 1)
      XCTAssertEqual(observations.activeTasks, 1)
      XCTAssertEqual(observations.serviceSelections, 1)
      XCTAssertEqual(observations.inventories, 1)
      try await trashWait { await gate.hasEntered() }
      controller.cancel()
      await gate.release(listing)
      try await trashWait { await gate.observedCancellation() }
      XCTAssertEqual(controller.phase, .cancelled)
      XCTAssertNil(controller.listing)
      XCTAssertEqual(observations.inventories, 1)
      XCTAssertTrue(h.store.library.transfers.isEmpty)
      XCTAssertTrue(h.store.library.offline.isEmpty)
    }

    func testContextLostBeforeActivationNeverSelectsServicesOrPublishesInventory() async throws {
      let h = TrashTestHarness()
      h.store.adoptUITest(account: h.account, space: h.space, items: [], sampleMode: true)
      let context = try XCTUnwrap(h.store.trashContext())
      let controller = TrashController()
      let scene = TrashLifecycleScene()
      let observations = TrashLifecycleObservations(
        inactive: expectation(description: "Initial inactive task actually ran"),
        active: expectation(description: "Stale active task actually ran"))
      let view = TrashView(
        context: context, testController: controller,
        testServices: {
          observations.serviceSelections += 1
          return TrashServices(
            context: context, current: { h.store.trashContextIsCurrent(context) },
            invalidations: h.store.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            inventory: {
              observations.inventories += 1
              return h.listing()
            })
        }, initialTaskObserved: observations.observed)
      let mounted = try TrashLifecycleWindow(content: view, sceneState: scene, store: h.store)
      defer {
        controller.invalidate()
        mounted.close()
      }
      let inactive = await XCTWaiter().fulfillment(of: [observations.inactive], timeout: 5)
      XCTAssertEqual(inactive, .completed)
      h.store.adoptUITest(account: h.otherAccount, space: h.space, items: [], sampleMode: true)
      scene.phase = .active
      let active = await XCTWaiter().fulfillment(of: [observations.active], timeout: 5)
      XCTAssertEqual(active, .completed)
      XCTAssertEqual(controller.phase, .unavailable)
      XCTAssertNil(controller.listing)
      XCTAssertEqual(observations.serviceSelections, 0)
      XCTAssertEqual(observations.inventories, 0)
      XCTAssertEqual(h.store.selectedAccount, h.otherAccount)
      XCTAssertTrue(h.store.library.transfers.isEmpty)
      XCTAssertTrue(h.store.library.offline.isEmpty)
    }

    func testHostedServiceSelectionRefusesNonSampleStoreAndDifferentContext() async throws {
      for sampleMode in [false, true] {
        let h = TrashTestHarness()
        h.store.adoptUITest(account: h.account, space: h.space, items: [], sampleMode: sampleMode)
        let context = try XCTUnwrap(h.store.trashContext())
        let otherContext = try XCTUnwrap(h.store.trashContext())
        XCTAssertNotEqual(context.id, otherContext.id)
        let controller = TrashController()
        let scene = TrashLifecycleScene()
        let observations = TrashLifecycleObservations(
          inactive: expectation(description: "Guarded inactive task ran"),
          active: expectation(description: "Guarded active task ran"))
        let view = TrashView(
          context: context, testController: controller,
          testServices: {
            observations.serviceSelections += 1
            return TrashServices(
              context: otherContext, current: { h.store.trashContextIsCurrent(context) },
              invalidations: h.store.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
              inventory: {
                observations.inventories += 1
                return h.listing()
              })
          }, initialTaskObserved: observations.observed)
        let mounted = try TrashLifecycleWindow(content: view, sceneState: scene, store: h.store)
        defer {
          controller.invalidate()
          mounted.close()
        }
        let inactive = await XCTWaiter().fulfillment(of: [observations.inactive], timeout: 5)
        XCTAssertEqual(inactive, .completed)
        scene.phase = .active
        let active = await XCTWaiter().fulfillment(of: [observations.active], timeout: 5)
        XCTAssertEqual(active, .completed)
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertNil(controller.listing)
        XCTAssertEqual(observations.serviceSelections, sampleMode ? 1 : 0)
        XCTAssertEqual(observations.inventories, 0)
        XCTAssertTrue(h.store.library.transfers.isEmpty)
        XCTAssertTrue(h.store.library.offline.isEmpty)
      }
    }
  }
#endif
