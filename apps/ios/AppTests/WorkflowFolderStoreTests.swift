import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class WorkflowFolderStoreTests: XCTestCase {
  @MainActor
  func testSeparateKeychainChoicesAndAccountRemoval() throws {
    let server = try XCTUnwrap(URL(string: "https://workflow.example.test"))
    let account = CloudAccount(id: UUID().uuidString, server: server, displayName: "Synthetic")
    let other = CloudAccount(id: UUID().uuidString, server: server, displayName: "Other")
    let space = CloudSpace(
      id: "space", name: "Personal", davRoot: server.appendingPathComponent("dav/spaces/space"),
      rootItemID: "root", isPersonal: true)
    let settings = WorkflowFolderStore()
    defer {
      XCTAssertNoThrow(try settings.removeAccount(account.id))
      XCTAssertNoThrow(try settings.removeAccount(other.id))
    }

    func binding(_ role: WorkflowFolderBinding.Role, account: CloudAccount, name: String) throws
      -> WorkflowFolderBinding
    {
      try WorkflowFolderBinding(
        role: role, account: account, space: space,
        folder: space.davRoot.appendingPathComponent(name), folderID: name)
    }

    let inbox = try binding(.inbox, account: account, name: "Incoming")
    let documents = try binding(.documents, account: account, name: "Documents")
    let otherInbox = try binding(.inbox, account: other, name: "Other Inbox")
    try settings.write(inbox, account: account)
    try settings.write(documents, account: account)
    try settings.write(otherInbox, account: other)
    let replacement = try binding(.inbox, account: account, name: "New Inbox")
    try settings.write(replacement, account: account)
    XCTAssertEqual(try settings.read(.inbox, account: account)?.id, replacement.id)
    XCTAssertEqual(try settings.read(.documents, account: account)?.id, documents.id)
    XCTAssertNil(try settings.read(.documents, account: other))

    try settings.removeAccount(account.id)
    XCTAssertNil(try settings.read(.inbox, account: account))
    XCTAssertNil(try settings.read(.documents, account: account))
    XCTAssertEqual(try settings.read(.inbox, account: other)?.id, otherInbox.id)
  }
}
