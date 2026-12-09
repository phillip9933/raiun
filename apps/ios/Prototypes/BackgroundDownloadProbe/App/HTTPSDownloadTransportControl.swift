import CryptoKit
import Foundation
import UIKit

// Isolated Simulator probe only. This component does not stage or admit bytes.
// Supply these constants from generated Swift source, never from runtime URL input.
struct HTTPSFixturePin {
  let commit: String
  let url: URL
  let sha256: String
  let contentType: String

  var isCanonical: Bool {
    func hex(_ value: String, count: Int) -> Bool {
      value.utf8.count == count && value.utf8.allSatisfy {
        (48...57).contains($0) || (97...102).contains($0)
      }
    }
    let parts = url.pathComponents
    return hex(commit, count: 40) && hex(sha256, count: 64)
      && url.scheme == "https" && url.host == "raw.githubusercontent.com"
      && url.user == nil && url.password == nil && url.port == nil
      && url.query == nil && url.fragment == nil
      && parts.count > 4 && parts[1] == "phillip9933" && parts[2] == "raiun" && parts[3] == commit
      && !contentType.isEmpty
  }
}

@MainActor
final class HTTPSDownloadTransportControl: NSObject {
  private final class Attempt {
    let label: String
    var fileVerified = false
    var metricsVerified = true
    var metricsKnown = false
    var redirected = false
    init(_ label: String) { self.label = label }
  }

  private var pin: HTTPSFixturePin?
  private var sessions: [URLSession] = []
  private var attempts: [ObjectIdentifier: Attempt] = [:]
  private var results: [String: String] = [:]
  private var diagnostics: [String: String] = [:]
  private let report: (String) -> Void

  init(report: @escaping (String) -> Void) { self.report = report }

  // Caller must use the existing foreground synthetic-admission guard.
  // No callback or receipt from the ordinary staging probe is reused here.
  func run(pin: HTTPSFixturePin) {
    guard ProcessInfo.processInfo.arguments.contains("--probe-pinned-https"),
      UIApplication.shared.applicationState == .active,
      pin.isCanonical, attempts.isEmpty
    else {
      report("HTTPS transport control refused setup.")
      return
    }
    self.pin = pin
    results.removeAll()
    diagnostics.removeAll()
    queue(label: "foreground", config: .ephemeral, pin: pin)
    report("HTTPS foreground control queued.")
  }

  private func queueBackground(pin: HTTPSFixturePin) {
    let background = URLSessionConfiguration.background(
      withIdentifier: "app.raiun.scratch.https-transport-control.v1")
    background.isDiscretionary = false
    // This comparison is process-local. It does not request relaunch evidence.
    background.sessionSendsLaunchEvents = false
    queue(label: "background", config: background, pin: pin)
  }

  private func queue(label: String, config: URLSessionConfiguration, pin: HTTPSFixturePin) {
    config.httpShouldSetCookies = false
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForResource = 60
    config.httpMaximumConnectionsPerHost = 1
    let session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
    sessions.append(session)
    attempts[ObjectIdentifier(session)] = Attempt(label)
    var request = URLRequest(url: pin.url)
    request.httpMethod = "GET"
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    // Pinned SHA256 identifies these bytes. Raw hosting is not required
    // to implement the loopback fixture's custom strong ETag contract.
    session.downloadTask(with: request).resume()
  }

