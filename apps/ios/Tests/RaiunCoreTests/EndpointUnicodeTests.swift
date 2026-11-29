import Foundation
import XCTest

@testable import RaiunCore

final class EndpointUnicodeTests: XCTestCase {
  func testSpaceOwnershipUsesExactUnicodeBytes() throws {
    let server = URL(string: "https://cloud.example.test")!
    let policy = try EndpointPolicy(server: server)
    let composed = server.appendingPathComponent("dav/spaces/Caf\u{00E9}")
    let decomposed = server.appendingPathComponent("dav/spaces/Cafe\u{0301}")
    // The fixture exercises linguistic equality without equating server paths.
    XCTAssertEqual(composed.path, decomposed.path)
    XCTAssertFalse(composed.path.utf8.elementsEqual(decomposed.path.utf8))
    XCTAssertNoThrow(try policy.resource(composed.appendingPathComponent("Plan.txt"), in: composed))
    XCTAssertNoThrow(
      try policy.resource(decomposed.appendingPathComponent("Plan.txt"), in: decomposed))
    XCTAssertThrowsError(
      try policy.resource(decomposed.appendingPathComponent("Plan.txt"), in: composed))
    XCTAssertThrowsError(
      try policy.resource(composed.appendingPathComponent("Plan.txt"), in: decomposed))
  }

  func testAccountBasePathAndGraphPaginationUseExactUnicodeBytes() throws {
    let origin = URL(string: "https://cloud.example.test")!
    let server = origin.appendingPathComponent("Caf\u{00E9}")
    let other = origin.appendingPathComponent("Cafe\u{0301}")
    let policy = try EndpointPolicy(server: server)
    XCTAssertNoThrow(try policy.davRoot(server.appendingPathComponent("dav/spaces/personal")))
    XCTAssertThrowsError(try policy.davRoot(other.appendingPathComponent("dav/spaces/personal")))
    XCTAssertNoThrow(try policy.graphPage(server.appendingPathComponent("graph/v1.0/me/drives")))
    XCTAssertThrowsError(try policy.graphPage(other.appendingPathComponent("graph/v1.0/me/drives")))
  }
}
