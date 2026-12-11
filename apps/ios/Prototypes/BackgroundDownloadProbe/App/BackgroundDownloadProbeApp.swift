import Foundation
import OSLog
import SwiftUI
import UIKit

@main
struct BackgroundDownloadProbeApp: App {
  @UIApplicationDelegateAdaptor(DownloadProbe.self) private var probe
  @Environment(\.scenePhase) private var scenePhase

  var body: some Scene {
    WindowGroup {
      ProbeView(probe: probe)
        .onChange(of: scenePhase) { _, phase in probe.observeScene(phase) }
    }
  }
}

private struct ProbeView: View {
  @ObservedObject var probe: DownloadProbe
  @StateObject private var grace = UIKitGraceProbe()
  @Environment(\.scenePhase) private var graceScenePhase

  private var graceOnly: Bool {
    ProcessInfo.processInfo.arguments.contains("--probe-uikit-grace")
  }
#if RAIUN_BG_CONTINUED_PROCESSING_PROBE
  @Environment(\.scenePhase) private var scenePhase
  @StateObject private var continuedProbe = ContinuedProcessingProbe()
#endif
  @State private var route: Probe.Route =
    ProcessInfo.processInfo.arguments.contains("--probe-durable-tls-normal") ? .tlsNormal : .normal

  private var continuedProcessingOnly: Bool {
#if RAIUN_BG_CONTINUED_PROCESSING_PROBE
    ProcessInfo.processInfo.arguments.contains("--probe-continued-processing")
#else
    false
#endif
  }

  private var pinnedHTTPSOnly: Bool {
    ProcessInfo.processInfo.arguments.contains("--probe-pinned-https")
  }

  var body: some View {
    Form {
      if graceOnly {
        Button("Start synthetic UIKit grace") { grace.begin() }
          .disabled(grace.status != .ready)
          .accessibilityIdentifier("uikit-grace.start")
        Text(verbatim: grace.status.rawValue)
          .accessibilityIdentifier("uikit-grace.status")
      } else if continuedProcessingOnly {
        continuedProcessingControls
      } else if ProcessInfo.processInfo.arguments.contains("--probe-local-tls-control") {
        Section("Synthetic local TLS control") {
          Button("Admit synthetic account") { probe.setGate(.admitted) }
          Button("Run local TLS control") { probe.runLocalTLSControl() }
        }
      } else if pinnedHTTPSOnly {
        Section("Synthetic HTTPS comparison") {
          Button("Admit synthetic account") { probe.setGate(.admitted) }
          Button("Run pinned HTTPS control") { probe.runPinnedHTTPSControl() }
        }
      } else {
        loopbackControls
      }
      Section("Last callback") {
        Text(probe.durableTLSResult ?? probe.status)
      }
    }
    .onChange(of: graceScenePhase) { _, phase in
      if graceOnly { grace.observe(phase) }
    }
#if RAIUN_BG_CONTINUED_PROCESSING_PROBE
    .onChange(of: scenePhase) { _, phase in
      if continuedProcessingOnly { continuedProbe.observeScene(phase) }
    }
#endif
  }

  @ViewBuilder
  private var continuedProcessingControls: some View {
#if RAIUN_BG_CONTINUED_PROCESSING_PROBE
    Section("Synthetic continued processing") {
      Text("Runs only after tap. Work stays in memory and contains no account data.")
        .fixedSize(horizontal: false, vertical: true)
      if let receipt = continuedProbe.receipt {
        Text(verbatim: receipt.json)
          .font(.caption.monospaced())
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("continued-probe.receipt")
      } else {
        Text("No task has been started.")
          .accessibilityIdentifier("continued-probe.receipt")
      }
      Button("Run synthetic continuation") { continuedProbe.startFromTap() }
        .disabled(continuedProbe.receipt != nil)
        .accessibilityIdentifier("continued-probe.start")
    }
#else
    EmptyView()
#endif
  }

