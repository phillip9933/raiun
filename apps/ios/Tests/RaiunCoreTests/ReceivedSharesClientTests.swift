import Foundation
import XCTest

@testable import RaiunCore

final class ReceivedSharesClientTests: XCTestCase {
  private let account = SearchFixtures.account
  private var endpoint: URL {
    account.server.appendingPathComponent("graph/v1beta1/me/drive/sharedWithMe")
  }

  func testExactPagesProjectOnlyDisplayRows() async throws {
    let next = try XCTUnwrap(URL(string: "?page=2", relativeTo: endpoint)?.absoluteURL)
    let transport = SearchFixtureTransport([
      response(
        """
        {"value":[{"id":"mount-a","name":"Team docs","@UI.Hidden":true,
          "remoteItem":{"id":"folder-a","folder":{},"createdBy":{"user":{"id":"owner-test"}},
          "webDavUrl":"\(account.server.absoluteString)/dav/spaces/synthetic/folder"}}],
          "@odata.nextLink":"?page=2"}
        """
      ),
      response(
        """
        {"value":[{"id":"mount-b","file":{},
          "remoteItem":{"id":"file-b","name":"Meeting notes.txt"}}]}
        """, at: next),
    ])
    let rows = try await ReceivedSharesClient(account: account, transport: transport)
      .list(credential: SearchFixtures.credential)
    XCTAssertEqual(rows.map(\.name), ["Team docs", "Meeting notes.txt"])
    XCTAssertEqual(rows.map(\.isFolder), [true, false])
    XCTAssertEqual(rows.map(\.isHidden), [true, false])
    XCTAssertEqual(rows.map(\.id), [Data("mount-a".utf8), Data("mount-b".utf8)])
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.url), [endpoint, next])
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
    XCTAssertTrue(
      requests.allSatisfy {
        !$0.httpShouldHandleCookies && $0.value(forHTTPHeaderField: "Cache-Control") == "no-store"
          && $0.value(forHTTPHeaderField: "Authorization") != nil
      })
  }

  func testRefusesPageEscapeBeforeSecondAuthenticatedRequest() async throws {
    for next in ["https://other.example.test/graph/v1beta1/me/drive/sharedWithMe", "/another"] {
      let transport = SearchFixtureTransport([
        response(
          """
          {"value":[],"@odata.nextLink":"\(next)"}
          """)
      ])
      do {
        _ = try await ReceivedSharesClient(account: account, transport: transport)
          .list(credential: SearchFixtures.credential)
        XCTFail("A page outside the inventory endpoint was admitted")
      } catch { XCTAssertTrue(error is CloudError) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.url), [endpoint])
    }
  }

  func testAdmissionLossStopsPagination() async throws {
    let transport = SearchFixtureTransport([
      response(#"{"value":[],"@odata.nextLink":"?page=2"}"#)
    ])
    do {
      _ = try await ReceivedSharesClient(account: account, transport: transport)
        .list(credential: SearchFixtures.credential) {
          guard await transport.recorded().isEmpty else { throw CancellationError() }
        }
      XCTFail("A revoked scene produced an inventory")
    } catch { XCTAssertTrue(error is CancellationError) }
    let requests = await transport.recorded()
    XCTAssertEqual(requests.map(\.url), [endpoint])
  }

  func testRefusesInvalidPagesWithoutPublishingEarlierRows() async throws {
    let next = try XCTUnwrap(URL(string: "?page=2", relativeTo: endpoint)?.absoluteURL)
    let first = response(
      """
      {"value":[{"id":"mount-a","name":"Valid","remoteItem":{"id":"file-a","file":{}}}],
        "@odata.nextLink":"?page=2"}
      """)
    let invalid = [
      response(
        #"{"value":[{"id":"mount-a","name":"Duplicate","remoteItem":{"id":"b","file":{}}}]}"#,
        at: next),
      response(
        #"{"value":[{"id":"other","name":"Ambiguous","folder":{},"remoteItem":{"id":"b","file":{}}}]}"#,
        at: next),
      response(
        #"{"value":[{"id":"other","name":"Malformed","remoteItem":{"id":"b","file":true}}]}"#,
        at: next),
      response(
        #"{"value":[{"id":"other","name":"Wrong server","remoteItem":{"id":"b","file":{},"webDavUrl":"https://foreign.example.test/dav/item"}}]}"#,
        at: next),
      response(#"{"value":[]}"#, at: endpoint),
    ]
    for page in invalid {
      let transport = SearchFixtureTransport([first, page])
      do {
        _ = try await ReceivedSharesClient(account: account, transport: transport)
          .list(credential: SearchFixtures.credential)
        XCTFail("A malformed later page produced an inventory")
      } catch { XCTAssertTrue(error is CloudError) }
      let requests = await transport.recorded()
      XCTAssertEqual(requests.map(\.url), [endpoint, next])
    }
  }

  private func response(_ json: String, at url: URL? = nil) -> HTTPResponse {
    HTTPResponse(status: 200, body: Data(json.utf8), url: url ?? endpoint)
  }
}
