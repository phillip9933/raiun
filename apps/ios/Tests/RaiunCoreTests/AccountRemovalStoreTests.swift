import Foundation
import XCTest
@testable import RaiunCore

private struct JournalAccount: Codable, Identifiable, Equatable {
    let id: String
}

private enum SimulatedInterruption: Error {
    case write, credential
}

private final class JournalFixture {
    var data: Data?
    var credentials: Set<String> = ["first", "second"]
    var writeCount = 0
    var failWrite: Int?
    var failCredential = false
    var deletions: [String] = []

    init() throws {
        data = try JSONEncoder().encode([JournalAccount(id: "first"), JournalAccount(id: "second")])
    }

    var store: AccountRemovalStore<JournalAccount> {
        AccountRemovalStore(load: { self.data }, save: { data in
            self.writeCount += 1
            if self.writeCount == self.failWrite { throw SimulatedInterruption.write }
            self.data = data
        }, deleteCredential: { accountID in
            self.deletions.append(accountID)
            if self.failCredential { throw SimulatedInterruption.credential }
            self.credentials.remove(accountID)
        })
    }
}

final class AccountRemovalStoreTests: XCTestCase {
    func testFailedIntentWriteDoesNotDeleteCredentialOrMetadata() throws {
        let fixture = try JournalFixture()
        fixture.failWrite = 1
        XCTAssertThrowsError(try fixture.store.remove(accountID: "first"))
        XCTAssertTrue(fixture.credentials.contains("first"))
        XCTAssertTrue(fixture.deletions.isEmpty)
        XCTAssertTrue(try fixture.store.permitsCredentialAccess(accountID: "first"))
        XCTAssertEqual(try fixture.store.read().map(\.id), ["first", "second"])
    }

    func testCredentialFailureLeavesDurableTombstoneAndRelaunchReplaysIt() throws {
        let fixture = try JournalFixture()
        fixture.failCredential = true
        XCTAssertThrowsError(try fixture.store.remove(accountID: "first"))
        XCTAssertTrue(fixture.credentials.contains("first"))
        XCTAssertFalse(try fixture.store.permitsCredentialAccess(accountID: "first"))
        XCTAssertFalse(try fixture.store.permitsCredentialSave(accountID: "first"))
        XCTAssertTrue(try fixture.store.permitsCredentialAccess(accountID: "second"))
        XCTAssertThrowsError(try fixture.store.write([JournalAccount(id: "first")]))
        XCTAssertThrowsError(try fixture.store.read())
        fixture.failCredential = false
        // A fresh value reloads only the last durable state, like process relaunch.
        XCTAssertEqual(try fixture.store.read().map(\.id), ["second"])
        XCTAssertFalse(fixture.credentials.contains("first"))
        XCTAssertTrue(fixture.credentials.contains("second"))
        XCTAssertFalse(try fixture.store.permitsCredentialAccess(accountID: "first"))
    }

    func testCrashAfterCredentialDeletionReplaysMissingCredentialSafely() throws {
        let fixture = try JournalFixture()
        fixture.failWrite = 2
        XCTAssertThrowsError(try fixture.store.remove(accountID: "first"))
        XCTAssertFalse(fixture.credentials.contains("first"))
        XCTAssertFalse(try fixture.store.permitsCredentialAccess(accountID: "first"))
        fixture.failWrite = nil
        XCTAssertEqual(try fixture.store.read().map(\.id), ["second"])
        XCTAssertEqual(fixture.deletions, ["first", "first"])
        XCTAssertFalse(try fixture.store.permitsCredentialSave(accountID: ""))
    }

    func testRepeatedRemovalAndLegacyMetadataRemainCompatible() throws {
        let fixture = try JournalFixture()
        XCTAssertEqual(try fixture.store.read().map(\.id), ["first", "second"])
        XCTAssertEqual(try fixture.store.remove(accountID: "first").map(\.id), ["second"])
        XCTAssertEqual(try fixture.store.remove(accountID: "first").map(\.id), ["second"])
        XCTAssertEqual(try fixture.store.read().map(\.id), ["second"])
        XCTAssertFalse(try fixture.store.permitsCredentialAccess(accountID: "missing"))
    }

    func testMalformedOrUnsupportedStateNeverGrantsCredentialAccess() throws {
        let fixture = try JournalFixture()
        let invalidStates = [
            #"{"version":2,"accounts":[{"id":"first"}],"pendingRemovalIDs":[]}"#,
            #"{"version":1,"accounts":[{"id":"first"}],"pendingRemovalIDs":["first"]}"#,
            #"[{"id":"first"},{"id":"first"}]"#,
            "invalid"
        ]
        for state in invalidStates {
            fixture.data = Data(state.utf8)
            XCTAssertThrowsError(try fixture.store.permitsCredentialAccess(accountID: "first"))
            XCTAssertThrowsError(try fixture.store.read())
        }
        XCTAssertTrue(fixture.deletions.isEmpty)
    }
}
