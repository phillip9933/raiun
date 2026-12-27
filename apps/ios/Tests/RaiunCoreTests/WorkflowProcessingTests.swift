import Foundation
import XCTest

@testable import RaiunCore

@MainActor
final class WorkflowProcessingTests: XCTestCase {
  func testScopedStatusUsesGraphIdentityAndDropsForeignSources() async throws {
    let fixture = try Fixture()
    let transport = try fixture.transport([
      ("me", ["id": fixture.graphID]),
      ("status", fixture.status(jobs: [fixture.job(), fixture.job(path: "Other/Report.pdf")])),
      ("intake", fixture.intake),
    ])
    let client = try fixture.client(transport)
    let discovery = try await client.discovery()
    XCTAssertEqual(discovery.instance, "demo")
    let connection = try await client.authenticate(.bearer("synthetic"), after: discovery)
    let workspace = try await connection.workspace()
    let status = try await workspace.status(verifyParent: { _ in })
    XCTAssertEqual(status.jobs.map(\.path), ["Inbox/Rapport.pdf"])
    XCTAssertEqual(status.intake.map(\.jobID), ["job1"])
    XCTAssertEqual(status.intakeHealth, "ready")
    XCTAssertTrue(status.canFile)
    let requests = await transport.requests
    XCTAssertEqual(
      requests.map { $0.url?.lastPathComponent },
      ["config.json", "healthz", "me", "status", "intake"])
    XCTAssertTrue(
      requests.prefix(2).allSatisfy {
        $0.httpMethod == "GET" && $0.value(forHTTPHeaderField: "Authorization") == nil
      })
    XCTAssertTrue(
      requests.suffix(2).allSatisfy {
        $0.httpMethod == "POST"
          && $0.value(forHTTPHeaderField: "Origin") == fixture.server.absoluteString
          && $0.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic"
          && $0.value(forHTTPHeaderField: "X-Workflow-Space") == fixture.space.id
          && $0.value(forHTTPHeaderField: "Cache-Control") == "no-store"
          && !$0.httpShouldHandleCookies
      })
  }

  func testWrongActorStopsBeforeIntakeAndBasicSendsNothing() async throws {
    let fixture = try Fixture()
    let transport = try fixture.transport([
      ("me", ["id": fixture.graphID]),
      ("status", fixture.status(account: "different", jobs: [])),
    ])
    let client = try fixture.client(transport)
    let discovery = try await client.discovery()
    do {
      _ = try await client.authenticate(
        .basic(username: "synthetic", password: "non-secret"), after: discovery)
      XCTFail("Basic must not authenticate")
    } catch WorkflowProcessingError.unavailable {
      let requests = await transport.requests
      XCTAssertEqual(requests.count, 2)
    }
    let connection = try await client.authenticate(.bearer("synthetic"), after: discovery)
    do {
      _ = try await connection.workspace()
      XCTFail("A different actor cannot supply status")
    } catch WorkflowProcessingError.configurationMismatch {
      let requests = await transport.requests
      XCTAssertEqual(requests.count, 4)
    }
  }

  func testOwnerPolicyBlocksRenameAndStaleSourceBlocksReject() async throws {
    let fixture = try Fixture()
    var policy = fixture.policy
    policy["rename"] = "off"
    let transport = try fixture.transport([
      ("me", ["id": fixture.graphID]),
      ("status", fixture.status(jobs: [fixture.job()], policy: policy)),
      ("intake", fixture.intake),
      ("job", ["job": fixture.job()]),
      ("job", ["job": fixture.job()]),
      ("job", ["job": fixture.job()]),
    ])
    let client = try fixture.client(transport)
    let discovery = try await client.discovery()
    let connection = try await client.authenticate(.bearer("synthetic"), after: discovery)
    let workspace = try await connection.workspace()
    let detail = try await workspace.detail("job1")
    XCTAssertTrue(detail.canApprove)
    do {
      _ = try await workspace.approve(detail, filename: "Changed.pdf") { _, _ in
        XCTFail("Invalid title should fail before source proof")
      }
      XCTFail("The server's rename policy must be respected")
    } catch WorkflowProcessingError.invalidFilename {}
    do {
      try await workspace.reject(detail) { _ in throw WorkflowProcessingError.staleReview }
      XCTFail("Stale source should prevent rejection")
    } catch WorkflowProcessingError.staleReview {
      let requests = await transport.requests
      XCTAssertFalse(
        requests.contains { ["approve", "reject"].contains($0.url?.lastPathComponent ?? "") })
    }
  }

