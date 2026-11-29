#if DEBUG
  import Foundation
  import XCTest

  @testable import Raiun

  final class PublicLinksUITestTraceTests: XCTestCase {
    private let marker = "RaiunPublicLinksUITestTransport-v1"

    func testSeparateSessionsRetainFirstFailureAndSessionBoundaries() throws {
      let trace = try isolatedTrace()
      do {
        var first = PublicLinksUITestTrace()
        try first.append(.sessionStarted, to: trace)
        try first.append(.createReceived, to: trace)
        try first.append(.createRejectedFields, to: trace)
      }
      do {
        var second = PublicLinksUITestTrace()
        try second.append(.sessionStarted, to: trace)
        try second.append(.createReceived, to: trace)
        try second.append(.createAccepted, to: trace)
      }
      XCTAssertEqual(
        try events(trace),
        [
          "sessionStarted", "createReceived", "createRejectedFields",
          "sessionStarted", "createReceived", "createAccepted",
        ])
    }

    func testMalformedAndOversizedPriorEvidenceIsNotRetained() throws {
      let old = ["createRejectedPassword"]
      let invalidObjects: [Any] = [
        ["marker": "wrong", "events": old],
        ["marker": marker, "events": old, "unexpected": "synthetic-only"],
        ["marker": marker],
        ["marker": marker, "events": "not an array"],
        ["marker": marker, "events": ["createRejectedPassword", "unknown-stage"]],
        ["marker": marker, "events": ["createRejectedPassword", 42]],
        ["marker": marker, "events": Array(repeating: "createRejectedPassword", count: 257)],
        ["not an envelope"],
      ]
      var invalid = try invalidObjects.map { try JSONSerialization.data(withJSONObject: $0) }
      invalid.append(Data("{invalid JSON".utf8))
      invalid.append(Data([0xFF, 0xFE]))
      var oversized = try encoded(old)
      oversized.append(Data(repeating: 0x20, count: 16_385 - oversized.count))
      invalid.append(oversized)
      for bytes in invalid {
        let trace = try isolatedTrace()
        try bytes.write(to: trace)
        var session = PublicLinksUITestTrace()
        try session.append(.sessionStarted, to: trace)
        XCTAssertEqual(try events(trace), ["sessionStarted"])
      }
    }

    func testTrimmingKeepsLatest256StagesAcrossSessionRestarts() throws {
      let trace = try isolatedTrace()
      let previous =
        ["sessionStarted", "createReceived"]
        + Array(repeating: "createRejectedFields", count: 254)
      try encoded(previous).write(to: trace)
      do {
        var session = PublicLinksUITestTrace()
        try session.append(.sessionStarted, to: trace)
        try session.append(.revokeReceived, to: trace)
      }
      let afterFirst = Array(previous.dropFirst(2)) + ["sessionStarted", "revokeReceived"]
      XCTAssertEqual(try events(trace), afterFirst)
      var next = PublicLinksUITestTrace()
      try next.append(.revokeAccepted, to: trace)
      let afterRestart = try events(trace)
      XCTAssertEqual(afterRestart, Array(afterFirst.dropFirst()) + ["revokeAccepted"])
      XCTAssertEqual(afterRestart.count, 256)
      XCTAssertLessThanOrEqual(try Data(contentsOf: trace).count, 16_384)
    }

    private func isolatedTrace() throws -> URL {
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "PublicLinksTrace-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      addTeardownBlock { try FileManager.default.removeItem(at: directory) }
      return directory.appendingPathComponent("PublicLinksUITestTrace.json")
    }

    private func encoded(_ events: [String]) throws -> Data {
      try JSONSerialization.data(withJSONObject: ["marker": marker, "events": events])
    }

    private func events(_ trace: URL) throws -> [String] {
      let object = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: trace)) as? [String: Any])
      XCTAssertEqual(Set(object.keys), ["marker", "events"])
      XCTAssertEqual(object["marker"] as? String, marker)
      return try XCTUnwrap(object["events"] as? [String])
    }
  }
#endif
