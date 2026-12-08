import Foundation
import XCTest

@testable import RaiunCore

@MainActor
private final class ProjectSpaceJournalStorageFixture {
  enum Interruption: Error { case read, write }
  var data: Data?
  var writes = 0
  var publishedSpace: CloudSpace?
  var readFails = false
  var writeFails = false

  func journal() -> ProjectSpaceCreationJournal {
    ProjectSpaceCreationJournal(
      load: {
        if self.readFails { throw Interruption.read }
        return self.data
      },
      save: {
        if self.writeFails { throw Interruption.write }
        self.writes += 1
        self.data = $0
      })
  }
}

private actor ProjectSpaceJournalDiscoveryTransport: HTTPTransport {
  let bodies: [String: String]
  private(set) var requests: [URLRequest] = []

  init(bodies: [String: String]) { self.bodies = bodies }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    guard request.httpMethod == "GET", let url = request.url, let body = bodies[url.path] else {
      throw CloudError.network
    }
    return HTTPResponse(status: 200, body: Data(body.utf8), url: url)
  }
}

final class ProjectSpaceCreationJournalTests: XCTestCase {
  private static let server = URL(string: "https://example.test/install")!
  private static let scope = ProjectSpaceCreationScope(
    accountID: "saved-id", server: server, username: "user-é")
  private static let account = CloudAccount(id: "saved-id", server: server, displayName: "Example")
  private static let subject = "graph-subject"
  private static let name = "Project Earth"

  private static func receipt(subject: String = ProjectSpaceCreationJournalTests.subject)
    -> ProjectSpaceCreationReceipt
  {
    ProjectSpaceCreationReceipt(
      space: CloudSpace(
        id: "storage$created", name: Self.name,
        davRoot: URL(string: "https://example.test/install/dav/spaces/storage$created")!,
        rootItemID: "storage$created", isProject: true),
      account: Self.account, graphUserID: subject)
  }

  @MainActor
  func testReloadIsReadOnlyAndNewSubjectCannotOverwriteExactSavedScope() async throws {
    let storage = ProjectSpaceJournalStorageFixture()
    let id = try storage.journal().begin(
      scope: Self.scope, graphUserID: Self.subject, name: Self.name)
    let relaunched = storage.journal()
    XCTAssertEqual(try relaunched.pending(for: Self.scope)?.attemptID, id)
    XCTAssertEqual(try relaunched.pending(for: Self.scope)?.graphUserID, Self.subject)
    XCTAssertEqual(try relaunched.pending(for: Self.scope)?.canVerifyByDiscovery, false)
    XCTAssertThrowsError(
      try relaunched.begin(scope: Self.scope, graphUserID: "different-subject", name: Self.name)
    ) { XCTAssertEqual($0 as? ProjectSpaceCreationJournalError, .pendingAttempt) }
    let differentBytes = ProjectSpaceCreationScope(
      accountID: Self.scope.accountID, server: Self.server, username: "user-e\u{301}")
    XCTAssertNil(try relaunched.pending(for: differentBytes))
    XCTAssertEqual(storage.writes, 1)
  }

  @MainActor
  func testManualRecoveryCanOnlyClearTheReviewedUnconfirmedAttempt() async throws {
    let storage = ProjectSpaceJournalStorageFixture()
    let journal = storage.journal()
    let reviewed = try journal.begin(scope: Self.scope, graphUserID: Self.subject, name: Self.name)
    try journal.clearUnconfirmedAfterReview(for: Self.scope, attemptID: reviewed)
    let next = try journal.begin(scope: Self.scope, graphUserID: Self.subject, name: Self.name)
    XCTAssertThrowsError(
      try journal.clearUnconfirmedAfterReview(for: Self.scope, attemptID: reviewed))
    XCTAssertEqual(try journal.pending(for: Self.scope)?.attemptID, next)
    try journal.recordAcknowledgement(Self.receipt(), for: Self.scope, attemptID: next)
    XCTAssertThrowsError(try journal.clearUnconfirmedAfterReview(for: Self.scope, attemptID: next))
    XCTAssertEqual(try journal.pending(for: Self.scope)?.attemptID, next)
  }

  @MainActor
  func testCompareAndSetRejectsStaleAttemptsAndInvalidAcknowledgements() async throws {
    let storage = ProjectSpaceJournalStorageFixture()
    let journal = storage.journal()
    let old = try journal.begin(scope: Self.scope, graphUserID: Self.subject, name: Self.name)
    try journal.clearAfterProvenNonDispatch(for: Self.scope, attemptID: old)
    let current = try journal.begin(scope: Self.scope, graphUserID: Self.subject, name: Self.name)
    XCTAssertThrowsError(try journal.clearAfterProvenNonDispatch(for: Self.scope, attemptID: old)) {
      XCTAssertEqual($0 as? ProjectSpaceCreationJournalError, .staleAttempt)
    }
    XCTAssertThrowsError(
      try journal.recordAcknowledgement(Self.receipt(), for: Self.scope, attemptID: old)
    ) { XCTAssertEqual($0 as? ProjectSpaceCreationJournalError, .staleAttempt) }
    XCTAssertThrowsError(
      try journal.recordAcknowledgement(
        Self.receipt(subject: "other-subject"), for: Self.scope, attemptID: current)
    ) { XCTAssertEqual($0 as? ProjectSpaceCreationJournalError, .invalidState) }
    try journal.recordAcknowledgement(Self.receipt(), for: Self.scope, attemptID: current)
    XCTAssertThrowsError(
      try journal.clearAfterProvenNonDispatch(for: Self.scope, attemptID: current)
    ) { XCTAssertEqual($0 as? ProjectSpaceCreationJournalError, .invalidState) }
    XCTAssertEqual(try storage.journal().pending(for: Self.scope)?.canVerifyByDiscovery, true)
    XCTAssertEqual(storage.writes, 4)
  }