  func testMismatchedFilingTargetIsUncertainAndNeverRetried() async throws {
    let fixture = try Fixture()
    let job = try fixture.approved(target: "Documents/Rapport.pdf")
    let transport = try fixture.transport([
      ("me", ["id": fixture.graphID]),
      ("status", fixture.status(jobs: [job])),
      ("intake", fixture.intake),
      ("job", ["job": job]),
      ("job", ["job": job]),
      ("apply", ["state": "done", "target": "Documents/Other.pdf"]),
    ])
    let client = try fixture.client(transport)
    let discovery = try await client.discovery()
    let connection = try await client.authenticate(.bearer("synthetic"), after: discovery)
    let workspace = try await connection.workspace()
    let detail = try await workspace.detail("job1")
    let approved = try XCTUnwrap(detail.approval)
    do {
      _ = try await workspace.apply(approved, verifyPlacement: { _, _ in }, verifyFiled: { _ in })
      XCTFail("A different filed path is unconfirmed")
    } catch WorkflowProcessingError.outcomeUncertain {
      let requests = await transport.requests
      XCTAssertEqual(requests.filter { $0.url?.lastPathComponent == "apply" }.count, 1)
    }
  }

  func testDifferentApprovalAndNestedTargetCannotBeApplied() async throws {
    let fixture = try Fixture()
    let job = try fixture.approved(target: "Documents/Rapport.pdf")
    let other = try fixture.approved(target: "Documents/New.pdf")
    let nested = try fixture.approved(target: "Documents/Nested/Rapport.pdf")
    let transport = try fixture.transport([
      ("me", ["id": fixture.graphID]),
      ("status", fixture.status(jobs: [job])),
      ("intake", fixture.intake),
      ("job", ["job": job]),
      ("job", ["job": other]),
      ("job", ["job": nested]),
    ])
    let client = try fixture.client(transport)
    let discovery = try await client.discovery()
    let connection = try await client.authenticate(.bearer("synthetic"), after: discovery)
    let workspace = try await connection.workspace()
    let detail = try await workspace.detail("job1")
    let approved = try XCTUnwrap(detail.approval)
    do {
      _ = try await workspace.apply(
        approved, verifyPlacement: { _, _ in XCTFail("A different target must not be used") },
        verifyFiled: { _ in })
      XCTFail("Permission checks cannot authorize a replacement decision")
    } catch WorkflowProcessingError.staleReview {}
    let nestedDetail = try await workspace.detail("job1")
    XCTAssertNil(nestedDetail.approval)
  }

  func testConfirmedIdentityWhenReceiptExists() async throws {
    let fixture = try Fixture()
    let target = "Documents/Rapport.pdf"
    let job = try fixture.approved(target: target)
    let transport = try fixture.transport([
      ("me", ["id": fixture.graphID]),
      ("status", fixture.status(jobs: [job])),
      ("intake", fixture.intake),
      ("job", ["job": job]),
      ("job", ["job": job]),
      (
        "reconcile",
        [
          "state": "done", "target": target,
          "verification": [
            "resourceId": "wrong", "sha256": fixture.hash,
          ],
        ]
      ),
    ])
    let client = try fixture.client(transport)
    let discovery = try await client.discovery()
    let connection = try await client.authenticate(.bearer("synthetic"), after: discovery)
    let workspace = try await connection.workspace()
    let detail = try await workspace.detail("job1")
    let approved = try XCTUnwrap(detail.approval)
    do {
      _ = try await workspace.reconcile(approved, verifyFiled: { _ in })
      XCTFail("A mismatching receipt is unverified")
    } catch WorkflowProcessingError.outcomeUncertain {}
  }

