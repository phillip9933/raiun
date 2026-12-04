#if os(iOS) && targetEnvironment(simulator)
  import Foundation
  import Security
  import XCTest

  @testable import RaiunCore

  @MainActor
  final class ClientCertificateProbeNativeTests: XCTestCase {
    private struct Fixture: Decodable {
      let origin: URL
      let redirect: URL
      let untrusted: URL
      let passphrase: String
    }

    func testLoopbackTLSIdentityAndTrustIsolation() async throws {
      guard let resource = Bundle.module.url(forResource: "NativeTLSFixture", withExtension: nil),
        FileManager.default.fileExists(
          atPath: resource.appendingPathComponent("fixture.json").path)
      else {
        throw XCTSkip("Run the dedicated disposable Simulator TLS fixture.")
      }
      let fixture = try JSONDecoder().decode(
        Fixture.self, from: Data(contentsOf: resource.appendingPathComponent("fixture.json")))
      let identity = try loadIdentity(in: resource, passphrase: fixture.passphrase)

      let admitted = try ClientCertificateProbe(server: fixture.origin, admittedIdentity: identity)
      let accepted = try await admitted.status()
      XCTAssertEqual(accepted, 200)

      let ordinary = try await URLSessionTransport().send(
        URLRequest(url: fixture.origin), maximumResponseBytes: 1)
      XCTAssertEqual(ordinary.status, 200)

      let redirect = try ClientCertificateProbe(server: fixture.redirect, admittedIdentity: identity)
      do {
        _ = try await redirect.status()
        XCTFail("The redirect must fail the probe")
      } catch let error as CloudError {
        XCTAssertEqual(error, .invalidResponse)
      }

      let normalTrust = URLSession(configuration: .ephemeral)
      defer { normalTrust.invalidateAndCancel() }
      do {
        _ = try await normalTrust.data(from: fixture.untrusted)
        XCTFail("Foundation must refuse the uninstalled root")
      } catch let error as URLError {
        XCTAssertTrue(
          [.serverCertificateUntrusted, .serverCertificateHasUnknownRoot].contains(error.code))
      }

      let untrusted = try ClientCertificateProbe(
        server: fixture.untrusted, admittedIdentity: identity)
      do {
        _ = try await untrusted.status()
        XCTFail("The listener signed by the uninstalled root must fail system trust")
      } catch let error as CloudError {
        XCTAssertEqual(error, .network)
      }
    }

    private func loadIdentity(in resource: URL, passphrase: String) throws -> SecIdentity {
      let data = try Data(contentsOf: resource.appendingPathComponent("client.p12"))
      let options = [kSecImportExportPassphrase as String: passphrase]
      var imported: CFArray?
      let status = SecPKCS12Import(data as CFData, options as CFDictionary, &imported)
      XCTAssertEqual(status, errSecSuccess)
      let items = try XCTUnwrap(imported as? [[String: Any]])
      let identity = try XCTUnwrap(items.first?[kSecImportItemIdentity as String]) as CFTypeRef
      guard CFGetTypeID(identity) == SecIdentityGetTypeID() else {
        throw CocoaError(.fileReadCorruptFile)
      }
      // Security returned this CF object and its runtime type is checked above.
      return identity as! SecIdentity
    }
  }
#endif
