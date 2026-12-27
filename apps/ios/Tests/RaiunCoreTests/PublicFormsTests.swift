import CoreFoundation
import Foundation
import XCTest

@testable import RaiunCore

final class PublicFormsTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.invalid:8443/")!
  private let token = String(repeating: "aZ09-_", count: 6)

  func testAdmitsOnlyAnExactPublicLinkAtTheAccountOrigin() throws {
    let link = try source()
    XCTAssertEqual(link.origin.absoluteString, "https://cloud.example.invalid:8443")
    XCTAssertEqual(
      link.endpoint.absoluteString,
      "https://cloud.example.invalid:8443/forms-api/v1/public/\(token)")
    let origin = "https://cloud.example.invalid:8443"
    for invalid in [
      "http://cloud.example.invalid:8443/forms-api/p/\(token)",
      "https://cloud.example.invalid/forms-api/p/\(token)",
      "https://other.example.invalid:8443/forms-api/p/\(token)",
      "https://alice@cloud.example.invalid:8443/forms-api/p/\(token)",
      "\(origin)/forms-api/p/\(token)?value=x",
      "\(origin)/forms-api/p/\(token)#fragment",
      "\(origin)/forms-api/p/\(token)/",
      "\(origin)/forms-api//p/\(token)",
      "\(origin)/forms-api/./p/\(token)",
      "\(origin)/forms-api/p/%61\(token)",
      "\(origin)/forms-api/p/\(token) ",
      "\(origin)/forms-api/p/short",
      "\(origin)/forms-api/p/\(String(repeating: "a", count: 4_097))",
    ] {
      XCTAssertThrowsError(try PublicFormLink(pasted: invalid, accountServer: server)) {
        XCTAssertEqual($0 as? PublicFormsError, .invalidLink)
      }
    }
    XCTAssertThrowsError(
      try PublicFormLink(
        pasted: "\(origin)/forms-api/p/\(token)",
        accountServer: server.appendingPathComponent("cloud")))
  }

  func testLoadsValidatesAndSubmitsOneAnonymousWirePayload() async throws {
    let fieldID = "field_A329215E-3A2B-46AB-8947-6B22716E8255"
    let fields =
      [question(fieldID, "text", ["minLength": 2, "required": true])]
      + Array(allFields.dropFirst())
    let fixture = try formData(questions: fields)
    let transport = PublicFormFixture([
      .get(fixture), .get(fixture), .receipt(201, false, matchingID: true),
    ])
    let client = PublicFormsClient(transport: transport, disallowsCellular: true)
    let link = try source()
    let form = try await client.load(link, requireCurrent: {})
    XCTAssertEqual(form.title, "Project survey")
    XCTAssertEqual(
      form.fields.map(\.type),
      [
        .text, .textarea, .number, .email, .url, .radio, .checkbox, .select, .boolean, .date, .time,
      ])
    let answers: [String: PublicFormAnswer] = [
      fieldID: .text("Sample"), "textarea": .text(" "), "number": .number(4.5),
      "email": .text("test@example.invalid"), "url": .text("https://example.invalid/test"),
      "radio": .choice("a"), "checkbox": .choices(["b"]), "select": .choice("b"),
      "boolean": .boolean(false), "date": .text("2024-02-29"), "time": .text("23:59"),
    ]
    let reviewed = try form.validate(answers)
    XCTAssertNil(reviewed["textarea"])
    let result = try await client.submit(answers, for: form, at: link, requireCurrent: {})
    XCTAssertEqual(result, .submitted)
    let requests = await transport.requests
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "POST"])
    XCTAssertEqual(requests[2].url?.absoluteString, link.endpoint.absoluteString + "/submissions")
    for request in requests {
      XCTAssertFalse(request.httpShouldHandleCookies)
      XCTAssertFalse(request.allowsCellularAccess)
      XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
      XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
      for header in ["Cookie", "Authorization", "Proxy-Authorization", "Referer"] {
        XCTAssertNil(request.value(forHTTPHeaderField: header))
      }
    }
    let post = requests[2]
    XCTAssertEqual(post.value(forHTTPHeaderField: "Content-Type"), "application/json")
    let body = try XCTUnwrap(post.httpBody)
    let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    XCTAssertEqual(payload["revision"] as? String, "deadbeef")
    XCTAssertNotNil((payload["submissionId"] as? String).flatMap(UUID.init(uuidString:)))
    let wire = try XCTUnwrap(payload["answers"] as? [String: Any])
    XCTAssertEqual(wire[fieldID] as? String, "Sample")
    XCTAssertNil(wire[fieldID.lowercased()])
    XCTAssertNil(wire["textarea"])
    XCTAssertEqual(wire["number"] as? Double, 4.5)
    XCTAssertEqual(wire["checkbox"] as? [String], ["b"])
    let boolean = try XCTUnwrap(wire["boolean"] as? NSNumber)
    XCTAssertEqual(CFGetTypeID(boolean), CFBooleanGetTypeID())
    XCTAssertFalse(boolean.boolValue)
  }

  func testRefusesUnsupportedFieldsUnsafeLabelsAndInvalidShapes() throws {
    let link = try source()
    let cases: [[[String: Any]]] = [
      [],
      [question("upload", "file")],
      [question("x", "text", ["archived": true])],
      [question("__proto__", "text")],
      [question("constructor", "text")],
      [question("x", "text", ["label": "\u{202e}Label"])],
      [question("duplicate", "text"), question("duplicate", "textarea")],
      [question("a", "text", ["label": "Same"]), question("b", "text", ["label": " same "])],
      [
        question(
          "options", "checkbox",
          ["options": [["id": "a", "label": "X"], ["id": "a", "label": "Y"]]])
      ],
      [question("x", "number", ["min": 10, "max": 4])],
      [question("x", "text", ["required": 1])],
      (0..<101).map { question("field\($0)", "text") },
    ]
    for fields in cases {
      XCTAssertThrowsError(try PublicFormDecoder.read(formData(questions: fields), source: link))
    }
    XCTAssertThrowsError(try PublicFormDecoder.read(formData(accepting: false), source: link)) {
      XCTAssertEqual($0 as? PublicFormsError, .unavailable)
    }
    XCTAssertThrowsError(try PublicFormDecoder.read(formData(revision: "DEADBEEF"), source: link))
    XCTAssertThrowsError(
      try PublicFormDecoder.read(Data(count: FormPreview.maximumBytes + 1), source: link))
  }

  func testRejectsInvalidAnswersAndDoesNotTreatFalseAsUnanswered() throws {
    let form = try PublicFormDecoder.read(formData(questions: allFields), source: source())
    for invalid: [String: PublicFormAnswer] in [
      ["boolean": .boolean(false)],
      ["text": .text("valid")],
      ["text": .text("x"), "boolean": .boolean(false)],
      ["text": .text(String(repeating: "🙂", count: 501)), "boolean": .boolean(false)],
      ["text": .text("line\nline"), "boolean": .boolean(false)],
      ["text": .text("valid"), "boolean": .number(0)],
      ["text": .text("valid"), "boolean": .boolean(false), "unknown": .text("value")],
      ["text": .text("valid"), "boolean": .boolean(false), "number": .number(.infinity)],
      ["text": .text("valid"), "boolean": .boolean(false), "number": .number(11)],
      ["text": .text("valid"), "boolean": .boolean(false), "date": .text("2023-02-29")],
      ["text": .text("valid"), "boolean": .boolean(false), "time": .text("24:00")],
      ["text": .text("valid"), "boolean": .boolean(false), "email": .text("bad@host")],
      ["text": .text("valid"), "boolean": .boolean(false), "url": .text("file:///path")],
      ["text": .text("valid"), "boolean": .boolean(false), "checkbox": .choices(["a", "a"])],
      ["text": .text("valid"), "boolean": .boolean(false), "checkbox": .choices(["a", "b"])],
      ["text": .text("valid"), "boolean": .boolean(false), "radio": .choice("unknown")],
    ] {
      XCTAssertThrowsError(try form.validate(invalid))
    }
    try form.validate(["text": .text("valid"), "boolean": .boolean(false)])
  }

  func testReviewRejectsOverBudgetEncodedPayloadBeforeSubmitting() async throws {
    let questions = (1...3).map { question("long\($0)", "textarea") }
    let initial = try formData(questions: questions)
    let transport = PublicFormFixture([.get(initial)])
    let client = PublicFormsClient(transport: transport)
    let link = try source()
    let form = try await client.load(link, requireCurrent: {})
    let value: PublicFormAnswer = .text(String(repeating: "日", count: 20_000))
    let answers = ["long1": value, "long2": value, "long3": value]
    XCTAssertThrowsError(try form.validate(answers))
    do {
      _ = try await client.submit(answers, for: form, at: link, requireCurrent: {})
      XCTFail("Over-budget payload accepted")
    } catch { XCTAssertEqual(error as? PublicFormsError, .invalidAnswers) }
    let methods = await transport.requests.map(\.httpMethod)
    XCTAssertEqual(methods, ["GET"])
  }

  func testChangedFormRedirectOrStaleAdmissionPreventsThePost() async throws {
    let initial = try formData()
    let changedBodies = [
      try formData(title: "Other survey"), try formData(revision: "deadbe00"),
    ]
    let link = try source()
    for changed in changedBodies {
      let transport = PublicFormFixture([.get(initial), .get(changed)])
      let client = PublicFormsClient(transport: transport)
      let form = try await client.load(link, requireCurrent: {})
      do {
        _ = try await client.submit([:], for: form, at: link, requireCurrent: {})
        XCTFail("A changed form proceeded to submit")
      } catch {
        XCTAssertEqual(error as? PublicFormsError, .changed)
      }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(methods, ["GET", "GET"])
    }
    let retired = PublicFormFixture([.get(initial), .get(initial)])
    let client = PublicFormsClient(transport: retired)
    let form = try await client.load(link, requireCurrent: {})
    do {
      _ = try await client.submit([:], for: form, at: link) {
        if await retired.requests.count > 1 { throw CancellationError() }
      }
      XCTFail("Retired session proceeded to submit")
    } catch { XCTAssertTrue(error is CancellationError) }
    let methods = await retired.requests.map(\.httpMethod)
    XCTAssertEqual(methods, ["GET", "GET"])
    let redirected = PublicFormsClient(transport: PublicFormFixture([.redirected(initial)]))
    do {
      _ = try await redirected.load(link, requireCurrent: {})
      XCTFail("Unexpected response URL accepted")
    } catch { XCTAssertEqual(error as? PublicFormsError, .unavailable) }
  }

  func testRejectsDuplicateFormObjectMembersIncludingEscapedAliases() throws {
    let link = try source()
    let json = #"""
      {"revision":"deadbeef","settings":{"acceptingResponses":true},"title":"Survey",
      "description":"Quoted text: \"revision\": 1","fields":[
        {"\u0069d":"field_123","label":"First","description":"","type":"text","required":false},
        {"id":"field_456","label":"Second","description":"","type":"text","required":false}
      ]}
      """#
    XCTAssertEqual(
      try PublicFormDecoder.read(Data(json.utf8), source: link).fields.map(\.id),
      ["field_123", "field_456"])

    let replacements = [
      (#""revision":"deadbeef""#, #""revision":"deadbeef","revision":"deadbeef""#),
      (#""acceptingResponses":true"#, #""\u0061cceptingResponses":true,"acceptingResponses":true"#),
      (#""\u0069d":"field_123""#, #""\u0069d":"field_123","id":"field_123""#),
      (#""required":false"#, #""required":true,"\u0072equired":false"#),
    ]
    for (source, expanded) in replacements {
      let ambiguous = json.replacingOccurrences(of: source, with: expanded)
      XCTAssertNotEqual(ambiguous, json)
      XCTAssertThrowsError(try PublicFormDecoder.read(Data(ambiguous.utf8), source: link)) {
        XCTAssertEqual($0 as? PublicFormsError, .invalidForm)
      }
    }
  }

  func testReceiptMustMatchAndFailuresNeverReplayThePost() async throws {
    let initial = try formData()
    let link = try source()
    for (step, expected) in [
      (PublicFormFixture.Step.receipt(201, true, matchingID: true), PublicFormsError.uncertain),
      (.receipt(200, true, matchingID: false), .uncertain),
      (.ambiguousReceipt(#"submission\u0049d"#), .uncertain),
      (.ambiguousReceipt("submissionId"), .uncertain),
      (.status(500), .uncertain),
      (.lostReply, .uncertain),
      (.status(409), .rejected),
    ] {
      let transport = PublicFormFixture([.get(initial), .get(initial), step])
      let client = PublicFormsClient(transport: transport)
      let form = try await client.load(link, requireCurrent: {})
      do {
        _ = try await client.submit([:], for: form, at: link, requireCurrent: {})
        XCTFail("Invalid receipt accepted")
      } catch { XCTAssertEqual(error as? PublicFormsError, expected) }
      let methods = await transport.requests.map(\.httpMethod)
      XCTAssertEqual(methods, ["GET", "GET", "POST"])
    }
    let transport = PublicFormFixture([
      .get(initial), .get(initial), .receipt(200, true, matchingID: true),
    ])
    let client = PublicFormsClient(transport: transport)
    let form = try await client.load(link, requireCurrent: {})
    let outcome = try await client.submit([:], for: form, at: link, requireCurrent: {})
    XCTAssertEqual(outcome, .duplicate)
  }

  private func source() throws -> PublicFormLink {
    try PublicFormLink(
      pasted: "https://cloud.example.invalid:8443/forms-api/p/\(token)", accountServer: server)
  }

  private func formData(
    title: String = "Project survey", revision: String = "deadbeef", accepting: Bool = true,
    questions: [[String: Any]]? = nil
  ) throws -> Data {
    try JSONSerialization.data(withJSONObject: [
      "title": title, "description": "Development sample",
      "fields": questions ?? [question("summary", "text")],
      "settings": ["acceptingResponses": accepting], "revision": revision,
    ])
  }

  private func question(_ id: String, _ kind: String, _ extra: [String: Any] = [:]) -> [String: Any]
  {
    ["id": id, "type": kind, "label": "Question \(id)", "description": "", "required": false]
      .merging(extra) { _, value in value }
  }

  private var allFields: [[String: Any]] {
    let options = [["id": "a", "label": "First"], ["id": "b", "label": "Second"]]
    return [
      question("text", "text", ["minLength": 2, "required": true]),
      question("textarea", "textarea"),
      question("number", "number", ["min": 0, "max": 10]), question("email", "email"),
      question("url", "url"), question("radio", "radio", ["options": options]),
      question("checkbox", "checkbox", ["options": options, "maxChoices": 1]),
      question("select", "select", ["options": options]),
      question("boolean", "boolean", ["required": true]),
      question("date", "date"), question("time", "time"),
    ]
  }
}

private actor PublicFormFixture: HTTPTransport {
  enum Step: Sendable {
    case get(Data)
    case redirected(Data)
    case receipt(Int, Bool, matchingID: Bool)
    case ambiguousReceipt(String)
    case status(Int)
    case lostReply
  }

  private var steps: [Step]
  private(set) var requests: [URLRequest] = []

  init(_ steps: [Step]) { self.steps = steps }

  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> HTTPResponse {
    requests.append(request)
    guard !steps.isEmpty else { throw PublicFormsError.unavailable }
    switch steps.removeFirst() {
    case .get(let bytes):
      XCTAssertEqual(request.httpMethod, "GET")
      XCTAssertEqual(maximumResponseBytes, FormPreview.maximumBytes)
      return HTTPResponse(status: 200, body: bytes, url: request.url)
    case .redirected(let bytes):
      return HTTPResponse(
        status: 200, body: bytes,
        url: URL(string: "https://other.example.invalid/forms-api/v1/public"))
    case .receipt(let code, let duplicate, let matchingID):
      XCTAssertEqual(request.httpMethod, "POST")
      let parsed = try JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody))
      let payload = try XCTUnwrap(parsed as? [String: Any])
      let id = matchingID ? try XCTUnwrap(payload["submissionId"] as? String) : "different"
      let body = try JSONSerialization.data(withJSONObject: [
        "submissionId": id, "duplicate": duplicate,
      ])
      return HTTPResponse(status: code, body: body, url: request.url)
    case .ambiguousReceipt(let key):
      let parsed = try JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody))
      let payload = try XCTUnwrap(parsed as? [String: Any])
      let id = try XCTUnwrap(payload["submissionId"] as? String)
      let body = Data(#"{"submissionId":"\#(id)","\#(key)":"\#(id)","duplicate":false}"#.utf8)
      return HTTPResponse(status: 201, body: body, url: request.url)
    case .status(let code):
      return HTTPResponse(status: code, body: Data(), url: request.url)
    case .lostReply:
      throw PublicFormsError.unavailable
    }
  }
}