  func testDoneRequiresTheCurrentPinnedDecisionAndFileProof() async throws {
    let fixture = try Fixture()
    let target = "Documents/Rapport.pdf"
    let job = try fixture.approved(target: target)
    var completed = job
    completed["decision"] = "done"
    let transport = try fixture.transport([
      ("me", ["id": fixture.graphID]), ("status", fixture.status(jobs: [job])),
      ("intake", fixture.intake), ("job", ["job": job]), ("job", ["job": job]),
      ("apply", ["state": "done", "target": target]), ("job", ["job": completed]),
    ])
    let client = try fixture.client(transport)
    let discovery = try await client.discovery()
    let connection = try await client.authenticate(.bearer("synthetic"), after: discovery)
    let workspace = try await connection.workspace()
    let review = try await workspace.detail("job1")
    let approved = try XCTUnwrap(review.approval)
    do {
      _ = try await workspace.apply(
        approved, verifyPlacement: { _, _ in },
        verifyFiled: { candidate in
          XCTAssertEqual(candidate.target, target)
          throw WorkflowProcessingError.staleReview
        })
      XCTFail("A successful reply cannot substitute for file readback")
    } catch WorkflowProcessingError.outcomeUncertain {
      let requests = await transport.requests
      XCTAssertEqual(requests.filter { $0.url?.lastPathComponent == "apply" }.count, 1)
      XCTAssertEqual(requests.last?.url?.lastPathComponent, "job")
    }
  }

  func testFilingTargetMustBeATrue404() async throws {
    let fixture = try Fixture()
    let binding = try fixture.documentsBinding()
    let name = "Rapport.pdf"
    for status in [404, 403, 207] {
      let dav = try fixture.davTarget(name: name, status: status)
      let files = OpenCloudClient(account: fixture.account, transport: dav)
      do {
        try await files.verifyWorkflowProcessingTargetAbsent(
          "Documents/" + name, documents: binding, credential: .bearer("synthetic"),
          requireCurrent: {})
        XCTAssertEqual(status, 404)
      } catch {
        XCTAssertNotEqual(status, 404)
      }
      let requests = await dav.requests
      XCTAssertEqual(requests.last?.url, binding.folder.appendingPathComponent(name))
      XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Depth"), "0")
    }
  }

  func testPostFilingDAVRequiresExactDestinationIdentityAndOriginalAbsence() async throws {
    let fixture = try Fixture()
    var job = try fixture.approved(target: "Documents/Rapport.pdf")
    job["decision"] = "done"
    let transport = try fixture.transport([
      ("me", ["id": fixture.graphID]), ("status", fixture.status(jobs: [])),
      ("intake", fixture.intake), ("job", ["job": job]),
    ])
    let client = try fixture.client(transport)
    let discovery = try await client.discovery()
    let connection = try await client.authenticate(.bearer("synthetic"), after: discovery)
    let workspace = try await connection.workspace()
    let detail = try await workspace.detail("job1")
    let approved = try XCTUnwrap(detail.approval)
    let documents = try fixture.documentsBinding()
    for resource in ["doc1", "replacement"] {
      let dav = try fixture.davTarget(name: "Rapport.pdf", status: 207, resource: resource)
      let files = OpenCloudClient(account: fixture.account, transport: dav)
      do {
        try await files.verifyWorkflowProcessingFilingDestination(
          approved, documents: documents, credential: .bearer("synthetic"), requireCurrent: {})
        XCTAssertEqual(resource, "doc1")
      } catch {
        XCTAssertNotEqual(resource, "doc1")
      }
    }
    let inbox = try fixture.inboxBinding()
    for status in [404, 207] {
      let dav = try fixture.davSource(tag: "\"v1\"", integrity: "", nested: false, status: status)
      let files = OpenCloudClient(account: fixture.account, transport: dav)
      do {
        try await files.verifyWorkflowProcessingFilingSourceAbsent(
          approved, inbox: inbox, credential: .bearer("synthetic"), requireCurrent: {})
        XCTAssertEqual(status, 404)
      } catch {
        XCTAssertNotEqual(status, 404)
      }
    }
  }

