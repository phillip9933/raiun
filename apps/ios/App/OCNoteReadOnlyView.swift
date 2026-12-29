import Foundation
import SwiftUI
import UIKit
import WebKit

struct OCNoteReadOnlyView: UIViewControllerRepresentable {
  let owner: OCNoteReadOnlyController

  func makeUIViewController(context: Context) -> OCNoteReadOnlyController { owner }

  func updateUIViewController(_ controller: OCNoteReadOnlyController, context: Context) {
    controller.recheckAdmission()
  }

  static func dismantleUIViewController(_ controller: OCNoteReadOnlyController, coordinator: ()) {
    controller.revoke()
  }
}

@MainActor
final class OCNoteReadOnlyController: UIViewController, WKNavigationDelegate, WKUIDelegate {
  enum Status: Equatable {
    case ready
    case unsupported
    case unavailable
  }

  struct Presentation {
    let label: String
    let imageLabel: String
    let foreground: UInt32
    let background: UInt32
    let dark: Bool
  }

  private enum Phase: Equatable {
    case idle
    case preparing
    case initialAction
    case initialResponse
    case loadingPage
    case loadingNote
    case visible
    case retired
  }

  private static let networkRules = #"""
    [
      {"trigger":{"url-filter":"^http://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^ws://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^wss://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^ftp://"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^file://"},"action":{"type":"block"}}
    ]
    """#
  // The initial local page also waits for WebKit to launch its helper processes.
  static let initialLoadTimeoutSeconds = 25
  private static let maxDocumentBytes = 262_144
  private static let expectedAssets: Set<String> = [
    OCNoteReadOnlyAssets.page,
    OCNoteReadOnlyAssets.base + "editor.js",
    OCNoteReadOnlyAssets.base + "editor.css",
  ]

  private struct EditOperation {
    let ticket: UUID
    let completion: @MainActor (Bool, Data?) -> Void
  }

  private let presentation: Presentation
  private let editOwner = UUID().uuidString
  private var editingAdmission: (@MainActor () -> Bool)?
  private var editOperation: EditOperation?
  private var changeHandler: (@MainActor (Data) -> Void)?
  private var changeFailureHandler: (@MainActor () -> Void)?
  let formatting = OCNoteFormattingIndicator()
  private var resumeChangesAfterSnapshot = false
  private var editDeadline: Task<Void, Never>?
  private var snapshotID = 0
  private var admission: (@MainActor () -> Bool)?
  private var onStatus: (@MainActor (Status) -> Void)?
  private var document: Data?
  private var assets: OCNoteReadOnlyAssets?
  private var browser: WKWebView?
  private var navigation: WKNavigation?
  private var deadline: Task<Void, Never>?
  private var ruleDirectory: URL?
  private var phase: Phase = .idle

  /// The caller verifies the import and supplies the exact current scene and App Lock admission.
  /// The caller synchronously invokes revoke() at scope loss, even if the sheet is still mounted.
  init(
    document: Data, presentation: Presentation, admitted: @escaping @MainActor () -> Bool,
    onStatus: @escaping @MainActor (Status) -> Void
  ) {
    self.document = document.count <= Self.maxDocumentBytes ? document : nil
    self.presentation = presentation
    admission = admitted
    self.onStatus = onStatus
    super.init(nibName: nil, bundle: nil)
  }

  /// The editing admission is separate from view admission. Losing either retires the session.
  convenience init(
    document: Data, presentation: Presentation, admitted: @escaping @MainActor () -> Bool,
    editingAdmitted: @escaping @MainActor () -> Bool,
    onStatus: @escaping @MainActor (Status) -> Void
  ) {
    self.init(
      document: document, presentation: presentation, admitted: admitted, onStatus: onStatus)
    editingAdmission = editingAdmitted
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("Use the admitted note initializer") }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard phase == .idle, recheckAdmission() else { return }
    guard let document, String(data: document, encoding: .utf8) != nil,
      !document.starts(with: [0xEF, 0xBB, 0xBF])
    else {
      finish(.unsupported)
      return
    }

    guard presentation.label.utf8.count <= 512, presentation.imageLabel.utf8.count <= 512 else {
      finish(.unavailable)
      return
    }

    let assets = OCNoteReadOnlyAssets()
    guard assets.verified else {
      finish(.unavailable)
      return
    }
    self.assets = assets
    phase = .preparing
    deadline = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .seconds(Self.initialLoadTimeoutSeconds)) } catch { return }
      self?.finish(.unavailable)
    }
    prepareRules()
  }

  override func viewWillDisappear(_ animated: Bool) {
    revoke()
    super.viewWillDisappear(animated)
  }

  @discardableResult
  func recheckAdmission() -> Bool {
    guard phase != .retired else { return false }
    guard scopeIsCurrent else {
      revoke()
      return false
    }
    return true
  }

  private var scopeIsCurrent: Bool {
    admission?() == true && (editingAdmission?() ?? true)
  }

  private func prepareRules() {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("raiun-ocnote-rules-" + UUID().uuidString, isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    } catch {
      finish(.unavailable)
      return
    }
    guard let store = WKContentRuleListStore(url: directory) else {
      Self.removeRuleDirectory(directory)
      finish(.unavailable)
      return
    }

    // The compile callback owns this directory until WebKit has finished writing the rules.
    store.compileContentRuleList(
      forIdentifier: "raiun-ocnote-network-deny-v1", encodedContentRuleList: Self.networkRules
    ) { [weak self] rules, _ in
      Task { @MainActor in
        guard let self, self.phase == .preparing, self.recheckAdmission() else {
          Self.removeRuleDirectory(directory)
          return
        }
        self.ruleDirectory = directory
        guard let rules else {
          self.finish(.unavailable)
          return
        }
        self.open(using: rules)
      }
    }
  }

  private func open(using rules: WKContentRuleList) {
    guard let assets, let url = URL(string: OCNoteReadOnlyAssets.page) else {
      finish(.unavailable)
      return
    }
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.defaultWebpagePreferences.allowsContentJavaScript = true
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
    configuration.dataDetectorTypes = []
    configuration.userContentController.add(rules)
    configuration.setURLSchemeHandler(assets, forURLScheme: OCNoteReadOnlyAssets.scheme)
    let webView = WKWebView(frame: .zero, configuration: configuration)
    webView.isInspectable = false
    webView.allowsLinkPreview = false
    webView.allowsBackForwardNavigationGestures = false
    webView.isHidden = true
    webView.accessibilityIdentifier = "ocnote.readOnly"
    webView.navigationDelegate = self
    webView.uiDelegate = self
    webView.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(webView)
    NSLayoutConstraint.activate([
      webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      webView.topAnchor.constraint(equalTo: view.topAnchor),
      webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    browser = webView
    assets.install(on: webView) { [weak self] in self?.scopeIsCurrent == true }
    phase = .initialAction
    var request = URLRequest(url: url)
    request.httpShouldHandleCookies = false
    navigation = webView.load(request)
    if navigation == nil { finish(.unavailable) }
  }

  func webView(
    _ webView: WKWebView, decidePolicyFor action: WKNavigationAction
  ) async -> WKNavigationActionPolicy {
    guard browser === webView, recheckAdmission() else { return .cancel }
    guard phase == .initialAction, action.targetFrame?.isMainFrame == true,
      !action.shouldPerformDownload, action.request.httpMethod == "GET",
      action.request.url?.absoluteString == OCNoteReadOnlyAssets.page
    else {
      finish(.unavailable)
      return .cancel
    }
    phase = .initialResponse
    return .allow
  }

  func webView(
    _ webView: WKWebView, decidePolicyFor response: WKNavigationResponse
  ) async -> WKNavigationResponsePolicy {
    guard browser === webView, recheckAdmission() else { return .cancel }
    guard phase == .initialResponse, response.isForMainFrame, response.canShowMIMEType,
      response.response.mimeType == "text/html",
      response.response.url?.absoluteString == OCNoteReadOnlyAssets.page
    else {
      finish(.unavailable)
      return .cancel
    }
    phase = .loadingPage
    return .allow
  }

  func webView(_ webView: WKWebView, didFinish finished: WKNavigation!) {
    guard browser === webView, recheckAdmission() else { return }
    guard phase == .loadingPage, let navigation, navigation === finished,
      webView.url?.absoluteString == OCNoteReadOnlyAssets.page,
      assets?.served == Self.expectedAssets, let document,
      let source = String(data: document, encoding: .utf8)
    else {
      finish(.unavailable)
      return
    }

    self.navigation = nil
    self.document = nil
    phase = .loadingNote
    var arguments: [String: Any] = [
      "page": OCNoteReadOnlyAssets.page, "source": source,
      "label": presentation.label, "imageLabel": presentation.imageLabel,
      "foreground": Self.cssColor(presentation.foreground),
      "background": Self.cssColor(presentation.background), "dark": presentation.dark,
    ]
    let bridge: String
    if editingAdmission != nil {
      bridge = OCNoteEditableBridge.bootstrap
      arguments["owner"] = editOwner
      arguments["maxBytes"] = Self.maxDocumentBytes
      arguments["commands"] = OCNoteFormattingCommand.allCases.map(\.rawValue)
    } else {
      bridge = Self.bridge
    }
    webView.callAsyncJavaScript(bridge, arguments: arguments, in: nil, in: .page) {
      [weak self, weak webView] result in
      guard let self, let webView, self.phase == .loadingNote, self.recheckAdmission(),
        self.ownsPage(webView)
      else { return }
      switch result {
      case .success(let value):
        switch value as? String {
        case "ready": self.finish(.ready)
        case "unsupported": self.finish(.unsupported)
        default: self.finish(.unavailable)
        }
      case .failure:
        self.finish(.unavailable)
      }
    }
  }

  func webView(
    _ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation: WKNavigation!
  ) {
    if browser === webView { finish(.unavailable) }
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error)
  {
    if browser === webView { finish(.unavailable) }
  }

  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: any Error
  ) {
    if browser === webView { finish(.unavailable) }
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    if browser === webView { finish(.unavailable) }
  }

  func webView(
    _ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge
  ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
    (.cancelAuthenticationChallenge, nil)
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

  func webView(
    _ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
    initiatedByFrame frame: WKFrameInfo,
    decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
  ) { decisionHandler(.deny) }

  /// Only a live editable session queues formatting. The bridge serializes this with snapshots.
  @discardableResult
  func sendFormatting(
    _ command: OCNoteFormattingCommand, queued: (@MainActor (Bool) -> Void)? = nil
  ) -> Bool {
    beginEditOperation("command", value: command.rawValue, expectedSnapshotID: nil) { success, _ in
      queued?(success)
    }
  }

  /// A successful request resolves once with bounded UTF-8 bytes or nil on failure.
  /// Revocation invalidates the request and discards its callback.
  @discardableResult
  func requestSnapshot(_ completion: @escaping @MainActor (Data?) -> Void) -> Bool {
    guard snapshotID < Int(Int32.max) else { return false }
    let nextID = snapshotID + 1
    return beginEditOperation("snapshot", value: nextID, expectedSnapshotID: nextID) { _, data in
      completion(data)
    }
  }

  func dismissEditorKeyboard() {
    guard phase == .visible, editingAdmission != nil, recheckAdmission(),
      let browser, ownsPage(browser)
    else { return }
    browser.endEditing(true)
  }

  private func ownsPage(_ webView: WKWebView) -> Bool {
    browser === webView && webView.url?.absoluteString == OCNoteReadOnlyAssets.page
  }

  /// Editors opt in after capturing their baseline. One outstanding pull
  /// sleeps in WebKit until the editor changes, independent of formatting and Save.
  @discardableResult
  func observeChanges(
    onFailure: @escaping @MainActor () -> Void = {},
    _ handler: @escaping @MainActor (Data) -> Void
  ) -> Bool {
    guard phase == .visible, editingAdmission != nil, recheckAdmission(), changeHandler == nil,
      let browser, ownsPage(browser)
    else { return false }
    changeHandler = handler
    changeFailureHandler = onFailure
    requestNextChange()
    return true
  }

  private func requestNextFormatting() {
    guard phase == .visible, editingAdmission != nil, recheckAdmission(),
      let browser, ownsPage(browser)
    else { return }
    browser.callAsyncJavaScript(
      OCNoteEditableBridge.call, arguments: editArguments("nextFormatting", value: ""),
      in: nil, in: .page
    ) { [weak self, weak browser] result in
      guard let self, let browser, self.recheckAdmission(), self.ownsPage(browser),
        self.phase == .visible, self.editingAdmission != nil
      else { return }
      guard case .success(let reply) = result, let envelope = reply as? [String: Any],
        let state = OCNoteFormattingState(envelope)
      else {
        self.formatting.state = nil
        self.checkEditingBridge(browser)
        return
      }
      self.formatting.state = state
      self.requestNextFormatting()
    }
  }

  private func requestNextChange() {
    guard changeHandler != nil, recheckAdmission(), let browser, ownsPage(browser) else { return }
    browser.callAsyncJavaScript(
      OCNoteEditableBridge.call, arguments: editArguments("nextChange", value: ""),
      in: nil, in: .page
    ) { [weak self, weak browser] result in
      guard let self, let browser, self.recheckAdmission() else { return }
      guard self.ownsPage(browser) else {
        self.finish(.unavailable)
        return
      }
      guard case .success(let reply) = result else {
        // Do not spin on a failing bridge. An explicit successful snapshot
        // lets the same editor resume watching for subsequent edits.
        self.resumeChangesAfterSnapshot = true
        self.changeFailureHandler?()
        self.checkEditingBridge(browser)
        return
      }
      // A late change cannot resurrect bytes superseded by an explicit snapshot.
      if let envelope = reply as? [String: String], let id = envelope["id"],
        let generation = Int(id), generation >= 0, generation < self.snapshotID
      {
        self.requestNextChange()
        return
      }
      if let data = Self.snapshotBytes(reply, id: self.snapshotID) {
        self.changeHandler?(data)
      } else {
        self.changeFailureHandler?()
      }
      self.requestNextChange()
    }
  }

  private func checkEditingBridge(_ webView: WKWebView) {
    guard phase == .visible, editingAdmission != nil, recheckAdmission(), ownsPage(webView)
    else { return }
    webView.callAsyncJavaScript(
      OCNoteEditableBridge.call, arguments: editArguments("status", value: ""), in: nil, in: .page
    ) { [weak self, weak webView] result in
      guard let self, let webView, self.recheckAdmission(), self.ownsPage(webView),
        self.phase == .visible
      else { return }
      guard case .success(let status) = result, status as? String == "ready" else {
        self.finish(.unavailable)
        return
      }
    }
  }

  private func editArguments(_ operation: String, value: Any) -> [String: Any] {
    ["page": OCNoteReadOnlyAssets.page, "owner": editOwner, "operation": operation, "value": value]
  }

  private func beginEditOperation(
    _ operation: String, value: Any, expectedSnapshotID: Int?,
    completion: @escaping @MainActor (Bool, Data?) -> Void
  ) -> Bool {
    guard phase == .visible, editingAdmission != nil, recheckAdmission(), editOperation == nil,
      let browser, ownsPage(browser)
    else { return false }

    let ticket = UUID()
    if let expectedSnapshotID {
      snapshotID = expectedSnapshotID
      // Let UIKit finish input before the editor blurs and waits one frame for its snapshot.
      dismissEditorKeyboard()
    }
    editOperation = EditOperation(ticket: ticket, completion: completion)
    editDeadline = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .seconds(2)) } catch { return }
      self?.finishEditOperation(ticket, data: nil, successful: false)
    }
    browser.callAsyncJavaScript(
      OCNoteEditableBridge.call, arguments: editArguments(operation, value: value),
      in: nil, in: .page
    ) { [weak self, weak browser] result in
      guard let self, let browser, self.editOperation?.ticket == ticket,
        self.recheckAdmission(), self.ownsPage(browser)
      else { return }

      switch result {
      case .success(let reply):
        if let expectedSnapshotID {
          let data = Self.snapshotBytes(reply, id: expectedSnapshotID)
          self.finishEditOperation(ticket, data: data, successful: data != nil)
        } else {
          self.finishEditOperation(ticket, data: nil, successful: reply as? String == "queued")
        }
      case .failure:
        self.finishEditOperation(ticket, data: nil, successful: false)
        self.checkEditingBridge(browser)
      }
    }
    return true
  }

  private func finishEditOperation(_ ticket: UUID, data: Data?, successful: Bool) {
    guard phase == .visible, recheckAdmission(), let operation = editOperation,
      operation.ticket == ticket
    else { return }
    guard let browser, ownsPage(browser) else {
      finish(.unavailable)
      return
    }

    editOperation = nil
    editDeadline?.cancel()
    editDeadline = nil
    if successful, data != nil, resumeChangesAfterSnapshot {
      resumeChangesAfterSnapshot = false
      requestNextChange()
    }
    // A failed command or an oversized snapshot leaves the admitted editor available for retry.
    operation.completion(successful, data)
  }

  private static func snapshotBytes(_ reply: Any?, id: Int) -> Data? {
    guard let envelope = reply as? [String: String], envelope.count == 2,
      envelope["id"] == String(id), let document = envelope["document"],
      document.utf8.count <= Self.maxDocumentBytes
    else { return nil }
    return Data(document.utf8)
  }

  private func finish(_ status: Status) {
    guard recheckAdmission() else { return }
    let callback = onStatus
    if status == .ready {
      guard phase == .loadingNote else { return }
      deadline?.cancel()
      deadline = nil
      phase = .visible
      browser?.isHidden = false
      if editingAdmission != nil { requestNextFormatting() }
    } else {
      revoke()
    }
    callback?(status)
  }

  func revoke() {
    guard phase != .retired else { return }
    let retiringEditPage = editingAdmission != nil && (phase == .loadingNote || phase == .visible)
    phase = .retired
    formatting.state = nil
    editDeadline?.cancel()
    editDeadline = nil
    editOperation = nil
    changeHandler = nil
    changeFailureHandler = nil
    resumeChangesAfterSnapshot = false
    editingAdmission = nil
    onStatus = nil
    admission = nil
    document = nil
    deadline?.cancel()
    deadline = nil
    assets?.retire()
    assets = nil
    browser?.isHidden = true
    if retiringEditPage, let browser, ownsPage(browser) {
      browser.callAsyncJavaScript(
        OCNoteEditableBridge.call, arguments: editArguments("retire", value: ""),
        in: nil, in: .page, completionHandler: nil)
    }
    browser?.navigationDelegate = nil
    browser?.uiDelegate = nil
    browser?.stopLoading()
    browser?.removeFromSuperview()
    browser = nil
    navigation = nil
    if let ruleDirectory {
      Self.removeRuleDirectory(ruleDirectory)
      self.ruleDirectory = nil
    }
  }

  private static func removeRuleDirectory(_ directory: URL) {
    // Contains only generated content rules, never note data.
    try? FileManager.default.removeItem(at: directory)
  }

  private static func cssColor(_ color: UInt32) -> String {
    String(format: "#%06x", color & 0xFF_FFFF)
  }

  // A single fixed, main-frame call owns the port. There is no global native message handler.
  private static let bridge = #"""
    if (window !== top || location.href !== page || !document.querySelector('#editor')) {
      throw new Error('Unexpected document');
    }
    const channel = new MessageChannel();
    const port = channel.port1;
    let timeout;
    try {
      return await new Promise((resolve, reject) => {
        timeout = setTimeout(() => reject(new Error('No note status')), 9000);
        port.onmessage = ({ data }) => {
          if (typeof data !== 'string' || data.length > 64 || new TextEncoder().encode(data).length > 64) {
            reject(new Error('Unexpected response'));
            return;
          }
          try {
            const reply = JSON.parse(data);
            if (!reply || Object.keys(reply).length !== 1) throw new Error('Invalid response');
            if (reply.type === 'ready') {
              const editor = document.querySelector('.ProseMirror');
              if (!editor || editor.isContentEditable ||
                  getComputedStyle(editor).whiteSpace !== 'pre-wrap') {
                throw new Error('Expected pinned read-only editor');
              }
              editor.setAttribute('aria-readonly', 'true');
              resolve('ready');
            } else if (reply.type === 'unsupported') {
              resolve('unsupported');
            } else {
              throw new Error('Unknown response');
            }
          } catch (error) {
            reject(error);
          }
        };
        port.start();
        window.dispatchEvent(new MessageEvent('message', {
          data: 'raiun-ocnote', ports: [channel.port2],
        }));
        port.postMessage(JSON.stringify({
          type: 'load', document: source, readOnly: true,
          label, imageLabel, foreground, background, dark,
        }));
      });
    } finally {
      clearTimeout(timeout);
      port.close();
    }
    """#
}
