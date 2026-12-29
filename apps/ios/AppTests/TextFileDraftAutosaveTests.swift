import Foundation
import XCTest

@testable import Raiun

@MainActor
final class TextFileDraftAutosaveTests: XCTestCase {
  func testWaitingAutosaveDoesNotPersistEditsAfterClosePromptOpens() async throws {
    let request = UUID()
    var current: UUID? = request
    var saved = "previous draft"

    try await TextFileDraftAutosave.write(
      request: request, current: { current }, pause: { current = nil },
      save: { saved = "pending edits" })

    XCTAssertEqual(saved, "previous draft")
  }

  func testKeepingEditorOpenOnlyResumesAutosaveOnANewRequest() async throws {
    let request = UUID()
    let resumed = UUID()
    var current: UUID? = request
    var saves = 0

    try await TextFileDraftAutosave.write(
      request: request, current: { current },
      pause: {
        current = nil
        current = resumed
      },
      save: { saves += 1 })
    XCTAssertEqual(saves, 0)

    try await TextFileDraftAutosave.write(
      request: resumed, current: { current }, pause: {}, save: { saves += 1 })
    XCTAssertEqual(saves, 1)
  }

  func testEditingAgainInvalidatesAnOlderAutosave() async throws {
    let request = UUID()
    var current: UUID? = request

    try await TextFileDraftAutosave.write(
      request: request, current: { current }, pause: { current = UUID() },
      save: { XCTFail("Only the latest request can save the draft.") })
  }
}