  func testFreshDAVSourceVersionAndProtectedNestedFolder() async throws {
    let fixture = try Fixture()
    let raw = fixture.job(path: "Inbox/Nested/Rapport.pdf")
    let transport = try fixture.transport([
      ("me", ["id": fixture.graphID]),
      ("status", fixture.status(jobs: [raw])),
      ("intake", fixture.intake),
      ("job", ["job": raw]),
    ])
    let companion = try fixture.client(transport)
    let discovery = try await companion.discovery()
    let connection = try await companion.authenticate(.bearer("synthetic"), after: discovery)
    let job = try await connection.workspace().detail("job1")
    let inbox = try fixture.inboxBinding()
    for (tag, integrity, admits) in [
      ("\"v1\"", "", true), ("\"v2\"", "", false), ("\"v1\"", "vault", false),
    ] {
      let dav = try fixture.davSource(tag: tag, integrity: integrity)
      let files = OpenCloudClient(account: fixture.account, transport: dav)
      do {
        try await files.verifyWorkflowProcessingSource(
          job, inbox: inbox, credential: .bearer("synthetic"), requireCurrent: {})
        XCTAssertTrue(admits)
      } catch {
        XCTAssertFalse(admits)
      }
      let requests = await dav.requests
      XCTAssertEqual(
        requests.map(\.httpMethod),
        ["GET"] + Array(repeating: "PROPFIND", count: integrity.isEmpty ? 4 : 3))
      XCTAssertTrue(
        requests.dropFirst().allSatisfy { $0.value(forHTTPHeaderField: "Depth") == "0" })
    }
  }

  func testQueueProvesNestedParentsOnceAndMarksBudgetLimitedRows() async throws {
    let fixture = try Fixture()
    let prefixes = [
      "Ordinary", "Ordinary/Child", "Cipher", "Cipher/Child", "Denied", "Shown.vault",
    ]
    let paths =
      ["Inbox/Direct.pdf", "Inbox/Ordinary/Second.pdf"]
      + (prefixes + (0..<25).map { "Folder\($0)" }).map { "Inbox/\($0)/Example.pdf" }
    let jobs = paths.enumerated().map { index, path in
      var job = fixture.job(path: path)
      job["id"] = "job\(index)"
      return job
    }
    var intake = fixture.intake
    intake["queue"] = paths.enumerated().map { index, path in
      [
        "id": "intake\(index)", "path": path, "state": "prepared", "job": "job\(index)",
        "resource": "doc1", "etag": "\"v1\"",
      ]
    }
    let transport = try fixture.transport([
      ("me", ["id": fixture.graphID]), ("status", fixture.status(jobs: jobs)), ("intake", intake),
    ])
    let client = try fixture.client(transport)
    let discovery = try await client.discovery()
    let connection = try await client.authenticate(.bearer("synthetic"), after: discovery)
    let workspace = try await connection.workspace()
    let inbox = try fixture.inboxBinding()
    let dav = try fixture.queueDAV()
    let files = OpenCloudClient(account: fixture.account, transport: dav)
    let verifyParent: @Sendable (String) async throws -> Void = { path in
      try await files.verifyWorkflowProcessingNestedParent(
        path, inbox: inbox, credential: .bearer("synthetic"), requireCurrent: {})
    }
    let status = try await workspace.status(verifyParent: verifyParent)
    let visible = status.jobs.map(\.path)
    XCTAssertEqual(visible, status.intake.map(\.path))
    XCTAssertEqual(
      visible.prefix(4),
      [
        "Inbox/Direct.pdf", "Inbox/Ordinary/Second.pdf", "Inbox/Ordinary/Example.pdf",
        "Inbox/Ordinary/Child/Example.pdf",
      ])
    XCTAssertTrue(status.hasMore)
    XCTAssertTrue(visible.contains("Inbox/Folder19/Example.pdf"))
    XCTAssertFalse(visible.contains("Inbox/Folder20/Example.pdf"))
    XCTAssertFalse(
      visible.contains { $0.contains("Cipher") || $0.contains("Denied") || $0.contains(".vault") })
    let requests = await dav.requests
    XCTAssertEqual(requests.count, 24)
    XCTAssertEqual(requests.filter { $0.url?.lastPathComponent == "Ordinary" }.count, 1)
    XCTAssertFalse(requests.contains { $0.url?.path.contains("/Cipher/Child") == true })
    XCTAssertTrue(
      requests.allSatisfy {
        $0.httpMethod == "PROPFIND" && $0.value(forHTTPHeaderField: "Depth") == "0"
      })
    await dav.protect("Ordinary")
    let refreshed = try await workspace.status(verifyParent: verifyParent)
    XCTAssertTrue(refreshed.jobs.contains { $0.path == "Inbox/Direct.pdf" })
    XCTAssertFalse(refreshed.jobs.contains { $0.path.hasPrefix("Inbox/Ordinary/") })

  }

