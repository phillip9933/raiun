import Foundation
import RaiunCore
import XCTest

@testable import Raiun

final class ClientCertificateInputTests: XCTestCase {
  func testCertificatePickerAcceptsOnlyLocalPKCS12Selections() throws {
    let admitted = ["file:///private/example/Fixture.p12", "file:///private/example/Fixture.PFX"]
    for value in admitted {
      XCTAssertTrue(ClientCertificateInput.admits(try XCTUnwrap(URL(string: value))))
    }

    let rejected = [
      "https://example.invalid/Fixture.p12", "file://example.invalid/Fixture.pfx",
      "file:///private/example/Fixture.p12?unexpected", "file:///private/example/Fixture.p12#extra",
      "file:///private/example/%2E%2E/Fixture.p12", "file:///private/example/alias%2FFixture.p12",
      "file:///private/example/Invalid%00.pfx", "file:///private/example/Fixture.txt",
      "file:///private/example/Folder.p12/",
    ]
    for value in rejected {
      XCTAssertFalse(ClientCertificateInput.admits(try XCTUnwrap(URL(string: value))))
    }
  }

  func testInvalidatedAttemptCannotOpenSelectedFile() throws {
    let ticket = ClientCertificateProbeTicket()
    ticket.invalidate()

    let file = try XCTUnwrap(URL(string: "file:///private/example/Fixture.p12"))
    XCTAssertThrowsError(try ClientCertificateInput.read(file, ticket: ticket)) {
      XCTAssertTrue($0 is CancellationError)
    }
  }
}