  private func verify(_ session: URLSession, task: URLSessionDownloadTask, file: URL) {
    guard let pin, let attempt = attempts[ObjectIdentifier(session)],
      let response = task.response as? HTTPURLResponse,
      task.originalRequest?.url?.absoluteString == pin.url.absoluteString,
      response.url?.absoluteString == pin.url.absoluteString,
      response.statusCode == 200,
      let headers = response.allHeaderFields as? [String: String]
    else { return }
    func values(_ name: String) -> [String] {
      headers.filter { $0.key.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }
    let contentTypes = values("Content-Type")
    guard contentTypes.count == 1,
      contentTypes[0].components(separatedBy: ";")[0]
        .trimmingCharacters(in: .whitespaces).lowercased() == pin.contentType,
      values("Content-Length") == ["4096"],
      values("Content-Range").isEmpty,
      values("Content-Encoding").isEmpty || values("Content-Encoding") == ["identity"]
    else { return }
    do {
      let attributes = try file.resourceValues(
        forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
      guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
        attributes.fileSize == 4096
      else { return }
      let input = try FileHandle(forReadingFrom: file)
      defer { try? input.close() }
      guard let bytes = try input.read(upToCount: 4097), bytes.count == 4096 else { return }
      let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
      attempt.fileVerified = digest == pin.sha256
    } catch {
      attempt.fileVerified = false
    }
  }

  private func finish(_ session: URLSession, task: URLSessionTask, error: (any Error)?) {
    guard let attempt = attempts.removeValue(forKey: ObjectIdentifier(session)) else { return }
    let passed = error == nil && attempt.fileVerified && attempt.metricsVerified && !attempt.redirected
    results[attempt.label] = passed ? "verified" : "failed"
    if let failure = error as NSError? {
      let domain = failure.domain == NSURLErrorDomain ? "NSURLErrorDomain" : "other-domain"
      diagnostics[attempt.label] = "transport " + domain + " " + String(failure.code)
    } else if passed {
      diagnostics[attempt.label] = "verified"
    } else if attempt.redirected || !attempt.metricsVerified {
      diagnostics[attempt.label] = "redirect-rejected"
    } else {
      diagnostics[attempt.label] = "response-rejected"
    }
    report("HTTPS " + attempt.label + " redirect metrics "
      + (attempt.metricsKnown ? "available" : "unavailable"))
    report("HTTPS " + attempt.label + ": " + (passed ? "verified" : "failed"))
    session.finishTasksAndInvalidate()
    sessions.removeAll { $0 === session }
    if attempt.label == "foreground", passed, UIApplication.shared.applicationState == .active,
      let pin
    {
      queueBackground(pin: pin)
    } else if attempt.label == "foreground" {
      results["background"] = "not-started"
    }
    if attempts.isEmpty {
      guard saveTerminalReceipt() else {
        report("HTTPS control terminal receipt failed.")
        return
      }
      report("HTTPS comparison foreground=" + (results["foreground"] ?? "missing")
        + " background=" + (results["background"] ?? "missing"))
    }
  }

  private func saveTerminalReceipt() -> Bool {
    guard let pin else { return false }
    do {
      let manager = FileManager.default
      let support = try manager.url(
        for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      var root = support.appendingPathComponent("PinnedHTTPSControl", isDirectory: true)
      try manager.createDirectory(at: root, withIntermediateDirectories: true,
        attributes: [.protectionKey: FileProtectionType.complete])
      var resource = URLResourceValues()
      resource.isExcludedFromBackup = true
      try root.setResourceValues(resource)
      let receipt = [
        "foreground": results["foreground"] ?? "missing",
        "background": results["background"] ?? "missing",
        "url": pin.url.absoluteString, "sha256": pin.sha256,
        "expectedBytes": "4096",
        "foregroundDiagnostic": diagnostics["foreground"] ?? "not-started",
        "backgroundDiagnostic": diagnostics["background"] ?? "not-started",
        "foregroundVerifiedBytes": results["foreground"] == "verified" ? "4096" : "0",
        "backgroundVerifiedBytes": results["background"] == "verified" ? "4096" : "0",
        "scope": "active-simulator-transport-only",
      ]
      try JSONEncoder().encode(receipt).write(
        to: root.appendingPathComponent("result.json"), options: [.atomic, .completeFileProtection])
      return true
    } catch {
      return false
    }
  }

}

extension HTTPSDownloadTransportControl: URLSessionDownloadDelegate {
  nonisolated func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    MainActor.assumeIsolated { verify(session, task: downloadTask, file: location) }
  }

  nonisolated func urlSession(
    _ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics
  ) {
    let redirectCount = metrics.redirectCount
    let requestURLs = metrics.transactionMetrics.map { $0.request.url?.absoluteString }
    MainActor.assumeIsolated {
      guard let pin, let attempt = attempts[ObjectIdentifier(session)] else { return }
      attempt.metricsKnown = true
      attempt.metricsVerified = redirectCount == 0
        && requestURLs.allSatisfy { $0 == pin.url.absoluteString }
    }
  }

  nonisolated func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    MainActor.assumeIsolated { attempts[ObjectIdentifier(session)]?.redirected = true }
    completionHandler(nil)
  }

  nonisolated func urlSession(
    _ session: URLSession, task: URLSessionTask,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
      completionHandler(.performDefaultHandling, nil)
    } else {
      completionHandler(.cancelAuthenticationChallenge, nil)
    }
  }

  nonisolated func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
  ) {
    MainActor.assumeIsolated { finish(session, task: task, error: error) }
  }
}

// Exact source pin supplied by the coordinator; no runtime endpoint override.
extension HTTPSFixturePin {
  static let repositoryFixture = HTTPSFixturePin(
    commit: "8fbb263c9c1af39628d2b6bf6426d5323f79abe7",
    url: URL(string: "https://raw.githubusercontent.com/phillip9933/raiun/8fbb263c9c1af39628d2b6bf6426d5323f79abe7/apps/ios/Prototypes/BackgroundDownloadProbe/Fixtures/https-control.txt")!,
    sha256: "6249f6731508571ab4ed561ebcc73e297d2eea6417df4285bc801a02a24fe189",
    contentType: "text/plain")
}