  func testDuplicateCandidatesNeedOrdinaryLeafAndParentProofs() async throws {
    let fixture = try Fixture()
    var job = fixture.job()
    job["potentialDuplicates"] = [
      ["path": "Inbox/Ordinary/Good.pdf"], ["path": "Inbox/Cipher/Secret.pdf"],
      ["path": "Inbox/ProtectedLeaf.pdf"],
    ]
    let transport = try fixture.transport([
      ("me", ["id": fixture.graphID]), ("status", fixture.status(jobs: [job])),
      ("intake", fixture.intake), ("job", ["job": job]),
    ])
    let client = try fixture.client(transport)
    let discovery = try await client.discovery()
    let connection = try await client.authenticate(.bearer("synthetic"), after: discovery)
    let inbox = try fixture.inboxBinding()
    let dav = try fixture.queueDAV()
    let files = OpenCloudClient(account: fixture.account, transport: dav)
    let workspace = try await connection.workspace { path in
      try await files.verifyWorkflowProcessingDuplicate(
        path, inbox: inbox, credential: .bearer("synthetic"), requireCurrent: {})
    }
    let detail = try await workspace.detail("job1")
    XCTAssertEqual(detail.potentialDuplicates, ["Inbox/Ordinary/Good.pdf"])
    XCTAssertEqual(detail.duplicateCheck, "unavailable")
    let requests = await dav.requests
    XCTAssertFalse(requests.contains { $0.url?.lastPathComponent == "Secret.pdf" })
    XCTAssertTrue(requests.contains { $0.url?.lastPathComponent == "ProtectedLeaf.pdf" })
  }

