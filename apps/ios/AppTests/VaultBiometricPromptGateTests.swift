import XCTest

@testable import Raiun

@MainActor
final class VaultBiometricPromptGateTests: XCTestCase {
  func testExplicitOwnerInactiveResumeAllowsOneSynchronousConsumption() async throws {
    let (owner, _) = scenes()
    let presentation = UUID()
    let gate = VaultBiometricPromptGate()
    let request = try XCTUnwrap(
      gate.begin(presentationID: presentation, ownerScene: owner, ownerState: .active))
    XCTAssertTrue(gate.isPending(request))

    gate.sceneChanged(.inactive, in: owner)
    gate.sceneChanged(.inactive, in: owner)
    XCTAssertTrue(gate.isPending(request))
    gate.sceneChanged(.active, in: owner)
    gate.sceneChanged(.active, in: owner)

    let used = try XCTUnwrap(
      gate.consume(
        request, presentationID: presentation, ownerScene: owner, ownerIsActive: true
      ) { "key-used-once" })
    XCTAssertEqual(used, "key-used-once")
    XCTAssertFalse(gate.isPending(request))
    XCTAssertNil(
      gate.consume(
        request, presentationID: presentation, ownerScene: owner, ownerIsActive: true
      ) {
        XCTFail("A consumed request ran twice")
        return "replayed"
      })
  }

  func testCompletionWhileInactiveFailsClosed() async throws {
    let (owner, _) = scenes()
    let presentation = UUID()
    let gate = VaultBiometricPromptGate()
    let request = try XCTUnwrap(
      gate.begin(presentationID: presentation, ownerScene: owner, ownerState: .active))
    gate.sceneChanged(.inactive, in: owner)

    XCTAssertNil(
      gate.consume(
        request, presentationID: presentation, ownerScene: owner, ownerIsActive: false
      ) {
        XCTFail("Inactive completion was consumed")
        return "rejected"
      })
    gate.sceneChanged(.active, in: owner)
    XCTAssertNil(
      gate.consume(
        request, presentationID: presentation, ownerScene: owner, ownerIsActive: true
      ) {
        XCTFail("Rejected completion was replayed")
        return "replayed"
      })
  }

  func testBackgroundSecondCycleAndOtherSceneEventsRejectRequest() async throws {
    let (owner, other) = scenes()
    for interruption in ["background", "second-cycle", "other-scene"] {
      let gate = VaultBiometricPromptGate()
      let presentation = UUID()
      let request = try XCTUnwrap(
        gate.begin(presentationID: presentation, ownerScene: owner, ownerState: .active))
      gate.sceneChanged(.inactive, in: owner)
      XCTAssertTrue(gate.isPending(request))
      switch interruption {
      case "background":
        gate.sceneChanged(.background, in: owner)
      case "second-cycle":
        gate.sceneChanged(.active, in: owner)
        gate.sceneChanged(.inactive, in: owner)
      case "other-scene":
        gate.sceneChanged(.active, in: other)
      default:
        XCTFail("Unexpected fixture")
      }
      gate.sceneChanged(.active, in: owner)
      XCTAssertNil(
        gate.consume(
          request, presentationID: presentation, ownerScene: owner, ownerIsActive: true
        ) {
          XCTFail("Invalidated request was consumed")
          return "replayed"
        }, interruption)
    }
  }

  func testRequestBindsPresentationAndOwnerAndCancellationIsFinal() async throws {
    let (owner, other) = scenes()
    let presentation = UUID()
    let gate = VaultBiometricPromptGate()
    let request = try XCTUnwrap(
      gate.begin(presentationID: presentation, ownerScene: owner, ownerState: .active))
    XCTAssertNil(gate.begin(presentationID: UUID(), ownerScene: owner, ownerState: .active))

    XCTAssertNil(
      gate.consume(
        request, presentationID: UUID(), ownerScene: owner, ownerIsActive: true
      ) {
        XCTFail("Mismatched presentation was consumed")
        return "wrong-presentation"
      })
    XCTAssertNil(
      gate.consume(
        request, presentationID: presentation, ownerScene: other, ownerIsActive: true
      ) {
        XCTFail("Mismatched scene was consumed")
        return "wrong-scene"
      })
    gate.cancel(request)
    XCTAssertNil(
      gate.consume(
        request, presentationID: presentation, ownerScene: owner, ownerIsActive: true
      ) {
        XCTFail("Cancelled request was consumed")
        return "cancelled"
      })
    XCTAssertFalse(gate.isPending(request))
  }

  func testBeginRequiresActiveOwnerScene() async throws {
    let (owner, _) = scenes()
    let gate = VaultBiometricPromptGate()
    XCTAssertNil(gate.begin(presentationID: UUID(), ownerScene: owner, ownerState: .inactive))
    XCTAssertNil(gate.begin(presentationID: UUID(), ownerScene: owner, ownerState: .background))
  }

  private func scenes() -> (AppLockSceneState.ID, AppLockSceneState.ID) {
    var state = AppLockSceneState()
    let owner = state.register(.active)
    let other = state.register(.active)
    return (owner, other)
  }
}
