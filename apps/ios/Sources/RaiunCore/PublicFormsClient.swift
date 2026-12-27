import Foundation

public enum PublicFormSubmission: Equatable, Sendable {
  case submitted, duplicate
}

struct PublicFormSubmissionBody: Encodable {
  let revision: String
  let submissionId: String
  let answers: [String: PublicFormAnswer]

  func encoded() throws -> Data {
    let body = try JSONEncoder().encode(self)
    guard body.count <= 128 * 1_024 else { throw PublicFormsError.invalidAnswers }
    return body
  }
}

/// This client never receives account credentials or a browsing connection.
public struct PublicFormsClient: Sendable {
  private static let maximumReceiptBytes = 8 * 1_024
  private static let rejected = [400, 403, 404, 409, 413, 422, 429]

  private let transport: any HTTPTransport
  private let disallowsCellular: Bool

  public init(disallowsCellular: Bool = false) {
    self.init(transport: PublicFormsTransport(), disallowsCellular: disallowsCellular)
  }

  init(transport: any HTTPTransport, disallowsCellular: Bool = false) {
    self.transport = transport
    self.disallowsCellular = disallowsCellular
  }

  public func load(
    _ link: PublicFormLink, requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> PublicForm {
    let request = request(link.endpoint, method: "GET")
    try await Self.admit(requireCurrent)
    let response: HTTPResponse
    do {
      response = try await transport.send(request, maximumResponseBytes: FormPreview.maximumBytes)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      try Task.checkCancellation()
      throw PublicFormsError.unavailable
    }
    try await Self.admit(requireCurrent)
    guard response.status == 200, Self.matches(response, request) else {
      throw PublicFormsError.unavailable
    }
    let form = try PublicFormDecoder.read(response.body, source: link)
    try await Self.admit(requireCurrent)
    return form
  }

  public func submit(
    _ answers: [String: PublicFormAnswer], for form: PublicForm, at link: PublicFormLink,
    requireCurrent: @escaping @Sendable () async throws -> Void
  ) async throws -> PublicFormSubmission {
    guard link == form.source else { throw PublicFormsError.changed }
    let submission = PublicFormSubmissionBody(
      revision: form.revision, submissionId: UUID().uuidString.lowercased(),
      answers: try form.validatedAnswers(answers))
    let body = try submission.encoded()
    let fresh = try await load(link, requireCurrent: requireCurrent)
    guard form.matches(fresh) else { throw PublicFormsError.changed }

    let endpoint = link.endpoint.appendingPathComponent("submissions", isDirectory: false)
    var request = request(endpoint, method: "POST")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = body
    try await Self.admit(requireCurrent)
    let response: HTTPResponse
    do {
      response = try await transport.send(request, maximumResponseBytes: Self.maximumReceiptBytes)
      try await Self.admit(requireCurrent)
    } catch {
      // A failed or cancelled response can follow an accepted submission.
      throw PublicFormsError.uncertain
    }
    guard Self.matches(response, request) else { throw PublicFormsError.uncertain }
    if Self.rejected.contains(response.status) { throw PublicFormsError.rejected }
    return try Self.receipt(response, expected: submission.submissionId)
  }

  private func request(_ endpoint: URL, method: String) -> URLRequest {
    var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData)
    request.httpMethod = method
    request.httpShouldHandleCookies = false
    if disallowsCellular { request.allowsCellularAccess = false }
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    return request
  }

  private static func matches(_ response: HTTPResponse, _ request: URLRequest) -> Bool {
    guard let returned = response.url, let expected = request.url, response.contentRange == nil
    else { return false }
    return returned.absoluteString.utf8.elementsEqual(expected.absoluteString.utf8)
  }

  private static func receipt(_ response: HTTPResponse, expected: String) throws
    -> PublicFormSubmission
  {
    guard response.status == 200 || response.status == 201,
      let receipt = try? PublicFormDecoder.object(response.body, maximumBytes: maximumReceiptBytes),
      let id = receipt["submissionId"] as? String, id.utf8.elementsEqual(expected.utf8),
      let duplicate = try? PublicFormDecoder.boolean(receipt["duplicate"])
    else { throw PublicFormsError.uncertain }
    switch (response.status, duplicate) {
    case (201, false): return .submitted
    case (200, true): return .duplicate
    default: throw PublicFormsError.uncertain
    }
  }

  private static func admit(_ requireCurrent: @Sendable () async throws -> Void) async throws {
    try Task.checkCancellation()
    try await requireCurrent()
    try Task.checkCancellation()
  }
}
