import Foundation
import XCTest

@testable import ProbePolicy

final class ProbePolicyTests: XCTestCase {
  func testReceiptRoundTripAndQuotedOrNoncanonicalIdentifierRefusal() throws {
    let token = "01234567-89ab-4def-8123-456789abcdef"
    let epoch = Probe.token()
    let receipt = Probe.Receipt(token: token, epoch: epoch, taskID: 7, route: .slow)
    let saved = Probe.State(epoch: epoch, gate: .admitted, receipt: receipt)
    let restored = try JSONDecoder().decode(Probe.State.self, from: JSONEncoder().encode(saved))
    XCTAssertEqual(restored.pending(taskID: 7, token: token)?.route, .slow)
    XCTAssertNil(restored.pending(taskID: 8, token: token))
    XCTAssertNil(restored.pending(taskID: 7, token: nil))
    for invalid in [token.uppercased(), "\"\(token)\"", token + "\n"] {
      XCTAssertFalse(Probe.isToken(invalid))
      XCTAssertNil(restored.pending(taskID: 7, token: invalid))
    }
  }

  func testSealedUnavailableAndRetiredEpochsDenyStaging() {
    let epoch = Probe.token()
    let receipt = Probe.Receipt(token: Probe.token(), epoch: epoch, taskID: 7, route: .slow)
    var state = Probe.State(epoch: epoch, gate: .admitted, receipt: receipt)
    XCTAssertTrue(state.permits(receipt, inCurrentProcess: true, protectedDataAvailable: true))
    XCTAssertFalse(state.permits(receipt, inCurrentProcess: false, protectedDataAvailable: true))
    XCTAssertFalse(state.permits(receipt, inCurrentProcess: true, protectedDataAvailable: false))
    state.gate = .sealed
    XCTAssertFalse(state.permits(receipt, inCurrentProcess: true, protectedDataAvailable: true))
    state.gate = .retired
    XCTAssertFalse(state.permits(receipt, inCurrentProcess: true, protectedDataAvailable: true))
    state.epoch = Probe.token()
    state.gate = .admitted
    XCTAssertFalse(state.permits(receipt, inCurrentProcess: true, protectedDataAvailable: true))
  }

  func testPayloadReadRequiresExactRegularFileSize() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(Probe.token())
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("payload")
    try Data(repeating: 42, count: Probe.size).write(to: file)
    XCTAssertEqual(try Probe.payload(at: file), Data(repeating: 42, count: Probe.size))
    let link = root.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    XCTAssertThrowsError(try Probe.payload(at: link))
    for size in [0, Probe.size - 1, Probe.size + 1] {
      try Data(repeating: 42, count: size).write(to: file)
      XCTAssertThrowsError(try Probe.payload(at: file))
    }
  }

  func testExactURLStrongETagSizeAndStatusAreIndependentRequirements() {
    let url = Probe.Route.normal.url
    let headers = ["ETag": Probe.etag, "Content-Length": String(Probe.size)]
    XCTAssertTrue(Probe.matches(route: .normal, replyURL: url, status: 200, headers: headers))
    XCTAssertFalse(
      Probe.matches(route: .redirect, replyURL: url, status: 200, headers: headers))
    XCTAssertFalse(Probe.matches(route: .normal, replyURL: url, status: 206, headers: headers))
    for (key, value) in [
      ("ETag", "W/\(Probe.etag)"),
      ("ETag", "\"another\""),
      ("etag", Probe.etag),
      ("Content-Length", "4095"),
      ("Content-Range", "bytes 0-4095/8192"),
      ("Content-Encoding", "gzip"),
    ] {
      var bad = headers
      bad[key] = value
      XCTAssertFalse(Probe.matches(route: .normal, replyURL: url, status: 200, headers: bad))
    }
  }
}
