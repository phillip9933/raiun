import Foundation
import XCTest

@testable import Raiun

@MainActor
final class IncomingNoteTests: XCTestCase {
  func testRequestIsWindowLocalAndConsumedOnce() async throws {
    let window = IncomingNote()
    let other = IncomingNote()
    let url = URL(fileURLWithPath: "/private/test/Field notes.OCNOTE")
    window.receive(url)
    let id = try XCTUnwrap(window.pendingID)
    XCTAssertNil(other.take(id))
    XCTAssertEqual(window.take(id), url)
    XCTAssertNil(window.take(id))
  }

  func testNextNoteCanBeClaimedAfterTheFirstEditorCloses() async throws {
    let window = IncomingNote()
    let now = ContinuousClock.Instant.now
    let first = URL(fileURLWithPath: "/private/test/first.ocnote")
    let next = URL(fileURLWithPath: "/private/test/second.ocnote")
    window.receive(first, now: now)
    let opened = try XCTUnwrap(window.pendingID)
    XCTAssertEqual(window.take(opened, now: now), first)
    window.receive(next, now: now)
    let queued = try XCTUnwrap(window.pendingID)
    XCTAssertNil(window.take(opened))
    XCTAssertEqual(window.take(queued, now: now.advanced(by: .seconds(10))), next)
    XCTAssertNil(window.take(queued))
  }

  func testReplacementCancellationAndExpiry() async throws {
    let window = IncomingNote()
    let now = ContinuousClock.Instant.now
    let url = URL(fileURLWithPath: "/private/test/draft.ocnote")
    window.receive(url, now: now)
    let stale = try XCTUnwrap(window.pendingID)
    window.receive(url, now: now)
    let latest = try XCTUnwrap(window.pendingID)
    XCTAssertNil(window.take(stale, now: now))
    XCTAssertNil(window.take(latest, now: now.advanced(by: .seconds(30))))
    window.receive(url)
    let cancelled = try XCTUnwrap(window.pendingID)
    window.cancel()
    XCTAssertNil(window.take(cancelled))
  }

  func testOnlyLocalNoteFilesCanWaitForUnlock() async throws {
    let window = IncomingNote()
    for address in [
      "https://cloud.example.test/file.ocnote", "app.raiun.ios:/oauth",
      "file:///tmp/sample.ocnote?token=test", "file:///tmp/document.json",
      "file:///tmp/not%2Fa%2Fgrant.ocnote", "file://external/local.ocnote",
    ] {
      window.receive(try XCTUnwrap(URL(string: address)))
      XCTAssertNil(window.pendingID)
    }
  }
}
