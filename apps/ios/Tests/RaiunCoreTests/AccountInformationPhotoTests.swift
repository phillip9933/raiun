import Foundation
import XCTest

@testable import RaiunCore

final class AccountInformationPhotoTests: XCTestCase {
  private let server = URL(string: "https://cloud.example.test/install")!

  func testExactAuthenticatedPhotoReadWithBoundedTransientBytes() async throws {
    let transport = PhotoTransport(body: Data([1, 2]))
    let bytes = try await AccountInformationClient(server: server, transport: transport)
      .readPhoto(credential: .bearer("synthetic"))
    XCTAssertEqual(bytes, Data([1, 2]))
    let requests = await transport.requests
    let request = try XCTUnwrap(requests.first)
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(
      request.url?.absoluteString, "https://cloud.example.test/install/graph/v1.0/me/photo/$value")
    XCTAssertEqual(request.httpMethod, "GET")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "image/jpeg, image/png")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
    XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
    XCTAssertFalse(request.httpShouldHandleCookies)
    let bounds = await transport.bounds
    XCTAssertEqual(bounds, [10 * 1_024 * 1_024])
  }

  func testMissingPhotoAndStrictResponseRejections() async throws {
    let absent = try await AccountInformationClient(
      server: server, transport: PhotoTransport(status: 404)
    )
    .readPhoto(credential: .bearer("synthetic"))
    XCTAssertNil(absent)
    for transport in [
      PhotoTransport(status: 302), PhotoTransport(status: 401), PhotoTransport(status: 206),
      PhotoTransport(body: Data()), PhotoTransport(contentRange: "bytes 0-1/2"),
      PhotoTransport(url: URL(string: "https://outside.example.test/photo")!),
      PhotoTransport(
        body: Data(repeating: 0, count: AccountInformationPhotoPolicy.maximumBytes + 1)),
    ] {
      do {
        _ = try await AccountInformationClient(server: server, transport: transport)
          .readPhoto(credential: .bearer("synthetic"))
        XCTFail("An invalid photo response must be refused.")
      } catch { XCTAssertNotNil(error as? CloudError) }
    }
  }

  func testAuthorityWithdrawalAndCancellationNeverPublishPhotoBytes() async throws {
    let transport = PhotoTransport()
    do {
      _ = try await AccountInformationClient(server: server, transport: transport)
        .readPhoto(credential: .bearer("synthetic")) { throw CancellationError() }
      XCTFail("Withdrawn authority must stop the request.")
    } catch is CancellationError {}
    let requests = await transport.requests
    XCTAssertTrue(requests.isEmpty)
    let authority = PhotoAuthority()
    do {
      _ = try await AccountInformationClient(server: server, transport: transport)
        .readPhoto(credential: .bearer("synthetic")) { try await authority.check() }
      XCTFail("An old response must not be published.")
    } catch is CancellationError {}
    let sent = await transport.requests
    XCTAssertEqual(sent.count, 1)
  }

  func testHardDimensionsAndContainerBoundaries() {
    XCTAssertTrue(AccountInformationPhotoPolicy.admits(width: 4096, height: 4096))
    for dimensions in [(0, 1), (1, -1), (8193, 1), (4097, 4097), (Int.max, Int.max)] {
      XCTAssertFalse(
        AccountInformationPhotoPolicy.admits(width: dimensions.0, height: dimensions.1))
    }
    XCTAssertEqual(AccountInformationPhotoPolicy.format(Data([255, 216, 255, 217])), .jpeg)
    XCTAssertNil(AccountInformationPhotoPolicy.format(Data([255, 216, 255, 217, 0])))
    XCTAssertNil(AccountInformationPhotoPolicy.format(Data("GIF89a".utf8)))
    let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
    let end: [UInt8] = [0, 0, 0, 0, 73, 69, 78, 68, 0, 0, 0, 0]
    // Container admission is followed by ImageIO's complete-image/type validation.
    XCTAssertEqual(AccountInformationPhotoPolicy.format(Data(signature + end)), .png)
    for chunk in [[97, 99, 84, 76], [102, 99, 84, 76], [102, 100, 65, 84]] as [[UInt8]] {
      XCTAssertNil(
        AccountInformationPhotoPolicy.format(
          Data(signature + [0, 0, 0, 0] + chunk + [0, 0, 0, 0] + end)))
    }
    XCTAssertNil(
      AccountInformationPhotoPolicy.format(Data(signature + [255, 255, 255, 255] + end)))
  }
}

private actor PhotoAuthority {
  private var count = 0
  func check() throws {
    count += 1
    if count > 2 { throw CancellationError() }
  }
}

private actor PhotoTransport: HTTPTransport {
  private let body: Data
  private let status: Int
  private let url: URL?
  private let contentRange: String?
  private(set) var requests: [URLRequest] = []
  private(set) var bounds: [Int] = []
  init(body: Data = Data([1]), status: Int = 200, url: URL? = nil, contentRange: String? = nil) {
    self.body = body
    self.status = status
    self.url = url
    self.contentRange = contentRange
  }
  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> HTTPResponse {
    requests.append(request)
    bounds.append(maximumResponseBytes)
    return HTTPResponse(
      status: status, body: body, contentRange: contentRange, url: url ?? request.url)
  }
}
