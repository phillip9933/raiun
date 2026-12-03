#if DEBUG
  import Foundation
  import RaiunCore
  import XCTest

  @testable import Raiun

  @MainActor
  final class PublicLinkDraftProbeTests: XCTestCase {
    func testEveryFlagAndExactSyntheticContextAreRequired() {
      let flags = ["--ui-testing", "--ui-public-links", "--ui-public-link-draft-probe"]
      func admitted(
        _ arguments: [String], account: SavedAccount = UITestFiles.account,
        space: CloudSpace = UITestFiles.space, item: CloudItem = UITestFiles.items[2]
      ) -> Bool {
        PublicLinksUITestFixture.allowsDraftProbe(
          arguments: arguments, account: account, space: space, item: item)
      }
      XCTAssertTrue(admitted(flags))
      for flag in flags { XCTAssertFalse(admitted(flags.filter { $0 != flag })) }
      let other = SavedAccount(
        id: UITestFiles.account.id, server: URL(string: "https://other.example.invalid")!,
        username: "other", displayName: "Other")
      XCTAssertFalse(admitted(flags, account: other))
      let otherSpace = CloudSpace(
        id: "other", name: "Other", davRoot: UITestFiles.root, rootItemID: "other")
      XCTAssertFalse(admitted(flags, space: otherSpace))
      XCTAssertFalse(admitted(flags, item: UITestFiles.items[0]))
    }

    func testRepeatedComparisonBitsDoNotRecordCharacterCountsAndEventLimitStopsWrites() throws {
      let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      addTeardownBlock { try FileManager.default.removeItem(at: file) }
      let trace = PublicLinkDraftTrace(destination: file)
      let noMatch = PublicLinkDraftComparison(
        nameMatchesExpected: false, passwordMatchesExpected: false, passwordIsEmpty: true)
      for _ in 0..<100 { trace.record(.bindingComparisonChanged, comparison: noMatch) }
      let first = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
      XCTAssertEqual((first["events"] as? [[String: Any]])?.count, 1)
      let nonemptyMismatch = PublicLinkDraftComparison(
        nameMatchesExpected: false, passwordMatchesExpected: false, passwordIsEmpty: false)
      for _ in 0..<100 {
        trace.record(.bindingComparisonChanged, comparison: nonemptyMismatch)
      }
      let changed = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
      let changedEvents = try XCTUnwrap(changed["events"] as? [[String: Any]])
      XCTAssertEqual(changed["schema"] as? Int, 2)
      XCTAssertEqual(changedEvents.count, 2)
      let changedBits = try XCTUnwrap(changedEvents.last?["comparison"] as? [String: Bool])
      XCTAssertEqual(
        Set(changedBits.keys),
        ["nameMatchesExpected", "passwordMatchesExpected", "passwordIsEmpty"])
      XCTAssertEqual(changedBits["passwordMatchesExpected"], false)
      XCTAssertEqual(changedBits["passwordIsEmpty"], false)
      for index in 0..<40 {
        trace.record(
          .bindingComparisonChanged,
          comparison: PublicLinkDraftComparison(
            nameMatchesExpected: true, passwordMatchesExpected: index.isMultiple(of: 2),
            passwordIsEmpty: false))
      }
      let data = try Data(contentsOf: file)
      let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
      XCTAssertEqual((payload["events"] as? [[String: Any]])?.count, 32)
      XCTAssertEqual(payload["atEventLimit"] as? Bool, true)
      XCTAssertLessThanOrEqual(data.count, 16_384)
      trace.record(.createRequested, comparison: noMatch)
      XCTAssertEqual(try Data(contentsOf: file), data)
    }
  }
#endif
