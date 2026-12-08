import CryptoKit
import Foundation
import OSLog
import SwiftUI
import UIKit
import WebKit

@main
struct FixtureApp: App {
  var body: some Scene {
    WindowGroup {
      FixtureHost().ignoresSafeArea(.keyboard, edges: .bottom)
    }
  }
}

private struct FixtureHost: UIViewControllerRepresentable {
  func makeUIViewController(context: Context) -> FixtureController { FixtureController() }

  func updateUIViewController(_ controller: FixtureController, context: Context) {}

  static func dismantleUIViewController(_ controller: FixtureController, coordinator: ()) {
    controller.retire()
  }
}

private enum FixtureFailure: Error {
  case protocolMismatch
}

@MainActor
private final class FixtureAssets: NSObject, WKURLSchemeHandler {
  static let base = "raiun-ocnote://editor/ocnote/"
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
  private(set) var served: Set<String> = []
  private var retired = false

  override init() {
    var documents: [String: (String, Data)] = [:]
    var verified = 0
    if let bundleRoot = Bundle.main.resourceURL {
      let directory = bundleRoot.appendingPathComponent("OCNote", isDirectory: true)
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

  func policyFixturesPass() -> Bool {
    guard verified else { return false }
    let valid = [
      Self.page, Self.base + "editor.js", Self.base + "editor.css",
    ]
    let invalid = [
      Self.base + "NOTICE.txt", Self.base + "missing", Self.page + "?q=1", Self.page + "#x",
      Self.base + "%65ditor.js", "raiun-ocnote://other/ocnote/index.html",
      "raiun-ocnote://user@editor/ocnote/index.html", "raiun-ocnote://editor:1/ocnote/index.html",
      "https://editor/ocnote/index.html", "file:///ocnote/index.html",
    ]
    let matches: (String) -> Bool = { raw in
      guard let url = URL(string: raw) else { return false }
      return self.allows(URLRequest(url: url))
    }
    guard let page = URL(string: Self.page) else { return false }
    var post = URLRequest(url: page)
    post.httpMethod = "POST"
    return valid.allSatisfy(matches) && invalid.allSatisfy { !matches($0) } && !allows(post)
  }

  func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
    let id = ObjectIdentifier(task)
    guard active.insert(id).inserted else { return }
    guard allows(task.request), let url = task.request.url,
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
    task.didReceive(document.bytes)
    guard active.remove(id) != nil else { return }
    served.insert(url.absoluteString)
    task.didFinish()
  }

  func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
    active.remove(ObjectIdentifier(task))
  }

  func retire() {
    retired = true
    active.removeAll()
  }
}

@MainActor
private final class FixtureController: UIViewController, WKNavigationDelegate, WKUIDelegate {
  private static let scheme = "raiun-ocnote"
  private static let log = Logger(subsystem: "app.raiun.ocnote.synthetic-rehearsal", category: "fixture")
  private static let original =
    #"{"type":"doc","content":[{"type":"paragraph","content":[{"type":"text","text":"Research note","marks":[{"type":"bold"}]}]}]}"#
  private static let expectedAssets: Set<String> = [
    FixtureAssets.page, FixtureAssets.base + "editor.js", FixtureAssets.base + "editor.css",
  ]