  private var loopbackRoutes: [Probe.Route] {
    Probe.Route.allCases.filter {
      switch $0 {
      case .held: ProcessInfo.processInfo.arguments.contains("--probe-held-https")
      case .tlsNormal: ProcessInfo.processInfo.arguments.contains("--probe-durable-tls-normal")
      default: true
      }
    }
  }

  private var loopbackControls: some View {
    Section("Synthetic loopback download") {
      Picker("Response", selection: $route) {
        ForEach(loopbackRoutes, id: \.self) { route in
          Text(route.rawValue).tag(route)
        }
      }
      Button("Admit synthetic account") { probe.setGate(.admitted) }
      Button("Seal synthetic account") { probe.setGate(.sealed) }
      Button("Retire synthetic account") { probe.setGate(.retired) }
      Button("Check foreground loopback") { Task { await probe.checkForegroundLoopback() } }
      Button("Queue one download") { probe.start(route) }
    }
  }
}

@MainActor
private final class UIKitGraceProbe: ObservableObject {
  enum Status: String {
    case ready, armed, refused, completed, expired, deadline, returnedEarly
  }

  @Published private(set) var status = Status.ready
  private var assertion = UIBackgroundTaskIdentifier.invalid
  private var expiredDuringBegin = false
  private var backgroundObserved = false
  private let logger = Logger(subsystem: Probe.sessionID, category: "uikit-grace")

  func begin() {
    guard status == .ready, UIApplication.shared.applicationState == .active else { return }
    assertion = UIApplication.shared.beginBackgroundTask(withName: "Synthetic UIKit grace") {
      [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        if self.assertion == .invalid {
          if self.status == .ready { self.expiredDuringBegin = true }
        } else {
          self.finish(.expired)
        }
      }
    }
    guard assertion != .invalid else {
      status = .refused
      record("refused")
      return
    }
    status = .armed
    record("armed")
    if expiredDuringBegin {
      finish(.expired)
      return
    }
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(12))
      self?.finish(.deadline)
    }
  }

  func observe(_ phase: ScenePhase) {
    guard status == .armed else { return }
    if phase == .active, backgroundObserved {
      finish(.returnedEarly)
      return
    }
    guard phase == .background, !backgroundObserved else { return }
    backgroundObserved = true
    record("scene-background")
    Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(400))
      guard let self, self.status == .armed,
        UIApplication.shared.applicationState == .background
      else { return }
      // The bounded work is one in-memory event while UIKit is in the background.
      self.record("work-background")
      self.finish(.completed)
    }
  }

  private func finish(_ outcome: Status) {
    guard assertion != .invalid else { return }
    let ending = assertion
    assertion = .invalid
    UIApplication.shared.endBackgroundTask(ending)
    status = outcome
    record("end-" + outcome.rawValue)
  }

  private func record(_ event: String) {
    let pid = ProcessInfo.processInfo.processIdentifier
    logger.info("UIKit grace pid=\(pid, privacy: .public) event=\(event, privacy: .public)")
  }
}

@MainActor
final class DownloadProbe: NSObject, UIApplicationDelegate, ObservableObject {
  @Published private(set) var status = "No callback in this process."
  @Published private(set) var durableTLSResult: String?

  private var startsDurableTLSControl: Bool {
    ProcessInfo.processInfo.arguments.contains("--probe-durable-tls-normal")
  }
  private var durableTLSStarted = false

  private let logger = Logger(subsystem: Probe.sessionID, category: "lifecycle")
  private var wakeCompletions: [() -> Void] = []
  private var admittedInThisProcess = false
  private var checkingForeground = false
  private lazy var httpsControl = HTTPSDownloadTransportControl { [weak self] status in
    self?.report(status)
  }
  private lazy var session: URLSession = {
    let config = URLSessionConfiguration.background(withIdentifier: Probe.sessionID)
    config.sessionSendsLaunchEvents = true
    config.isDiscretionary = false
    config.httpShouldSetCookies = false
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.timeoutIntervalForResource = 120
    config.httpMaximumConnectionsPerHost = 1
    return URLSession(configuration: config, delegate: self, delegateQueue: .main)
  }()