  func testChangedPolicyOrDuplicateVisibilityRequiresFreshReview() async throws {
    for changePolicy in [true, false] {
      let fixture = try Fixture()
      var job = fixture.job()
      job["potentialDuplicates"] = [["path": "Inbox/Other.pdf"]]
      var policy = fixture.policy
      if changePolicy { policy["tags"] = "suggest" }
      let transport = try fixture.transport([
        ("me", ["id": fixture.graphID]), ("status", fixture.status(jobs: [job])),
        ("intake", fixture.intake), ("job", ["job": job]),
        ("status", fixture.status(jobs: [job], policy: policy)),
        ("intake", fixture.intake), ("job", ["job": job]),
      ])
      let client = try fixture.client(transport)
      let discovery = try await client.discovery()
      let connection = try await client.authenticate(.bearer("synthetic"), after: discovery)
      let shown = try await connection.workspace(verifyDuplicate: { _ in })
      let jobShown = try await shown.detail("job1")
      XCTAssertEqual(jobShown.potentialDuplicates, ["Inbox/Other.pdf"])
      let fresh = try await connection.workspace { _ in
        if !changePolicy { throw CloudError.http(403) }
      }
      do {
        _ = try await fresh.approve(jobShown, filename: "New.pdf") { _, _ in
          XCTFail("Changed evidence should fail before touching the available target")
        }
        XCTFail("The earlier review should not authorize approval")
      } catch WorkflowProcessingError.staleReview {
        let requests = await transport.requests
        XCTAssertFalse(requests.contains { $0.url?.lastPathComponent == "approve" })
      }
    }
  }

  func testRejectionRequiresSavedPolicy() async throws {
    let fixture = try Fixture()
    let job = fixture.job()
    var status = fixture.status(jobs: [job])
    status.removeValue(forKey: "preferences")
    let transport = try fixture.transport([
      ("me", ["id": fixture.graphID]), ("status", status), ("intake", fixture.intake),
      ("job", ["job": job]), ("job", ["job": job]),
    ])
    let client = try fixture.client(transport)
    let discovery = try await client.discovery()
    let connection = try await client.authenticate(.bearer("synthetic"), after: discovery)
    let workspace = try await connection.workspace()
    let detail = try await workspace.detail("job1")
    XCTAssertFalse(detail.canReject)
    do {
      try await workspace.reject(detail) { _ in XCTFail("Source proof cannot allow rejection") }
      XCTFail("Reject was accepted without a saved policy")
    } catch WorkflowProcessingError.staleReview {
      let requests = await transport.requests
      XCTAssertFalse(requests.contains { $0.url?.lastPathComponent == "reject" })
    }
  }

  private struct Fixture {
    let server = URL(string: "https://opencloud.example.test")!
    let graphID = "verified-graph-id"
    let hash = String(repeating: "a", count: 64)
    let policy = [
      "fields": "off", "ocr": "off", "rename": "suggest", "move": "suggest", "tags": "off",
      "aiInput": "off", "aiOutput": "off",
    ]
    let space: CloudSpace
    let account: CloudAccount

    init() throws {
      space = CloudSpace(
        id: "storage$personal", name: "Personal",
        davRoot: server.appendingPathComponent("dav/spaces/storage$personal/"),
        rootItemID: "storage$personal", isProject: false, isPersonal: true)
      account = CloudAccount(id: "local-id", server: server, displayName: "Synthetic")
    }

    func inboxBinding() throws -> WorkflowFolderBinding {
      try WorkflowFolderBinding(
        role: .inbox, account: account, space: space,
        folder: space.davRoot.appendingPathComponent("Inbox"), folderID: "inbox")
    }

    func documentsBinding() throws -> WorkflowFolderBinding {
      try WorkflowFolderBinding(
        role: .documents, account: account, space: space,
        folder: space.davRoot.appendingPathComponent("Documents"), folderID: "documents")
    }

    func davTarget(name: String, status: Int, resource: String = "existing") throws
      -> WorkflowDAVTestTransport
    {
      let documents = try documentsBinding()
      let file = documents.folder.appendingPathComponent(name)
      let rows = [
        SearchFixtures.row(space.davRoot.absoluteString, id: space.rootItemID, folder: true),
        SearchFixtures.row(
          documents.folder.absoluteString, id: documents.folderID, folder: true,
          extra: "<oc:permissions>RDNVCK</oc:permissions>"),
        SearchFixtures.row(
          file.absoluteString, id: resource,
          extra: "<d:getetag>\"v1\"</d:getetag><d:getcontentlength>5</d:getcontentlength>",
          mime: "application/pdf"),
      ]
      return try WorkflowDAVTestTransport(
        [graph()] + rows.map { SearchFixtures.document([$0]) }, lastStatus: status)
    }

