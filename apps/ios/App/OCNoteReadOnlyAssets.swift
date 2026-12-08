import CryptoKit
import Foundation
import WebKit

@MainActor
final class OCNoteReadOnlyAssets: NSObject, WKURLSchemeHandler {
  static let scheme = "raiun-ocnote"
  static let base = scheme + "://editor/ocnote/"
  static let page = base + "index.html"
  static let csp =
    "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; "
    + "base-uri 'none'; form-action 'none'; frame-ancestors 'none'; frame-src 'none'; "
    + "connect-src 'none'; img-src 'none'; font-src 'none'; media-src 'none'; "
    + "object-src 'none'; worker-src 'none'"

  private struct Pin {
    let mime: String?
    let bytes: Int
    let sha256: String
  }

  private static let pins: [String: Pin] = [
    "index.html": Pin(
      mime: "text/html", bytes: 435,
      sha256: "1722e82d698d34948514ac68bcf40888b803be0baef75b5b9ef5d0a2f8668488"),
    "editor.js": Pin(
      mime: "text/javascript", bytes: 458_226,
      sha256: "1b23c9c31372e45acf70078a6772ac882bd1ec5708e8d976dfe723dbe56ebfca"),
    "editor.css": Pin(
      mime: "text/css", bytes: 1_103,
      sha256: "be8887a85f0a439970d0b43ee339da8d3a9530ee6a75603ac632b40f67e45cfa"),
    "NOTICE.txt": Pin(
      mime: nil, bytes: 8_235,
      sha256: "0d9f3d897cc1f57ad7f3aca48a270d79cee515e4c2c3cf7105b049d5f217e6f7"),
  ]

  private let documents: [String: (mime: String, bytes: Data)]
  private var active: Set<ObjectIdentifier> = []
  private weak var browser: WKWebView?
  private var admitted: (@MainActor () -> Bool)?
  private(set) var served: Set<String> = []
  private var retired = false

  override init() {
    var documents: [String: (String, Data)] = [:]
    var verified = 0
    if let bundleRoot = Bundle.main.resourceURL {
      let directory = bundleRoot.appendingPathComponent("OCNoteVendor", isDirectory: true)
      for (name, pin) in Self.pins {
        let url = directory.appendingPathComponent(name)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
          values.isRegularFile == true, values.fileSize == pin.bytes,
          let bytes = try? Data(contentsOf: url),
          bytes.count == pin.bytes,
          SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == pin.sha256
        else { break }
        verified += 1
        if let mime = pin.mime { documents[Self.base + name] = (mime, bytes) }
      }
    }
    self.documents = verified == Self.pins.count ? documents : [:]
    super.init()
  }

  var verified: Bool { documents.count == 3 }

  func allows(_ request: URLRequest) -> Bool {
    guard !retired, request.httpMethod == "GET", let url = request.url else { return false }
    return documents[url.absoluteString] != nil
  }

  func install(on browser: WKWebView, admitted: @escaping @MainActor () -> Bool) {
    self.browser = browser
    self.admitted = admitted
  }

  func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
    let id = ObjectIdentifier(task)
    guard active.insert(id).inserted else { return }
    guard browser === webView, admitted?() == true, allows(task.request),
      let url = task.request.url,
      let document = documents[url.absoluteString],
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
        headerFields: [
          "Content-Type": document.mime + "; charset=utf-8",
          "Content-Length": String(document.bytes.count),
          "Cache-Control": "no-store",
          "Content-Security-Policy": Self.csp,
          "Referrer-Policy": "no-referrer",
          "X-Content-Type-Options": "nosniff",
        ])
    else {
      active.remove(id)
      task.didFailWithError(URLError(.unsupportedURL))
      return
    }
    task.didReceive(response)
    guard active.contains(id) else { return }
    guard admitted?() == true else {
      active.remove(id)
      task.didFailWithError(URLError(.cancelled))
      return
    }
    task.didReceive(document.bytes)
    guard active.remove(id) != nil else { return }
    guard admitted?() == true else {
      task.didFailWithError(URLError(.cancelled))
      return
    }
    served.insert(url.absoluteString)
    task.didFinish()
  }

  func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
    active.remove(ObjectIdentifier(task))
  }

  func retire() {
    retired = true
    admitted = nil
    browser = nil
    active.removeAll()
  }
}