  @MainActor
  func testUnavailableAndInvalidStorageNeverLookEmpty() async throws {
    let storage = ProjectSpaceJournalStorageFixture()
    let journal = storage.journal()
    storage.readFails = true
    XCTAssertThrowsError(
      try journal.begin(scope: Self.scope, graphUserID: Self.subject, name: Self.name)
    ) { XCTAssertEqual($0 as? ProjectSpaceJournalStorageFixture.Interruption, .read) }
    storage.readFails = false
    for invalid in [
      Data(#"{"version":2,"pending":[]}"#.utf8),
      Data(repeating: 0, count: ProjectSpaceCreationJournal.maximumStoredBytes + 1),
    ] {
      storage.data = invalid
      XCTAssertThrowsError(try journal.pending(for: Self.scope)) {
        XCTAssertEqual($0 as? ProjectSpaceCreationJournalError, .invalidState)
      }
    }
    storage.data = nil
    storage.writeFails = true
    XCTAssertThrowsError(
      try journal.begin(scope: Self.scope, graphUserID: Self.subject, name: Self.name)
    ) { XCTAssertEqual($0 as? ProjectSpaceJournalStorageFixture.Interruption, .write) }
    XCTAssertNil(try journal.pending(for: Self.scope))
    XCTAssertEqual(storage.writes, 0)
  }

  @MainActor
  func testAccountRemovalIsExactIdempotentAndRejectsLateAcknowledgements() async throws {
    let storage = ProjectSpaceJournalStorageFixture()
    let journal = storage.journal()
    let removed = try journal.begin(scope: Self.scope, graphUserID: Self.subject, name: Self.name)
    let otherScope = ProjectSpaceCreationScope(
      accountID: "another-account", server: Self.server, username: Self.scope.username)
    let other = try journal.begin(scope: otherScope, graphUserID: Self.subject, name: Self.name)
    try journal.removeAccount(accountID: Self.scope.accountID)
    try journal.removeAccount(accountID: Self.scope.accountID)
    XCTAssertNil(try journal.pending(for: Self.scope))
    XCTAssertEqual(try journal.pending(for: otherScope)?.attemptID, other)
    XCTAssertThrowsError(
      try journal.recordAcknowledgement(Self.receipt(), for: Self.scope, attemptID: removed)
    ) { XCTAssertEqual($0 as? ProjectSpaceCreationJournalError, .staleAttempt) }
    XCTAssertEqual(storage.writes, 3)
  }

  @MainActor
  func testDiscoveryRequiresTheRecordedGraphSubjectAndClearsOnlyExactMatch() async throws {
    let storage = ProjectSpaceJournalStorageFixture()
    let journal = storage.journal()
    let attempt = try journal.begin(scope: Self.scope, graphUserID: Self.subject, name: Self.name)
    try journal.recordAcknowledgement(Self.receipt(), for: Self.scope, attemptID: attempt)
    let wrongUser = ProjectSpaceJournalDiscoveryTransport(
      bodies: ["/install/graph/v1.0/me": #"{"id":"another-subject"}"#])
    let wrongClient = ProjectSpaceCreationClient(account: Self.account, transport: wrongUser)
    do {
      _ = try await storage.journal().reconcile(
        for: Self.scope, attemptID: attempt, client: wrongClient, credential: .bearer("synthetic"),
        requireCurrent: {})
      XCTFail("A different Graph subject cannot verify the recorded Space")
    } catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
    XCTAssertEqual(try storage.journal().pending(for: Self.scope)?.attemptID, attempt)

    let transport = ProjectSpaceJournalDiscoveryTransport(bodies: [
      "/install/graph/v1.0/me": #"{"id":"graph-subject"}"#,
      "/install/graph/v1.0/me/drives": """
      {"value":[{"id":"storage$created","name":"Project Earth","driveType":"project",
      "root":{"id":"storage$created",
      "webDavUrl":"https://example.test/install/dav/spaces/storage$created"}}]}
      """,
    ])
    let client = ProjectSpaceCreationClient(account: Self.account, transport: transport)
    let discovered = try await storage.journal().reconcile(
      for: Self.scope, attemptID: attempt, client: client, credential: .bearer("synthetic"),
      requireCurrent: {},
      didReconcile: {
        XCTAssertNil(try? storage.journal().pending(for: Self.scope))
        storage.publishedSpace = $0
      })
    let requests = await transport.requests
    XCTAssertEqual(discovered?.id, "storage$created")
    XCTAssertEqual(storage.publishedSpace, discovered)
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
    XCTAssertNil(try storage.journal().pending(for: Self.scope))
  }
}