    func davSource(tag: String, integrity: String, nested: Bool = true, status: Int = 207) throws
      -> WorkflowDAVTestTransport
    {
      let inbox = try inboxBinding()
      let parent = nested ? inbox.folder.appendingPathComponent("Nested") : inbox.folder
      let source = parent.appendingPathComponent("Rapport.pdf")
      var rows = [
        SearchFixtures.row(space.davRoot.absoluteString, id: space.rootItemID, folder: true),
        SearchFixtures.row(
          inbox.folder.absoluteString, id: inbox.folderID, folder: true,
          extra: "<oc:permissions>RDNVCK</oc:permissions>"),
      ]
      if nested {
        rows.append(
          SearchFixtures.row(
            parent.absoluteString, id: "nested", folder: true, integrity: integrity))
      }
      rows.append(
        SearchFixtures.row(
          source.absoluteString, id: "doc1",
          extra: "<d:getetag>\(tag)</d:getetag><d:getcontentlength>5</d:getcontentlength>",
          mime: "application/pdf"))
      return try WorkflowDAVTestTransport(
        [graph()] + rows.map { SearchFixtures.document([$0]) }, lastStatus: status)
    }

    func queueDAV() throws -> WorkflowQueueDAVTransport {
      try WorkflowQueueDAVTransport(binding: inboxBinding(), graph: graph())
    }

    private func graph() throws -> Data {
      try JSONSerialization.data(withJSONObject: [
        "value": [
          [
            "id": space.id, "name": space.name, "driveType": "personal",
            "root": ["id": space.rootItemID, "webDavUrl": space.davRoot.absoluteString],
          ]
        ]
      ])
    }

    func client(_ transport: any HTTPTransport) throws -> WorkflowProcessingClient {
      try WorkflowProcessingClient(
        inbox: inboxBinding(),
        documents: documentsBinding(),
        account: account, sessionID: UUID(), disallowsCellular: true, transport: transport,
        requireCurrent: {})
    }

    func status(account: String? = nil, jobs: [[String: Any]], policy: [String: String]? = nil)
      -> [String: Any]
    {
      [
        "actor": [
          "mode": "live", "server": server.absoluteString, "account": account ?? graphID,
          "space": space.id,
        ],
        "jobs": jobs, "jobSummaries": true, "jobsHasMore": false,
        "preferences": ["policy": policy ?? self.policy],
      ]
    }

    var intake: [String: Any] {
      [
        "configured": true,
        "configuration": ["folder": "Inbox", "enabled": true, "recursive": true],
        "paused": false,
        "health": ["state": "ready"],
        "queue": [
          [
            "id": "intake1", "path": "Inbox/Rapport.pdf", "state": "prepared", "job": "job1",
            "resource": "doc1", "etag": "\"v1\"",
          ]
        ],
        "destinationSpace": space.id, "destinationRoot": "Documents",
      ]
    }

    func job(path: String = "Inbox/Rapport.pdf") -> [String: Any] {
      let source = [
        "server": server.absoluteString, "account": graphID, "space": space.id,
        "resourceId": "doc1", "path": path, "etag": "\"v1\"", "sha256": hash,
      ]
      let bundle: [String: Any] = [
        "schemaVersion": 1, "source": source, "pages": ["Café\n東京都"], "proposal": NSNull(),
        "manualReview": ["reason": "rules"],
      ]
      return [
        "id": "job1", "state": "needs_details", "source": source, "workflowSpace": space.id,
        "bundle": bundle, "potentialDuplicates": [["path": "Outside/Other.pdf"]],
        "duplicateCheck": "complete",
      ]
    }

