#if os(iOS) && targetEnvironment(simulator)
  import Foundation
  import XCTest

  @testable import RaiunCore

  @MainActor
  final class ClientCertificateProbeNativeTests: XCTestCase {
    private struct Fixture: Decodable {
      let origin: URL
      let plain: URL
      let redirect: URL
      let untrusted: URL
      let passphrase: String
    }

    func testMemoryOnlyIdentityAndSystemTrustIsolation() async throws {
      guard let resource = Bundle.module.url(forResource: "NativeTLSFixture", withExtension: nil),
        FileManager.default.fileExists(
          atPath: resource.appendingPathComponent("fixture.json").path)
      else {
        throw XCTSkip("Run the dedicated disposable Simulator TLS fixture.")
      }
      let fixture = try JSONDecoder().decode(
        Fixture.self, from: Data(contentsOf: resource.appendingPathComponent("fixture.json")))
      let pkcs12 = try Data(contentsOf: resource.appendingPathComponent("client.p12"))
      let admitted = try ClientCertificateProbe(server: fixture.origin)
      let accepted = try await admitted.check(
        pkcs12: pkcs12, passphrase: fixture.passphrase,
        requireCurrent: {}, ticket: ClientCertificateProbeTicket())
      XCTAssertEqual(accepted, .identityOffered(statusCode: 200))

      let ordinary = try await URLSessionTransport().send(
        URLRequest(url: fixture.origin), maximumResponseBytes: 1)
      XCTAssertEqual(ordinary.status, 200)

      let plain = try ClientCertificateProbe(server: fixture.plain)
      let noChallenge = try await plain.check(
        pkcs12: pkcs12, passphrase: fixture.passphrase,
        requireCurrent: {}, ticket: ClientCertificateProbeTicket())
      XCTAssertEqual(noChallenge, .noClientCertificateChallenge(statusCode: 200))

      let redirect = try ClientCertificateProbe(server: fixture.redirect)
      do {
        _ = try await redirect.check(
          pkcs12: pkcs12, passphrase: fixture.passphrase,
          requireCurrent: {}, ticket: ClientCertificateProbeTicket())
        XCTFail("The redirect response must be rejected.")
      } catch let error as CloudError {
        XCTAssertEqual(error, .invalidResponse)
      }

      let untrusted = try ClientCertificateProbe(server: fixture.untrusted)
      do {
        _ = try await untrusted.check(
          pkcs12: pkcs12, passphrase: fixture.passphrase,
          requireCurrent: {}, ticket: ClientCertificateProbeTicket())
        XCTFail("The origin with an uninstalled root must fail system trust.")
      } catch let error as CloudError {
        XCTAssertEqual(error, .network)
      }
    }
  }
#endif
