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

      let browsingCertificate = try FileBrowsingClientCertificate(
        server: fixture.origin, pkcs12: pkcs12, passphrase: fixture.passphrase)
      let browsingTransport = FileBrowsingConnectionTransport(
        server: fixture.origin, disallowsCellular: true, certificate: browsingCertificate,
        requireCurrent: {})
      let browsingClient = OpenCloudClient(
        account: CloudAccount(id: "fixture", server: fixture.origin, displayName: "Fixture"),
        transport: browsingTransport)
      let authorization = AccessCredential.basic(username: "fixture", password: "synthetic")
      let spaces = try await browsingClient.listSpaces(credential: authorization)
      XCTAssertTrue(spaces.isEmpty)
      try await verifyDownload(from: fixture.origin, over: browsingTransport, using: authorization)

      let wrongOrigin = OpenCloudClient(
        account: CloudAccount(id: "other", server: fixture.plain, displayName: "Other"),
        transport: FileBrowsingConnectionTransport(
          server: fixture.plain, disallowsCellular: true, certificate: browsingCertificate,
          requireCurrent: {}))
      do {
        _ = try await wrongOrigin.listSpaces(credential: authorization)
        XCTFail("An identity from another origin must stop the request before TLS.")
      } catch let error as CloudError {
        XCTAssertEqual(error, .invalidEndpoint)
      }

      browsingCertificate.revoke()
      do {
        _ = try await browsingClient.listSpaces(credential: authorization)
        XCTFail("A revoked certificate must stop a subsequent listing before TLS.")
      } catch is CancellationError {}

      let plain = try ClientCertificateProbe(server: fixture.plain)
      let noChallenge = try await plain.check(
        pkcs12: pkcs12, passphrase: fixture.passphrase,
        requireCurrent: {}, ticket: ClientCertificateProbeTicket())
      XCTAssertEqual(noChallenge, .noClientCertificateChallenge(statusCode: 200))

      let requiredOnPlain = try FileBrowsingClientCertificate(
        server: fixture.plain, pkcs12: pkcs12, passphrase: fixture.passphrase)
      let requiredBrowsingClient = OpenCloudClient(
        account: CloudAccount(id: "plain", server: fixture.plain, displayName: "Plain"),
        transport: FileBrowsingConnectionTransport(
          server: fixture.plain, disallowsCellular: true, certificate: requiredOnPlain,
          requireCurrent: {}))
      do {
        _ = try await requiredBrowsingClient.listSpaces(credential: authorization)
        XCTFail("A configured identity must not accept reads without a certificate challenge.")
      } catch let error as CloudError {
        XCTAssertEqual(error, .invalidResponse)
      }

      let redirect = try ClientCertificateProbe(server: fixture.redirect)
      do {
        _ = try await redirect.check(
          pkcs12: pkcs12, passphrase: fixture.passphrase,
          requireCurrent: {}, ticket: ClientCertificateProbeTicket())
        XCTFail("The redirect response must be rejected.")
      } catch let error as CloudError {
        XCTAssertEqual(error, .invalidResponse)
      }
      let redirectIdentity = try FileBrowsingClientCertificate(
        server: fixture.redirect, pkcs12: pkcs12, passphrase: fixture.passphrase)
      let redirectClient = OpenCloudClient(
        account: CloudAccount(id: "redirect", server: fixture.redirect, displayName: "Redirect"),
        transport: FileBrowsingConnectionTransport(
          server: fixture.redirect, disallowsCellular: true, certificate: redirectIdentity,
          requireCurrent: {}))
      do {
        _ = try await redirectClient.listSpaces(credential: authorization)
        XCTFail("The authenticated listing must never follow a redirect.")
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

    private func verifyDownload(
      from server: URL, over transport: FileBrowsingConnectionTransport,
      using authorization: AccessCredential
    ) async throws {
      let root = server.appendingPathComponent("dav/spaces/root$space")
      let file = root.appendingPathComponent("fixture.txt")
      var request = URLRequest(url: file)
      request.httpMethod = "GET"
      request.setValue(try authorization.header(), forHTTPHeaderField: "Authorization")
      request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      request.setValue("\"fixture-v1\"", forHTTPHeaderField: "If-Match")
      let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: directory) }
      let expected = Data("fixture-content".utf8)
      let saved = try await transport.downloader(for: file, in: root).download(
        request: request, expectedETag: "\"fixture-v1\"", expectedLength: Int64(expected.count),
        destination: directory.appendingPathComponent("fixture.txt"))
      XCTAssertEqual(try Data(contentsOf: saved), expected)
    }
  }
#endif
