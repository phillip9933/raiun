import XCTest

@testable import Raiun

final class BrowserHomeLayoutTests: XCTestCase {
  func testDefaultsRetainPersonalStartupAndShowEverySection() {
    for stored in ["", "invalid", "2|1|favorites", "1|invalid|favorites"] {
      let layout = BrowserHomeLayout(stored: stored)
      XCTAssertFalse(layout.startOnHome)
      XCTAssertEqual(layout.sections, [.quickAccess, .recents, .favorites, .backups, .storage])
    }
  }

  func testReadingAnOrderedSubsetIgnoresUnknownAndRepeatedSections() {
    let layout = BrowserHomeLayout(stored: "1|1|favorites,unknown,storage,favorites")
    XCTAssertTrue(layout.startOnHome)
    XCTAssertEqual(layout.sections, [.favorites, .storage])
    XCTAssertEqual(layout.stored, "1|1|favorites,storage")
    XCTAssertEqual(BrowserHomeLayout(stored: layout.stored), layout)
  }

  func testUnreadableSectionsRetainAUsableHomeLayout() {
    let layout = BrowserHomeLayout(stored: "1|1|unknown")
    XCTAssertTrue(layout.startOnHome)
    XCTAssertEqual(layout.sections, BrowserHomeSection.allCases)
  }

  func testDraftCannotHideLastSectionAndRestoredSectionsAppend() {
    let saved = BrowserHomeLayout(sections: [.recents, .favorites])
    var draft = saved
    draft.setVisible(.recents, false)
    draft.setVisible(.favorites, false)
    XCTAssertEqual(draft.sections, [.favorites])
    draft.setVisible(.storage, true)
    draft.setVisible(.recents, true)
    draft.setVisible(.storage, true)
    XCTAssertEqual(draft.sections, [.favorites, .storage, .recents])
    XCTAssertEqual(saved.sections, [.recents, .favorites])
  }

  func testReorderStaysWithinVisibleSections() {
    var layout = BrowserHomeLayout(sections: [.storage, .favorites, .quickAccess])
    layout.move(.storage, by: -1)
    layout.move(.recents, by: 1)
    layout.move(.quickAccess, by: Int.max)
    XCTAssertEqual(layout.sections, [.storage, .favorites, .quickAccess])
    layout.move(.favorites, by: -1)
    layout.move(.storage, by: 1)
    XCTAssertEqual(layout.sections, [.favorites, .quickAccess, .storage])
  }
}
