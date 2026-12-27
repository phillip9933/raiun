import Foundation
import XCTest

@testable import RaiunCore

final class CompanionNotesClientTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test:8443/install%20name/")!
  private let endpoint =
    "https://cloud.example.test:8443/install%20name/index.php/apps/notes/api/v1/notes"
  private let bearer = AccessCredential.bearer("synthetic-token")

  func testMetadataAndDetailUseFixedRoutesUnderTheSelectedInstallation() async throws {
    let metadata = #"[{"id":923,"title":"Meeting","category":"Work/Team","favorite":true}]"#
    let detail = #"""
      {"id":923,"title":"Meeting","category":"Work/Team","favorite":true,
       "content":"A plain-text link https://other.example.test/image", "readonly":true}
      """#
    let fixture = NotesResponseScript([.body(metadata), .body(detail), .body("[]")])
    let client = try client(fixture)
    let page = try await client.list(credential: bearer)
    let note = try await client.read(
      id: XCTUnwrap(page.first?.id), credential: .basic(username: "review", password: "test-only"))
    let empty = try await client.list(credential: bearer)
    XCTAssertTrue(empty.isEmpty)
    XCTAssertEqual(page.first?.category, "Work/Team")
    XCTAssertEqual(page.first?.favorite, true)
    XCTAssertEqual(note.content, "A plain-text link https://other.example.test/image")
    let requests = await fixture.requests
    XCTAssertEqual(
      requests.map(\.url?.absoluteString),
      [
        endpoint + "?exclude=content", endpoint + "/923", endpoint + "?exclude=content",
      ])
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "GET"])
    XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-token")
    XCTAssertEqual(
      requests[1].value(forHTTPHeaderField: "Authorization"),
      "Basic " + Data("review:test-only".utf8).base64EncodedString())
    XCTAssertTrue(
      requests.allSatisfy {
        !$0.httpShouldHandleCookies && !$0.allowsCellularAccess && $0.httpBody == nil
          && $0.value(forHTTPHeaderField: "Cache-Control") == "no-store"
      })
  }

  func testCreatePublishesOnlyExactVerifiedReadback() async throws {
    let source = "# Résumé\r\n[Meeting](https://example.test/)"
    let draft = try CompanionNoteDraft.prepare(
      title: "  Meeting  ", category: "  Work ", content: source)
    let different = try CompanionNoteDraft.prepare(title: " Meeting ", category: "", content: "")
    XCTAssertNotEqual(draft.title, different.title)
    XCTAssertTrue(draft.title.hasPrefix("Meeting - "))
    let suffix = draft.title.dropFirst("Meeting - ".count)
    XCTAssertEqual(suffix.count, 24)
    XCTAssertTrue(suffix.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) })
    let response = try noteJSON(draft, id: 42)
    let script = NotesResponseScript([.body(response), .body(response)])
    let confirmed = try await client(script).create(draft, credential: bearer)
    XCTAssertEqual(confirmed.summary.id, 42)
    XCTAssertEqual(confirmed.summary.title, draft.title)
    XCTAssertTrue(confirmed.content.utf8.elementsEqual(source.utf8))

    let requests = await script.requests
    XCTAssertEqual(requests.map(\.url?.absoluteString), [endpoint, endpoint + "/42"])
    XCTAssertEqual(requests.map(\.httpMethod), ["POST", "GET"])
    let payload = try JSONDecoder().decode(
      [String: String].self, from: XCTUnwrap(requests[0].httpBody))
    XCTAssertEqual(
      payload,
      [
        "title": draft.title, "category": "Work", "content": source,
      ])
    XCTAssertTrue(try XCTUnwrap(payload["content"]).utf8.elementsEqual(source.utf8))
  }

  func testInvalidOrChangedReadbackNeverReplaysCreate() async throws {
    let draft = try CompanionNoteDraft.prepare(title: "Meeting", category: "Work", content: "Clean")
    let response = try noteJSON(draft, id: 42)
    let changed = try noteJSON(draft, id: 42, content: "Changed")
    let wrongID = try noteJSON(draft, id: 41)
    let cases: [([NotesResponseScript.Result], [String])] = [
      ([.failed], ["POST"]),
      ([.withdraw], ["POST"]),
      ([.body("{}")], ["POST"]),
      ([.body(changed)], ["POST"]),
      ([.body(response), .failed], ["POST", "GET"]),
      ([.body(response), .body(changed)], ["POST", "GET"]),
      ([.body(response), .body(wrongID)], ["POST", "GET"]),
    ]
    for (responses, verbs) in cases {
      let script = NotesResponseScript(responses)
      do {
        _ = try await client(script).create(draft, credential: bearer)
        XCTFail("Accepted an uncertain create")
      } catch {
        XCTAssertEqual(error as? CompanionNotesError, .saveUncertain)
      }
      let requests = await script.requests
      XCTAssertEqual(requests.compactMap(\.httpMethod), verbs)
    }
  }

  func testUncertainCreateCanOnlyBeReconciledWithGetAndExactContent() async throws {
    let draft = try CompanionNoteDraft.prepare(title: "Meeting", category: "Work", content: "Clean")
    let expected = try noteJSON(draft, id: 42)
    let wrongBytes = try noteJSON(draft, id: 42, content: "Changed")
    let occupied = try noteJSON(draft, id: 43)
    let cases: [([NotesResponseScript.Result], Bool)] = [
      ([.body("[\(expected)]"), .body(expected)], true),
      ([.body("[\(expected)]"), .body(wrongBytes)], false),
      ([.body("[\(expected),\(occupied)]")], false),
      ([.body("[]")], false),
    ]
    for (responses, success) in cases {
      let script = NotesResponseScript(responses)
      let verified = try await client(script).verifyCreated(draft, credential: bearer)
      XCTAssertEqual(verified, success)
      let requests = await script.requests
      XCTAssertEqual(requests.map(\.httpMethod), responses.map { _ in "GET" })
      XCTAssertEqual(requests.first?.url?.absoluteString, endpoint + "?exclude=content")
      if requests.count == 2 {
        XCTAssertEqual(requests.last?.url?.absoluteString, endpoint + "/42")
      }
    }
  }

  @MainActor
  func testLostReplyUsesOnlyPersistedExactEvidenceAfterReopen() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let account = CloudAccount(id: UUID().uuidString, server: server, displayName: "Synthetic")
    let draft = try CompanionNoteDraft.prepare(
      title: "Review", category: "Team", content: "Cafe\u{301}\r\n")
    let sent = NotesResponseScript([.failed])
    do {
      _ = try await client(sent).create(draft, credential: bearer) {
        try await CompanionNoteSaveJournal(library: root).begin(
          draft, account: account, signIn: "known-user")
      }
      XCTFail("The lost reply could not verify a write")
    } catch {
      XCTAssertEqual(error as? CompanionNotesError, .saveUncertain)
    }
    let writes = await sent.requests
    XCTAssertEqual(writes.map(\.httpMethod), ["POST"])

    let reopened = CompanionNoteSaveJournal(library: root)
    let evidence = try XCTUnwrap(reopened.load(account: account, signIn: "known-user"))
    let expected = try noteJSON(draft, id: 42)
    let differentEncoding = try noteJSON(draft, id: 42, content: "Café\r\n")
    let wrong = NotesResponseScript([.body("[\(expected)]"), .body(differentEncoding)])
    let verifiedWrong = try await client(wrong).verifyCreated(evidence, credential: bearer)
    XCTAssertFalse(verifiedWrong)
    XCTAssertEqual(try reopened.load(account: account, signIn: "known-user")?.id, draft.id)
    let exact = NotesResponseScript([.body("[\(expected)]"), .body(expected)])
    let confirmed = try await client(exact).verifyCreated(evidence, credential: bearer)
    XCTAssertTrue(confirmed)
    let checks = await exact.requests
    XCTAssertEqual(checks.map(\.httpMethod), ["GET", "GET"])
    try reopened.finishVerified(evidence.id, account: account, signIn: "known-user")
    XCTAssertNil(try reopened.load(account: account, signIn: "known-user"))
  }

  func testReconciliationRefusesAnAdvertisedPartialInventory() async throws {
    let draft = try CompanionNoteDraft.prepare(title: "Review", category: "", content: "Content")
    let expected = try noteJSON(draft, id: 42)
    let script = NotesResponseScript([.linked("[\(expected)]")])
    do {
      _ = try await client(script).verifyCreated(draft, credential: bearer)
      XCTFail("One visible title cannot resolve a partial inventory")
    } catch {
      XCTAssertEqual(error as? CompanionNotesError, .saveUncertain)
    }
    let requests = await script.requests
    XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
  }

  func testCreateDoesNotEnterTransportWhenEvidenceCannotBeSaved() async throws {
    let draft = try CompanionNoteDraft.prepare(title: "Review", category: "", content: "")
    let script = NotesResponseScript([])
    do {
      _ = try await client(script).create(draft, credential: bearer) {
        throw TextDraftError.localStorage
      }
      XCTFail("An unrecorded attempt must not reach transport")
    } catch {
      XCTAssertEqual(error as? TextDraftError, .localStorage)
    }
    let requests = await script.requests
    XCTAssertTrue(requests.isEmpty)
  }

  func testRejectsMismatchedResponseURLAndInvalidListData() async throws {
    let one = #"{"id":1,"title":"Meeting","category":"","favorite":false}"#
    let duplicates = "[\(one),\(one)]"
    let large =
      "["
      + (1...1_001).map { id in
        #"{"id":\#(id),"title":"Meeting","category":"","favorite":false}"#
      }.joined(separator: ",") + "]"
    for response: NotesResponseScript.Result in [
      .crossOrigin, .partial, .body(duplicates), .body(large), .body(#"[{"id":1}]"#),
      .body(String(repeating: " ", count: 2 * 1_024 * 1_024 + 1)),
    ] {
      let script = NotesResponseScript([response])
      do {
        _ = try await client(script).list(credential: bearer)
        XCTFail("Accepted invalid list")
      } catch {
        XCTAssertEqual(error as? CloudError, .invalidResponse)
      }
    }
  }

  func testSessionWithdrawalSuppressesDataAndRefusesFurtherRequests() async throws {
    let script = NotesResponseScript([.withdraw])
    let client = try client(script)
    do {
      _ = try await client.list(credential: bearer)
      XCTFail("Published data after withdrawal")
    } catch is CancellationError {}
    let draft = try CompanionNoteDraft.prepare(title: "Meeting", category: "", content: "")
    do {
      _ = try await client.create(draft, credential: bearer)
      XCTFail("Created a note after withdrawal")
    } catch is CancellationError {}
    let requests = await script.requests
    XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
  }

  func testDraftValidationUsesUTF8BoundsAndRefusesUnsafeSegments() throws {
    for title in [" ", ".", "../Meeting", "a\\b", "a%252Fb", "a\u{0000}b", "a:b", "x."] {
      XCTAssertThrowsError(
        try CompanionNoteDraft.prepare(title: title, category: "", content: "")
      )
    }
    for category in ["Work/Team", "Work\\Team", "..", "a%2fb", "x.vault"] {
      XCTAssertThrowsError(
        try CompanionNoteDraft.prepare(title: "Meeting", category: category, content: "")
      )
    }
    let title = String(repeating: "é", count: 40)
    let maximum = String(repeating: "x", count: CompanionNoteDraft.maximumContentBytes)
    XCTAssertNoThrow(
      try CompanionNoteDraft.prepare(title: title, category: title, content: maximum))
    XCTAssertThrowsError(
      try CompanionNoteDraft.prepare(title: title + "x", category: "", content: "")
    )
    XCTAssertThrowsError(
      try CompanionNoteDraft.prepare(title: title, category: "", content: maximum + "x")
    )
  }

  func testCopyTitleSuggestionRemovesOnlyFinalGeneratedSuffix() throws {
    let suffix = "0123456789abcdef01234567"
    let earlierSuffix = "abcdef0123456789abcdef01"
    let title = "Résumé - \(earlierSuffix)"
    let suggestion = CompanionNoteDraft.suggestedCopyTitle(for: "\(title) - \(suffix)")
    XCTAssertTrue(suggestion.utf8.elementsEqual(title.utf8))
    let oldCopy = try CompanionNoteDraft.prepare(title: "Meeting", category: "", content: "")
    XCTAssertEqual(CompanionNoteDraft.suggestedCopyTitle(for: oldCopy.title), "Meeting")
    for title in [
      "Meeting", "Meeting - \(suffix.dropLast())", "Meeting - \(suffix)0",
      "Meeting - \(suffix.uppercased())", "Meeting - \(suffix) again",
    ] {
      XCTAssertEqual(CompanionNoteDraft.suggestedCopyTitle(for: title), title)
    }
  }

  func testNullContentIsRefusedInDraftAndReadback() async throws {
    XCTAssertThrowsError(
      try CompanionNoteDraft.prepare(title: "Meeting", category: "", content: "a\u{0000}b")
    ) { error in
      XCTAssertEqual(error as? CompanionNotesError, .invalidDraft)
    }
    let response =
      #"{"id":42,"title":"Meeting","category":"","favorite":false,"content":"a\u0000b"}"#
    do {
      _ = try await client(NotesResponseScript([.body(response)])).read(id: 42, credential: bearer)
      XCTFail("Accepted NUL in the note text")
    } catch {
      XCTAssertEqual(error as? CloudError, .invalidResponse)
    }
  }

  private func client(_ script: NotesResponseScript) throws -> CompanionNotesClient {
    try CompanionNotesClient(server: server, disallowsCellular: true, transport: script) {
      try await script.requireCurrent()
    }
  }

  private func noteJSON(_ draft: CompanionNoteDraft, id: Int, content: String? = nil) throws
    -> String
  {
    let body = try JSONSerialization.data(withJSONObject: [
      "id": id, "title": draft.title, "category": draft.category, "favorite": false,
      "content": content ?? draft.content,
    ])
    return String(decoding: body, as: UTF8.self)
  }
}

private actor NotesResponseScript: HTTPTransport {
  enum Result {
    case body(String)
    case failed, crossOrigin, partial, withdraw
    case linked(String)
  }

  private var results: [Result]
  private var permitted = true
  private(set) var requests: [URLRequest] = []

  init(_ results: [Result]) { self.results = results }

  func requireCurrent() throws {
    guard permitted else { throw CancellationError() }
  }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    XCTAssertEqual(maximumResponseBytes, 2 * 1_024 * 1_024)
    requests.append(request)
    guard !results.isEmpty else { throw CloudError.network }
    switch results.removeFirst() {
    case .body(let text): return HTTPResponse(status: 200, body: Data(text.utf8), url: request.url)
    case .failed: throw CloudError.network
    case .linked(let body):
      return HTTPResponse(
        status: 200, body: Data(body.utf8), url: request.url,
        link: "<https://example.test/next>; rel=next")
    case .crossOrigin:
      return HTTPResponse(
        status: 200, body: Data("[]".utf8), url: URL(string: "https://other.example.test/notes"))
    case .partial:
      return HTTPResponse(
        status: 200, body: Data("[]".utf8), contentRange: "bytes 0-1/2", url: request.url)
    case .withdraw:
      permitted = false
      return HTTPResponse(status: 200, body: Data("[]".utf8), url: request.url)
    }
  }
}