  func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    report("Probe process started sealed.")
    recordHeldEvent("start")
    return true
  }

  func applicationProtectedDataWillBecomeUnavailable(_ application: UIApplication) {
    admittedInThisProcess = false
    report("The device closed protected data.")
  }

  func application(
    _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
  ) {
    guard identifier == Probe.sessionID else {
      report("Unexpected session identifier.")
      completionHandler()
      return
    }
    wakeCompletions.append(completionHandler)
    report("UIKit delivered a background event.")
    recordHeldEvent("uikit")
    _ = session
  }

  func setGate(_ gate: Probe.Gate) {
    guard UIApplication.shared.applicationState == .active else { return }
    let wasAdmitted = admittedInThisProcess
    admittedInThisProcess = false
    do {
      let store = try storage()
      var state = try store.load()
      state.gate = gate
      if gate != .admitted || !wasAdmitted { state.epoch = Probe.token() }
      try store.save(state)
      admittedInThisProcess = gate == .admitted
      report("Synthetic account: " + gate.rawValue)
    } catch {
      report("Could not change the synthetic gate.")
    }
  }

  func runPinnedHTTPSControl() {
    guard admittedInThisProcess,
      UIApplication.shared.applicationState == .active,
      ProcessInfo.processInfo.arguments.contains("--probe-pinned-https")
    else { return }
    httpsControl.run(pin: .repositoryFixture)
  }

  func runLocalTLSControl() {
    guard admittedInThisProcess, UIApplication.shared.applicationState == .active else { return }
    httpsControl.runLocalTLS()
  }

  func checkForegroundLoopback() async {
    guard !checkingForeground, admittedInThisProcess,
      UIApplication.shared.applicationState == .active,
      let before = try? storage().load(), before.gate == .admitted
    else { return }
    checkingForeground = true
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.timeoutIntervalForResource = 8
    let client = URLSession(configuration: config)
    defer {
      checkingForeground = false
      client.finishTasksAndInvalidate()
    }
    do {
      var request = URLRequest(url: Probe.Route.normal.url)
      request.setValue(Probe.etag, forHTTPHeaderField: "If-Match")
      request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      request.setValue("foreground", forHTTPHeaderField: "X-Raiun-Probe-Transport")
      let (bytes, response) = try await client.bytes(for: request)
      guard let reply = response as? HTTPURLResponse,
        let headers = reply.allHeaderFields as? [String: String],
        Probe.matches(route: .normal, replyURL: reply.url, status: reply.statusCode, headers: headers)
      else { throw Probe.PayloadError.wrongTypeOrSize }
      var count = 0
      for try await _ in bytes {
        count += 1
        guard count <= Probe.size else { throw Probe.PayloadError.wrongTypeOrSize }
      }
      guard admittedInThisProcess, UIApplication.shared.applicationState == .active,
        try storage().load().epoch == before.epoch,
        count == Probe.size
      else { throw Probe.PayloadError.wrongTypeOrSize }
      report("Foreground loopback verified.")
    } catch {
      recordTransportError(error, phase: "foreground")
      report("Foreground loopback check failed.")
    }
  }

  private func recordTransportError(_ error: any Error, phase: String) {
    let failure = error as NSError
    logTransportError(failure, phase: phase, level: "top")
    if let underlying = failure.userInfo[NSUnderlyingErrorKey] as? NSError {
      logTransportError(underlying, phase: phase, level: "underlying")
    }
  }

  private func allowedErrorDomain(_ domain: String) -> String? {
    switch domain {
    case NSURLErrorDomain, NSOSStatusErrorDomain, NSPOSIXErrorDomain, NSCocoaErrorDomain,
      "kCFErrorDomainCFNetwork", "NSBackgroundSessionErrorDomain":
      return domain
    default:
      return nil
    }
  }

  private func logTransportError(_ failure: NSError, phase: String, level: String) {
    let domain = allowedErrorDomain(failure.domain) ?? "other"
    logger.info(
      "Fixture transport \(phase, privacy: .public) \(level, privacy: .public): \(domain, privacy: .public) \(failure.code, privacy: .public)"
    )
  }

  func start(_ route: Probe.Route) {
    guard UIApplication.shared.applicationState == .active else { return }
    if route == .tlsNormal {
      guard startsDurableTLSControl, !durableTLSStarted else { return }
      durableTLSStarted = true
    }
    do {
      let store = try storage()
      var state = try store.load()
      guard admittedInThisProcess, state.gate == .admitted, state.receipt?.outcome != .pending
      else {
        report("Admit the account and wait for the previous task.")
        return
      }
      if let previous = state.receipt {
        try store.discardStage(previous)
      }
      var request = URLRequest(url: route.url)
      request.httpMethod = "GET"
      request.setValue(Probe.etag, forHTTPHeaderField: "If-Match")
      request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      let task = session.downloadTask(with: request)
      let token = Probe.token()
      task.taskDescription = token
      state.receipt = Probe.Receipt(
        token: token, epoch: state.epoch, taskID: task.taskIdentifier, route: route)
      do { try store.save(state) } catch {
        task.cancel()
        throw error
      }
      task.resume()
      report("Queued a synthetic download.")
    } catch {
      report("Queue failed. Check protected storage.")
    }
  }

  private func storage() throws -> ProbeStorage {
    guard UIApplication.shared.isProtectedDataAvailable else { throw ProbeStorage.Failure.locked }
    return try ProbeStorage()
  }

  private func isDurableTLSControl(_ task: URLSessionTask) -> Bool {
    startsDurableTLSControl && task.originalRequest?.url == Probe.Route.tlsNormal.url
  }

  private func recordDurableTLSArrival(_ task: URLSessionTask) {
    guard isDurableTLSControl(task) else { return }
    logger.info("Durable TLS control received a download callback.")
  }

  private func recordDurableTLSTerminal(_ task: URLSessionTask, failed: Bool) {
    guard isDurableTLSControl(task) else { return }
    let active = UIApplication.shared.applicationState == .active
    let outcome = failed ? "failure" : "success"
    let activity = active ? "true" : "false"
    logger.info("Durable TLS control terminal active=\(activity, privacy: .public) transport=\(outcome, privacy: .public)")
    durableTLSResult = active ? "Durable TLS transport: " + outcome : "Durable TLS transport: inactive"
  }

  private enum StagingFailureKind: String {
    case original, cleanup
  }

  private func logStagingFailure(
    _ error: any Error, at step: Probe.StagingStep, kind: StagingFailureKind
  ) {
    let domain: String
    let code: Int
    switch error {
    case let failure as Probe.PayloadError:
      domain = "probe-payload"
      code = failure.rawValue
    case let failure as ProbeStorage.Failure:
      domain = "probe-storage"
      code = failure.rawValue
    default:
      let failure = error as NSError
      let allowed = allowedErrorDomain(failure.domain)
      domain = allowed ?? "other"
      code = allowed == nil ? 0 : failure.code
    }
    logger.info(
      "Fixture staging \(kind.rawValue, privacy: .public) step=\(step.rawValue, privacy: .public) domain=\(domain, privacy: .public) code=\(code, privacy: .public)"
    )
  }

  private func staged(_ task: URLSessionDownloadTask, at temporaryURL: URL) {
    var step = Probe.StagingStep.openStorage
    var originalLogged = false
    do {
      let store = try storage()
      step = .loadReceipt
      var state = try store.load()
      guard var receipt = state.pending(taskID: task.taskIdentifier, token: task.taskDescription)
      else {
        report("Callback identity refused.")
        return
      }
      guard state.permits(
        receipt, inCurrentProcess: admittedInThisProcess,
        protectedDataAvailable: UIApplication.shared.isProtectedDataAvailable)
      else {
        receipt.outcome = .denied
        state.receipt = receipt
        step = .saveDeniedReceipt
        try store.save(state)
        report("Staging denied by the synthetic account gate.")
        return
      }
      guard let response = task.response as? HTTPURLResponse,
        let requestURL = task.originalRequest?.url,
        requestURL.absoluteString.utf8.elementsEqual(receipt.route.url.absoluteString.utf8),
        let headers = response.allHeaderFields as? [String: String],
        Probe.matches(
          route: receipt.route, replyURL: response.url, status: response.statusCode,
          headers: headers)
      else {
        receipt.outcome = .failed
        state.receipt = receipt
        step = .saveRejectedReceipt
        try store.save(state)
        report("Response URL, status or metadata refused.")
        return
      }
      do {
        // The daemon owns temporaryURL. Consume it before this delegate callback returns.
        try store.stage(temporaryURL, for: receipt) { step = $0 }
        receipt.outcome = .staged
        state.receipt = receipt
        step = .saveStagedReceipt
        try store.save(state)
      } catch {
        logStagingFailure(error, at: step, kind: .original)
        originalLogged = true
        receipt.outcome = .failed
        state.receipt = receipt
        step = .discardStage
        do {
          try store.discardStage(receipt)
          step = .saveFailedReceipt
          try store.save(state)
        } catch {
          logStagingFailure(error, at: step, kind: .cleanup)
          throw error
        }
        throw error
      }
      report("Verified and staged during the callback.")
      recordHeldEvent("staged")
    } catch ProbeStorage.Failure.locked {
      if !originalLogged {
        logStagingFailure(ProbeStorage.Failure.locked, at: step, kind: .original)
      }
      report("Staging denied because protected data is unavailable.")
    } catch {
      if !originalLogged { logStagingFailure(error, at: step, kind: .original) }
      report("Callback staging failed.")
    }
  }

  private func completed(_ task: URLSessionTask, failed: Bool) {
    var step = Probe.StagingStep.openStorage
    do {
      let store = try storage()
      step = .loadReceipt
      var state = try store.load()
      guard var receipt = state.receipt, receipt.taskID == task.taskIdentifier,
        receipt.token == task.taskDescription,
        receipt.outcome == .pending || (failed && receipt.outcome == .staged)
      else { return }
      step = .discardStage
      try store.discardStage(receipt)
      receipt.outcome = .failed
      state.receipt = receipt
      step = .saveFailedReceipt
      try store.save(state)
      report("The task completed without durable staging.")
    } catch {
      logStagingFailure(error, at: step, kind: .cleanup)
      report("Completion could not settle protected storage.")
    }
  }

  func observeScene(_ phase: ScenePhase) {
    guard phase == .background else { return }
    recordHeldEvent("background")
  }

  private func recordHeldEvent(_ event: String) {
    guard ProcessInfo.processInfo.arguments.contains("--probe-held-https") else { return }
    let pid = ProcessInfo.processInfo.processIdentifier
    let state = UIApplication.shared.applicationState.rawValue
    let time = Int64(Date().timeIntervalSince1970 * 1_000)
    logger.info(
      "Held lifecycle pid=\(pid, privacy: .public) state=\(state, privacy: .public) ms=\(time, privacy: .public) event=\(event, privacy: .public)")
  }

  private func report(_ event: String) {
    status = event
    logger.info("\(event, privacy: .public)")
  }
}

extension DownloadProbe: URLSessionDownloadDelegate {
  // The session delivers all delegate calls on OperationQueue.main.
  nonisolated func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    MainActor.assumeIsolated {
      guard session.configuration.identifier == Probe.sessionID else { return }
      recordDurableTLSArrival(downloadTask)
      staged(downloadTask, at: location)
    }
  }

  nonisolated func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
  ) {
    MainActor.assumeIsolated {
      guard session.configuration.identifier == Probe.sessionID else { return }
      if let error { recordTransportError(error, phase: "background") }
      completed(task, failed: error != nil)
      recordDurableTLSTerminal(task, failed: error != nil)
      if error == nil { recordHeldEvent("task-complete") }
    }
  }

  nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    MainActor.assumeIsolated {
      guard session.configuration.identifier == Probe.sessionID else { return }
      let finished = wakeCompletions
      wakeCompletions.removeAll()
      report("Background session drained \(finished.count) UIKit completion(s).")
      for completion in finished { completion() }
      if !finished.isEmpty { recordHeldEvent("drain-" + String(finished.count)) }
    }
  }
}
