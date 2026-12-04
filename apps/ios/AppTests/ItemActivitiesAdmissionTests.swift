#if DEBUG
  import XCTest

  @testable import Raiun

  @MainActor
  final class ItemActivitiesAdmissionTests: XCTestCase {
    func testSampleAndReplacedBrowserTargetsStopBeforeCredentialAccess() async throws {
      let fixture = FileVersionsTestHarness()
      fixture.store.adoptUITest(
        account: fixture.account, space: fixture.space, items: [fixture.item], sampleMode: true)
      let session = try XCTUnwrap(fixture.store.searchContext())
      let target = FileActionsTarget(
        session: session, space: fixture.space, folder: fixture.store.folder, item: fixture.item)
      XCTAssertTrue(target.isCurrent(in: fixture.store))
      do {
        _ = try await fixture.store.itemActivities(target)
        XCTFail("Sample activity reached credentials")
      } catch { XCTAssertTrue(error is CancellationError) }

      fixture.store.adoptUITest(
        account: fixture.account, space: fixture.space,
        items: [fixture.file(id: "replacement")], sampleMode: false)
      XCTAssertFalse(fixture.store.isUITest)
      XCTAssertFalse(target.isCurrent(in: fixture.store))
      do {
        _ = try await fixture.store.itemActivities(target)
        XCTFail("A replaced item reached credentials")
      } catch { XCTAssertTrue(error is CancellationError) }
    }
  }
#endif
