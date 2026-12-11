import Foundation
import XCTest

@testable import RaiunCore

final class ClientCertificateProbeTests: XCTestCase {
  func testTicketAllowsAtMostOneIdentityAndRefusesARevokedOffer() {
    let admitted = ClientCertificateProbeTicket()
    XCTAssertTrue(admitted.claimIdentityOffer())
    XCTAssertTrue(admitted.isCurrent)
    XCTAssertFalse(admitted.claimIdentityOffer())
    admitted.invalidate()
    XCTAssertFalse(admitted.isCurrent)

    let revoked = ClientCertificateProbeTicket()
    revoked.invalidate()
    XCTAssertFalse(revoked.claimIdentityOffer())
  }

  func testRejectsOversizedPKCS12BeforeRouteOrImport() async throws {
    let probe = try ClientCertificateProbe(server: XCTUnwrap(URL(string: "https://example.test")))
    do {
      _ = try await probe.check(
        pkcs12: Data(repeating: 1, count: ClientCertificateProbe.maximumPKCS12Bytes + 1),
        passphrase: "synthetic", requireCurrent: {}, ticket: ClientCertificateProbeTicket())
      XCTFail("Oversized identity data must be rejected.")
    } catch let error as CloudError {
      XCTAssertEqual(error, .invalidCredential)
    }
  }

  func testRejectsOversizedPassphraseBeforeRouteOrImport() async throws {
    let probe = try ClientCertificateProbe(server: XCTUnwrap(URL(string: "https://example.test")))
    do {
      _ = try await probe.check(
        pkcs12: Data([1]),
        passphrase: String(repeating: "x", count: 4_097),
        requireCurrent: {}, ticket: ClientCertificateProbeTicket())
      XCTFail("Oversized passphrases must be rejected.")
    } catch let error as CloudError {
      XCTAssertEqual(error, .invalidCredential)
    }
  }

  func testInvalidatedOwnerTicketStopsBeforeIdentityImportOrTransport() async throws {
    let probe = try ClientCertificateProbe(server: XCTUnwrap(URL(string: "https://example.test")))
    let ticket = ClientCertificateProbeTicket()
    ticket.invalidate()
    do {
      _ = try await probe.check(
        pkcs12: Data([1]), passphrase: "synthetic", requireCurrent: {}, ticket: ticket)
      XCTFail("An invalidated owner ticket must stop the probe.")
    } catch is CancellationError {
      // Expected. The invalid fixture would fail import if transport admission were reached.
    }
  }
}
