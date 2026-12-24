import Foundation
import RaiunCore
import XCTest

@testable import Raiun

@MainActor
final class PhotoBackupPagingJournalTests: XCTestCase {
  func testRepeatedPagesReachOverFiveHundredAssetsWithoutReplayingJournalSlots() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = UUID().uuidString
    let server = URL(string: "https://photos.example.test")!
    let original = server.appendingPathComponent("photo.jpg")
    func slot(_ identifier: String, journal: AutomaticBackupJournal) -> AutomaticBackupJournal.Slot
    {
      journal.slot(
        server: server, spaceID: "space", baseID: "folder", original: original,
        source: ["camera", identifier, "photo"], revision: ["unchanged"])
    }

    var inventory = (0..<529).map { "asset-\($0)" }
    let first = try PhotoBackupSchedulePage.select(
      count: inventory.count, after: nil, baseline: nil
    ) { inventory[$0] }
    let failed = inventory[try XCTUnwrap(first.first).index]
    let uncertain = inventory[try XCTUnwrap(first.last).index]
    let fresh = try AutomaticBackupJournal(library: root, accountID: owner)
    let reserved = try fresh.plan(slot(uncertain, journal: fresh), original: "photo.jpg")
    try fresh.reserve(reserved)
    let initialIDs = Set(inventory).subtracting([failed, uncertain])
    var next: PhotoBackupPageCursor?
    var uploaded = Set<String>()
    var generated = Set<String>()
    var addition: String?
    var reachedEnd = false
    for round in 0..<145 {
      if Task.isCancelled { throw CancellationError() }
      if round == 30 {
        let current = try XCTUnwrap(next)
        addition = try XCTUnwrap(
          (0..<300).map { "new-import-\($0)" }.first {
            try PhotoBackupPageCursor(identifier: $0) < current
          })
        inventory.append(try XCTUnwrap(addition))
        inventory.reverse()
      }
      let journal = try AutomaticBackupJournal(library: root, accountID: owner)
      let page = try PhotoBackupSchedulePage.select(
        count: inventory.count, after: next, baseline: nil
      ) { inventory[$0] }
      guard let initial = page.first else { return XCTFail("Lost the nonempty inventory") }
      if let next, initial.cursor <= next { reachedEnd = true }
      var last = try XCTUnwrap(page.last?.cursor)
      for row in page {
        let id = inventory[row.index]
        if id == failed {
          last = initial.cursor
          break
        }
        let identity = slot(id, journal: journal)
        do {
          if try !journal.needsUpload(identity) { continue }
        } catch AutomaticBackupJournal.Failure.uncertain {
          XCTAssertEqual(id, uncertain)
          continue
        }
        XCTAssertTrue(uploaded.insert(id).inserted)
        let attempt = try journal.plan(identity, original: "photo.jpg")
        XCTAssertTrue(generated.insert(attempt.filename).inserted)
        try journal.reserve(attempt)
        try journal.confirm(attempt)
      }
      next = last
    }
    XCTAssertTrue(reachedEnd)
    XCTAssertEqual(uploaded, initialIDs.union([try XCTUnwrap(addition)]))
    XCTAssertEqual(generated.count, uploaded.count)
    let journal = try AutomaticBackupJournal(library: root, accountID: owner)
    XCTAssertThrowsError(try journal.needsUpload(slot(uncertain, journal: journal)))
  }
}