  private let assets = FixtureAssets()
  private let status = UILabel()
  private var browser: WKWebView?
  private var navigation: WKNavigation?
  private var admittedNavigation = false
  private var began = false
  private var completed = false
  private var retired = false
  private var deadline: Task<Void, Never>?
  private var ruleDirectory: URL?

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    status.text = "Checking pinned fixture assets…"
    status.font = .preferredFont(forTextStyle: .headline)
    status.adjustsFontForContentSizeCategory = true
    status.numberOfLines = 0
    status.accessibilityIdentifier = "ocnote-fixture.status"
    status.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(status)
    let safe = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      status.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
      status.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
      status.topAnchor.constraint(equalTo: safe.topAnchor, constant: 16),
    ])
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard !began, !retired else { return }
    began = true
    guard assets.verified else { fail("Pinned assets missing or changed"); return }
    guard assets.policyFixturesPass() else { fail("Resource policy fixture failed"); return }
    let rules = ["http", "https", "ws", "wss", "ftp", "file"].map { scheme in
      #"{"trigger":{"url-filter":"^"# + scheme + #"://"},"action":{"type":"block"}}"#
    }
    let encodedRules = "[" + rules.joined(separator: ",") + "]"
    let temporaryRules = FileManager.default.temporaryDirectory
      .appendingPathComponent("ocnote-fixture-rules-" + UUID().uuidString, isDirectory: true)
    do {
      try FileManager.default.createDirectory(
        at: temporaryRules, withIntermediateDirectories: false)
      ruleDirectory = temporaryRules
    } catch { fail("Could not prepare the transient deny rules"); return }
    guard let ruleStore = WKContentRuleListStore(url: temporaryRules) else {
      fail("Could not open the transient deny rules")
      return
    }
    deadline = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .seconds(12)) } catch { return }
      self?.fail("WebKit rehearsal timed out")
    }
    ruleStore.compileContentRuleList(
      forIdentifier: "raiun-ocnote-synthetic-rehearsal-v1",
      encodedContentRuleList: encodedRules
    ) { [weak self] list, _ in
      Task { @MainActor in
        guard let self, !self.retired else {
          try? FileManager.default.removeItem(at: temporaryRules)
          return
        }
        guard let list else { self.fail("WebKit could not compile the deny rules"); return }
        self.open(using: list)
      }
    }
  }

  private func open(using rules: WKContentRuleList) {
    guard let url = URL(string: FixtureAssets.page) else { fail("Invalid fixture page"); return }
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.defaultWebpagePreferences.allowsContentJavaScript = true
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
    configuration.dataDetectorTypes = []
    configuration.userContentController.add(rules)
    configuration.setURLSchemeHandler(assets, forURLScheme: Self.scheme)
    let webView = WKWebView(frame: .zero, configuration: configuration)
    webView.isInspectable = false
    webView.isUserInteractionEnabled = false
    webView.navigationDelegate = self
    webView.uiDelegate = self
    webView.translatesAutoresizingMaskIntoConstraints = false
    webView.accessibilityIdentifier = "ocnote-fixture.editor"
    view.addSubview(webView)
    let safe = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      webView.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
      webView.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
      webView.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 12),
      webView.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
    ])
    browser = webView
    status.text = "Waiting for the isolated editor…"
    navigation = webView.load(URLRequest(url: url))
    if navigation == nil { fail("WebKit did not start the owned navigation") }
  }

  func webView(
    _ webView: WKWebView, decidePolicyFor action: WKNavigationAction
  ) async -> WKNavigationActionPolicy {
    guard !retired, browser === webView, !admittedNavigation,
      action.targetFrame?.isMainFrame == true, action.request.httpMethod == "GET",
      action.request.url?.absoluteString == FixtureAssets.page
    else { return .cancel }
    admittedNavigation = true
    return .allow
  }

  func webView(
    _ webView: WKWebView, decidePolicyFor response: WKNavigationResponse
  ) async -> WKNavigationResponsePolicy {
    guard !retired, browser === webView, admittedNavigation,
      response.isForMainFrame, response.response.url?.absoluteString == FixtureAssets.page,
      response.canShowMIMEType
    else { return .cancel }
    return .allow
  }

  func webView(_ webView: WKWebView, didFinish finished: WKNavigation!) {
    guard !retired, !completed, browser === webView, navigation === finished,
      webView.url?.absoluteString == FixtureAssets.page, assets.served == Self.expectedAssets
    else { fail("The owned page or asset set did not match"); return }
    navigation = nil
    Task { @MainActor [weak self, weak webView] in
      guard let self, let webView, !self.retired else { return }
      do {
        let value = try await webView.callAsyncJavaScript(
          Self.bridge, arguments: [
            "page": FixtureAssets.page, "source": Self.original,
          ], in: nil, contentWorld: .page)
        guard !self.retired, self.browser === webView,
          webView.url?.absoluteString == FixtureAssets.page
        else { return }
        try Self.verify(value)
        self.completed = true
        self.deadline?.cancel()
        self.status.text = "Passed: pinned assets, read-only load and controlled format round trip."
        Self.log.notice("OCNOTE_FIXTURE_PASS")
      } catch {
        self.fail("WebKit bootstrap or controlled round trip failed")
      }
    }
  }

  func webView(
    _ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error
  ) { fail("The owned navigation failed") }

  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: any Error
  ) { fail("The custom-scheme navigation failed") }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    fail("The WebKit process stopped")
  }

  func webView(
    _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
  ) -> WKWebView? { nil }

  func webView(
    _ webView: WKWebView, contextMenuConfigurationFor elementInfo: WKContextMenuElementInfo
  ) async -> UIContextMenuConfiguration? { nil }

  func webView(
    _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo
  ) async {}

  func webView(
    _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo
  ) async -> Bool { false }

  func webView(
    _ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
    defaultText: String?, initiatedByFrame frame: WKFrameInfo
  ) async -> String? { nil }

  func webView(
    _ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
    initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
    decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
  ) { decisionHandler(.deny) }

  private func fail(_ message: String) {
    guard !retired else { return }
    status.text = "Failed: " + message
    Self.log.error("OCNOTE_FIXTURE_FAIL: \(message, privacy: .public)")
    retire()
  }

  func retire() {
    guard !retired else { return }
    retired = true
    deadline?.cancel()
    deadline = nil
    assets.retire()
    browser?.navigationDelegate = nil
    browser?.uiDelegate = nil
    browser?.stopLoading()
    browser?.removeFromSuperview()
    browser = nil
    navigation = nil
    if let ruleDirectory {
      try? FileManager.default.removeItem(at: ruleDirectory)
      self.ruleDirectory = nil
    }
  }

  private static func verify(_ result: Any?) throws {
    guard let values = result as? [String: String], Set(values.keys) == ["echo", "edit"],
      let echo = values["echo"], Data(echo.utf8) == Data(original.utf8),
      let edit = values["edit"], edit.utf8.count <= 1_024, edit != echo,
      let document = try JSONSerialization.jsonObject(with: Data(edit.utf8)) as? [String: Any],
      document["type"] as? String == "doc",
      let nodes = document["content"] as? [[String: Any]], nodes.count == 1,
      nodes[0]["type"] as? String == "heading",
      let attributes = nodes[0]["attrs"] as? [String: Any], attributes["level"] as? Int == 2,
      let text = nodes[0]["content"] as? [[String: Any]], text.count == 1,
      text[0]["text"] as? String == "Research note",
      let marks = text[0]["marks"] as? [[String: Any]], marks.count == 1,
      marks[0]["type"] as? String == "bold"
    else { throw FixtureFailure.protocolMismatch }
  }

  private static let bridge = #"""
    if (window !== top || location.href !== page || !document.querySelector('#editor')) {
      throw new Error('Unexpected document');
    }
    const channel = new MessageChannel();
    const port = channel.port1;
    let pending;
    let invalid = false;
    port.onmessage = ({ data }) => {
      if (!pending || typeof data !== 'string' || data.length > 4096) {
        invalid = true;
        if (pending) pending.reject(new Error('Unexpected response'));
        return;
      }
      try {
        const value = JSON.parse(data);
        if (!value || value.type !== pending.type) throw new Error('Wrong response');
        pending.resolve(value);
      } catch (error) {
        invalid = true;
        pending.reject(error);
      }
    };
    function send(command) {
      if (invalid) throw new Error('Invalid channel');
      port.postMessage(JSON.stringify(command));
    }
    async function exchange(command, type) {
      if (pending) throw new Error('Overlapping request');
      let timeout;
      try {
        return await new Promise((resolve, reject) => {
          pending = { type, resolve, reject };
          timeout = setTimeout(() => reject(new Error('Snapshot timed out')), 2000);
          send(command);
        });
      } finally {
        clearTimeout(timeout);
        pending = undefined;
      }
    }
    async function snapshot(id) {
      const reply = await exchange({ type: 'snapshot', id }, 'snapshot');
      if (reply.id !== id || !(reply.document === null || typeof reply.document === 'string')) {
        throw new Error('Invalid snapshot ticket');
      }
      return reply.document;
    }
    try {
      port.start();
      window.dispatchEvent(new MessageEvent('message', {
        data: 'raiun-ocnote', ports: [channel.port2],
      }));
      await exchange({
        type: 'load', document: source, readOnly: true, label: 'Synthetic note',
        imageLabel: 'Offline image', foreground: '#171717', background: '#ffffff', dark: false,
      }, 'ready');
      const editor = document.querySelector('.ProseMirror');
      if (!editor || editor.isContentEditable) throw new Error('Expected read-only editor');
      if (getComputedStyle(editor).whiteSpace !== 'pre-wrap') throw new Error('Missing editor CSS');
      send({ type: 'command', command: 'heading' });
      if (await snapshot(1) !== null) throw new Error('Read-only snapshot was not null');
      const update = await exchange({ type: 'editability', readOnly: false }, 'change');
      if (update.document !== source) throw new Error('Enable edited the source');
      const echo = await snapshot(2);
      if (echo !== source || !editor.isContentEditable) throw new Error('Initial echo changed');
      const change = await exchange({ type: 'command', command: 'heading' }, 'change');
      const edit = await snapshot(3);
      if (typeof edit !== 'string' || edit === echo || edit !== change.document) {
        throw new Error('Controlled change did not round trip');
      }
      send({ type: 'editability', readOnly: true });
      if (await snapshot(4) !== null || editor.isContentEditable) throw new Error('Still editable');
      return { echo, edit };
    } finally {
      port.close();
    }
    """#
}
