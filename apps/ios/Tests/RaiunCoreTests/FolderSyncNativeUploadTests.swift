#if os(iOS)
  import Foundation
  import XCTest

  @testable import RaiunCore

  @MainActor
  final class FolderSyncNativeUploadTests: XCTestCase {
    private struct Fixture: Decodable {
      let port: UInt16
    }

    func testNativeTwoWaySyncSendsAnEmptyConditionalCreate() async throws {
      try await send(name: "empty.bin", bytes: Data(), condition: .createOnly, status: 201)
    }

    func testNativeTwoWaySyncSendsAnEmptyConditionalReplacement() async throws {
      try await send(
        name: "empty-replacement.bin", bytes: Data(),
        condition: .replace(expectedETag: #""original""#), status: 204)
    }

    func testNativeTwoWaySyncSendsAConditionalReplacement() async throws {
      try await send(
        name: "body.bin", bytes: Data("Raiun synthetic sync bytes\n".utf8),
        condition: .replace(expectedETag: #""original""#), status: 204)
    }

    private func send(name: String, bytes: Data, condition: UploadCondition, status: Int)
      async throws
    {
      guard let directory = Bundle.module.url(forResource: "NativeTLSFixture", withExtension: nil),
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("sync.json").path)
      else { throw XCTSkip("Run the dedicated disposable Simulator sync fixture.") }
      let fixture = try JSONDecoder().decode(
        Fixture.self, from: Data(contentsOf: directory.appendingPathComponent("sync.json")))
      let server = try XCTUnwrap(URL(string: "https://localhost:\(fixture.port)"))
      let root = server.appendingPathComponent("dav/spaces/sync")
      let client = OpenCloudClient(
        account: CloudAccount(id: "fixture", server: server, displayName: "Synthetic"))
      let space = CloudSpace(id: "sync", name: "Fixture", davRoot: root, rootItemID: "fixture-root")
      let stage = try FolderSyncStage(expectedSize: Int64(bytes.count))
      defer { XCTAssertNoThrow(try stage.discard()) }
      try stage.append(bytes)
      try stage.seal()
      let url = root.appendingPathComponent(name)
      let request = try client.uploadRequest(
        to: url, in: space, length: Int64(bytes.count), contentType: "application/octet-stream",
        condition: condition, credential: .bearer("raiun-simulator-fixture"))
      let response = try await client.sendSyncStage(
        request, stage: stage, expected: [status], requireCurrent: { try Task.checkCancellation() })
      XCTAssertEqual(response.status, status)
      XCTAssertEqual(response.url, url)
    }
  }
#endif