    func approved(target: String) throws -> [String: Any] {
      var record = job()
      let actions = WorkflowReviewDigest.actions(target: target)
      let bundle = try WorkflowReviewDigest.canonical(try XCTUnwrap(record["bundle"]))
      record["decision"] = "approved"
      record["approval"] =
        [
          "schemaVersion": 1, "decision": "approve", "source": try XCTUnwrap(record["source"]),
          "policy": policy, "manualActions": actions, "actions": actions,
          "reviewDigest": try WorkflowReviewDigest.digest(
            bundle: bundle, target: target, policy: policy),
          "reviewedAt": "2026-12-27T00:00:00Z",
        ] as [String: Any]
      return record
    }

    func transport(_ fixtures: [(String, [String: Any])]) throws -> WorkflowTestTransport {
      let discovery: [(String, [String: Any])] = [
        (
          "config.json",
          ["external_apps": [["id": "web-app-document-workflow/dist", "path": "unused"]]]
        ),
        (
          "healthz",
          ["service": "document-workflow", "apiVersion": 1, "ready": true, "instance": "demo"]
        ),
      ]
      return try WorkflowTestTransport(
        (discovery + fixtures).map { ($0.0, try JSONSerialization.data(withJSONObject: $0.1)) })
    }
  }
}

actor WorkflowTestTransport: HTTPTransport {
  let fixtures: [(name: String, body: Data)]
  private(set) var requests: [URLRequest] = []

  init(_ fixtures: [(String, Data)]) { self.fixtures = fixtures }

  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    let index = requests.count
    requests.append(request)
    guard index < fixtures.count, let url = request.url,
      fixtures[index].name == url.lastPathComponent,
      fixtures[index].body.count <= maximumResponseBytes
    else { throw CloudError.invalidResponse }
    return HTTPResponse(status: 200, body: fixtures[index].body, url: url)
  }
}

private actor WorkflowDAVTestTransport: HTTPTransport {
  let bodies: [Data]
  let lastStatus: Int
  private(set) var requests: [URLRequest] = []

  init(_ bodies: [Data], lastStatus: Int = 207) {
    self.bodies = bodies
    self.lastStatus = lastStatus
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    let index = requests.count
    requests.append(request)
    guard index < bodies.count, bodies[index].count <= maximumResponseBytes else {
      throw CloudError.invalidResponse
    }
    let status = index == 0 ? 200 : (index == bodies.count - 1 ? lastStatus : 207)
    return HTTPResponse(status: status, body: bodies[index], url: request.url)
  }
}

private actor WorkflowQueueDAVTransport: HTTPTransport {
  let binding: WorkflowFolderBinding
  let graph: Data
  private(set) var requests: [URLRequest] = []
  private var protected = Set(["Cipher", "ProtectedLeaf.pdf"])

  init(binding: WorkflowFolderBinding, graph: Data) {
    self.binding = binding
    self.graph = graph
  }

  func protect(_ name: String) { protected.insert(name) }

  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    requests.append(request)
    let url = try XCTUnwrap(request.url)
    if request.httpMethod == "GET" {
      return HTTPResponse(status: 200, body: graph, url: url)
    }
    guard request.httpMethod == "PROPFIND" else { throw CloudError.invalidResponse }
    let name = url.lastPathComponent
    if name == "Denied" { return HTTPResponse(status: 403, body: Data(), url: url) }
    let ordinary = !name.hasSuffix(".pdf")
    let id =
      url == binding.space.davRoot
      ? binding.space.rootItemID
      : (url == binding.folder ? binding.folderID : name)
    let row = SearchFixtures.row(
      url.absoluteString, id: id, folder: ordinary,
      extra: ordinary
        ? "<oc:permissions>RDNVCK</oc:permissions>"
        : "<d:getetag>\"v1\"</d:getetag><d:getcontentlength>5</d:getcontentlength>",
      integrity: protected.contains(name) ? "protected" : "")
    return HTTPResponse(status: 207, body: SearchFixtures.document([row]), url: url)
  }
}
