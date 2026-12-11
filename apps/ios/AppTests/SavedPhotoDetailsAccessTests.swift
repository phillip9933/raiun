import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class SavedPhotoDetailsAccessTests: XCTestCase {
  func testMatchesOnlyTheExactAccountSpaceAndStrongSourceVersion() throws {
    let server = try XCTUnwrap(URL(string: "https://example.invalid"))
    let folder = server.appendingPathComponent("photos", isDirectory: true)
    let account = SavedAccount(id: "account", server: server, username: "test", displayName: "Test")
    let session = AccountSearchContext(account: account, generation: UUID())
    let space = CloudSpace(id: "space", name: "Test", davRoot: folder, rootItemID: "root")
    func photo(_ etag: String?, folder: URL) -> CloudItem {
      CloudItem(
        id: "file", name: "photo.jpg", url: folder.appendingPathComponent("photo.jpg"),
        isFolder: false, size: 1_000, modifiedAt: nil, etag: etag)
    }
    let item = photo("\"current\"", folder: folder)
    let source = FileVersionsContext(session: session, space: space, folder: folder, item: item)
    let exact = OfflineRecord(accountID: account.id, item: item, spaceID: space.id)
    XCTAssertTrue(SavedPhotoDetailsAccess.matches(exact, source: source))

    let mismatches = [
      OfflineRecord(accountID: "another", item: item, spaceID: space.id),
      OfflineRecord(accountID: account.id, item: item, spaceID: "another"),
      OfflineRecord(
        accountID: account.id, item: photo("\"old\"", folder: folder), spaceID: space.id),
      OfflineRecord(accountID: account.id, item: photo(nil, folder: folder), spaceID: space.id),
      OfflineRecord(
        accountID: account.id, item: photo("\"current\"", folder: server), spaceID: space.id),
    ]
    for record in mismatches {
      XCTAssertFalse(SavedPhotoDetailsAccess.matches(record, source: source))
    }
  }
}
