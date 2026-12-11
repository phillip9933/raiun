import FileProvider
import Foundation
import OSLog
import SwiftUI
import notify
import UIKit
import UniformTypeIdentifiers

@main
struct FilesFixtureApp: App {
  var body: some Scene {
    WindowGroup {
      if ProcessInfo.processInfo.arguments.contains("--raiun-files-fixture-registration") {
        Text("Checking the synthetic Files location…")
          .task { _ = await FixtureRegistrationProbe.run() }
      } else if ProcessInfo.processInfo.arguments.contains("--raiun-files-fixture-combined") {
        Text("Checking the synthetic Files document…")
          .task { await FixtureHydrationProbe.runCombined() }
      } else if ProcessInfo.processInfo.arguments.contains("--raiun-files-fixture-ui-enable") {
        FixtureOptInView()
      } else {
        FixtureControls()
      }
    }
  }
}

private struct FixtureControls: View {
  @State private var registered: Bool?
  @State private var busy = false
  @State private var status = "Checking the Files location…"

  var body: some View {
    Form {
      Section {
        Text(status).accessibilityIdentifier("fixture-status")
        Button("Add Files Location", action: add)
          .disabled(busy || registered != false)
        Button("Remove Files Location", role: .destructive, action: remove)
          .disabled(busy || registered != true)
        Button("Check Files Location", action: refresh)
          .disabled(busy)
      } footer: {
        Text("In Files, open Browse and enable Raiun Files Rehearsal under Locations if it is hidden.")
      }
    }
    .task { refresh() }
  }

  private func refresh() {
    run { () }
  }

  private func add() {
    run {
      guard try await fixtureDomain() == nil else { return }
      let domain = NSFileProviderDomain(
        identifier: FixtureDomain.identifier, displayName: FixtureDomain.displayName)
      try await NSFileProviderManager.add(domain)
    }
  }

  private func remove() {
    run {
      guard let domain = try await fixtureDomain() else { return }
      _ = try await NSFileProviderManager.remove(domain, mode: .removeAll)
    }
  }

  private func fixtureDomain() async throws -> NSFileProviderDomain? {
    try await NSFileProviderManager.domains().first { $0.identifier == FixtureDomain.identifier }
  }

  private func run(_ operation: @escaping @MainActor () async throws -> Void) {
    guard !busy else { return }
    busy = true
    Task { @MainActor in
      defer { busy = false }
      do {
        try await operation()
        let exists = try await fixtureDomain() != nil
        registered = exists
        status = exists ? "Synthetic location registered." : "Synthetic location absent."
      } catch {
        let failure = error as NSError
        registered = nil
        status = "File Provider reported \(failure.domain) (\(failure.code))."
      }
    }
  }
}


// Invoked only by the dedicated disposable-simulator registration check.
@MainActor
private enum FixtureRegistrationProbe {
  private enum CheckError: Error {
    case domainAlreadyPresent, domainMissingAfterAdd, domainPresentAfterRemove
  }

  static func run() async -> Bool {
    let result: String
    do {
      guard try await domain() == nil else { throw CheckError.domainAlreadyPresent }
      let newDomain = NSFileProviderDomain(
        identifier: FixtureDomain.identifier, displayName: FixtureDomain.displayName)
      try await NSFileProviderManager.add(newDomain)
      let added: Bool
      do {
        added = try await domain() != nil
      } catch {
        _ = try? await NSFileProviderManager.remove(newDomain, mode: .removeAll)
        throw error
      }
      _ = try await NSFileProviderManager.remove(newDomain, mode: .removeAll)
      guard added else { throw CheckError.domainMissingAfterAdd }
      guard try await domain() == nil else { throw CheckError.domainPresentAfterRemove }
      result = "REGISTERED_AND_REMOVED"
    } catch {
      let failure = error as NSError
      result = "REGISTRATION_FAILED \(failure.domain) \(failure.code)"
    }
    let file = URL.cachesDirectory.appendingPathComponent("raiun-files-fixture-registration.txt")
    do {
      try Data((result + "\n").utf8).write(to: file, options: .atomic)
    } catch {
      // The harness records a missing receipt as a failed probe.
    }
    return result == "REGISTERED_AND_REMOVED"
  }

  private static func domain() async throws -> NSFileProviderDomain? {
    try await NSFileProviderManager.domains().first { $0.identifier == FixtureDomain.identifier }
  }
}

private struct FixtureOptInView: View {
  @State private var pickerPresented = false
  @State private var preparedPickerRoot: VerifiedFixturePickerRoot?
  @State private var presentedPickerRoot: VerifiedFixturePickerRoot?
  @State private var pickerRootReceipt = ""
  @State private var verifyingPickerRoot = false
  @State private var rootSignalReceipt = ""

  private var observesPickerRoot: Bool {
    ProcessInfo.processInfo.arguments.contains("--raiun-files-fixture-document-picker-root")
  }

  private var requestsRootSentinel: Bool {
    #if RAIUN_FIXTURE_ROOT_SENTINEL
    ProcessInfo.processInfo.arguments.contains("--raiun-files-fixture-direct-root-hydration")
    #else
    false
    #endif
  }

  private var observesRootSignalDiagnostic: Bool {
    ProcessInfo.processInfo.arguments.contains("--raiun-files-fixture-root-signal-diagnostic")
  }

  private var pickerObservation: Bool {
    ProcessInfo.processInfo.arguments.contains("--raiun-files-fixture-document-picker")
  }

  private var observesChildURLDiagnostic: Bool {
    ProcessInfo.processInfo.arguments.contains("--raiun-files-fixture-child-url-diagnostic")
  }

  @State private var status = "registering"
  @State private var confirmed = false
  @State private var cancelled = false
  @State private var domainReceipt = ""
  @State private var domainReceiptSequence = 0
  @State private var requestReceipt = ""
  @State private var rootHydrationCauses = ""
  @State private var rootHydrationForwardError = ""
  @State private var rootHydrationCleanupStage = ""
  @State private var metadataRequested = false
  @State private var metadataReceipt = ""
  @State private var finalDomainRequested = false
  @State private var finalDomainReceipt = ""

  private var observesFinalDomain: Bool {
    ProcessInfo.processInfo.arguments.contains("--raiun-files-fixture-final-domain")
  }

  var body: some View {
    Form {
      Text(verbatim: status).accessibilityIdentifier("fixture-opt-in-status")
      if observesPickerRoot {
        Button("Verify synthetic picker root") {
          verifyingPickerRoot = true
          Task { @MainActor in
            defer { verifyingPickerRoot = false }
            let result = await FixtureHydrationProbe.verifiedPickerRoot()
            preparedPickerRoot = result
            pickerRootReceipt = result == nil ? "unverified" : "exact-root"
          }
        }
        .accessibilityIdentifier("fixture-opt-in-verify-picker-root")
        .disabled(status != "waiting-for-files-opt-in" || cancelled || verifyingPickerRoot)
        if !pickerRootReceipt.isEmpty {
          Text(verbatim: pickerRootReceipt)
            .accessibilityIdentifier("fixture-opt-in-picker-root-receipt")
        }
        Button("Open exact synthetic picker root") {
          presentedPickerRoot = preparedPickerRoot
          preparedPickerRoot = nil
        }
        .accessibilityIdentifier("fixture-opt-in-open-picker")
        .disabled(status != "waiting-for-files-opt-in" || cancelled || preparedPickerRoot == nil)
        if observesRootSignalDiagnostic, !rootSignalReceipt.isEmpty {
          Text(verbatim: rootSignalReceipt)
            .accessibilityIdentifier("fixture-opt-in-root-signal-receipt")
        }
      } else if pickerObservation {
        Button("Open synthetic document picker") { pickerPresented = true }
          .accessibilityIdentifier("fixture-opt-in-open-picker")
          .disabled(status != "waiting-for-files-opt-in" || cancelled)
      }
      if observesFinalDomain && !finalDomainReceipt.isEmpty {
        Text(verbatim: finalDomainReceipt)
          .accessibilityIdentifier("fixture-opt-in-final-domain-receipt")
      }
      if requestsRootSentinel {
        Button("Request synthetic root sentinel") { confirmed = true }
          .accessibilityIdentifier("fixture-opt-in-request-root-sentinel")
          .disabled(status != "waiting-for-files-opt-in" || confirmed || cancelled)
      } else {
        Button("Continue after Files opt-in") { confirmed = true }
          .accessibilityIdentifier("fixture-opt-in-continue")
          .disabled(status != "waiting-for-files-opt-in" || confirmed)
      }
      Button("Read synthetic domain") {
        Task {
          domainReceipt = await FixtureHydrationProbe.readDomainReceipt()
          domainReceiptSequence += 1
        }
      }
      .accessibilityIdentifier("fixture-opt-in-read-domain")
      if !domainReceipt.isEmpty {
        Text(verbatim: domainReceipt)
          .accessibilityIdentifier("fixture-opt-in-domain-receipt")
          .accessibilityValue(Text(String(domainReceiptSequence)))
      }
      if !requestReceipt.isEmpty {
        Text(verbatim: requestReceipt).accessibilityIdentifier("fixture-opt-in-request-receipt")
      }
      if requestsRootSentinel && !rootHydrationCauses.isEmpty {
        Text(verbatim: rootHydrationCauses)
          .accessibilityIdentifier("fixture-root-hydration-causes")
      }
      if requestsRootSentinel && !rootHydrationForwardError.isEmpty {
        Text(verbatim: rootHydrationForwardError)
          .accessibilityIdentifier("fixture-root-hydration-forward-error")
      }
      if requestsRootSentinel && !rootHydrationCleanupStage.isEmpty {
        Text(verbatim: rootHydrationCleanupStage)
          .accessibilityIdentifier("fixture-root-hydration-cleanup-stage")
      }
      if ProcessInfo.processInfo.arguments.contains("--raiun-files-fixture-post-failure-metadata") {
        Button("Check synthetic metadata and finish") {
          FixtureHydrationProbe.recordFilesObservationEnd()
          metadataRequested = true
          finalDomainRequested = observesFinalDomain
          cancelled = true
        }
        .accessibilityIdentifier("fixture-post-failure-metadata")
        .disabled(status != "waiting-for-files-opt-in" || cancelled)
        if !metadataReceipt.isEmpty {
          Text(verbatim: metadataReceipt)
            .accessibilityIdentifier("fixture-post-failure-metadata-receipt")
        }
      }
      if observesChildURLDiagnostic {
        Button("Check exact child URL metadata") {
          FixtureHydrationProbe.recordFilesObservationEnd()
          metadataRequested = true
          cancelled = true
        }
        .accessibilityIdentifier("fixture-opt-in-child-url-diagnostic")
        .disabled(status != "waiting-for-files-opt-in" || cancelled)
        if !metadataReceipt.isEmpty {
          Text(verbatim: metadataReceipt)
            .accessibilityIdentifier("fixture-opt-in-child-url-diagnostic-receipt")
        }
      }
      if observesFinalDomain {
        Button("Finish synthetic Files observation") {
          FixtureHydrationProbe.recordFilesObservationEnd()
          finalDomainRequested = true
          cancelled = true
        }
        .accessibilityIdentifier("fixture-opt-in-finish-files")
        .disabled(status != "waiting-for-files-opt-in" || cancelled)
      }
      Button("Cancel synthetic probe") {
        FixtureHydrationProbe.recordFilesObservationEnd()
        cancelled = true
      }
        .accessibilityIdentifier("fixture-opt-in-cancel")
        .disabled(status != "waiting-for-files-opt-in" || cancelled)
    }
    .sheet(
      item: $presentedPickerRoot,
      onDismiss: { FixtureHydrationProbe.closeRootSignalWindow() }
    ) { root in
      ExactRootDocumentPicker(root: root)
        .onAppear { FixtureHydrationProbe.openRootSignalWindow() }
    }
    .fileImporter(isPresented: $pickerPresented, allowedContentTypes: [.item]) { _ in
      // Observe visibility only. Never read or retain a selected URL.
    }
    .task {
      if observesRootSignalDiagnostic {
        rootSignalReceipt = FixtureHydrationProbe.registerRootSignalObserver { value in
          rootSignalReceipt = value
        }
      }
      await FixtureHydrationProbe.runOptIn(
        rootSentinel: requestsRootSentinel, confirmed: { confirmed }, cancelled: { cancelled },
        update: { status = $0 },
        reportRequest: { requestReceipt = $0 },
        reportRootCauses: { rootHydrationCauses = $0 },
        reportRootForwardError: { rootHydrationForwardError = $0 },
        reportRootCleanupStage: { rootHydrationCleanupStage = $0 },
        metadataRequested: { metadataRequested },
        reportMetadata: { metadataReceipt = $0 }, finalDomainRequested: { finalDomainRequested },
        reportFinalDomain: { finalDomainReceipt = $0 })
    }
  }
}

private struct VerifiedFixturePickerRoot: Identifiable {
  let id = UUID()
  let url: URL
}

private struct ExactRootDocumentPicker: UIViewControllerRepresentable {
  let root: VerifiedFixturePickerRoot
  @Environment(\.dismiss) private var dismiss

  func makeCoordinator() -> Coordinator { Coordinator(dismiss: dismiss) }

  func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: false)
    picker.directoryURL = root.url
    picker.delegate = context.coordinator
    return picker
  }

  func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

  @MainActor
  final class Coordinator: NSObject, UIDocumentPickerDelegate {
    private let dismiss: DismissAction

    init(dismiss: DismissAction) { self.dismiss = dismiss }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { dismiss() }

    func documentPicker(
      _ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]
    ) {
      // The probe never selects an item. Ignore any unexpected selection.
      dismiss()
    }
  }
}

// The app owns registration, hydration, and cleanup in one process.
@MainActor
private enum FixtureHydrationProbe {
  private static let log = Logger(
    subsystem: "local.raiun.rehearsal.files.dec09", category: "synthetic-hydration")

  private enum CheckError: Error {
    case domainAlreadyPresent, domainMissingAfterAdd, domainPresentAfterRemove, managerUnavailable
    case optInTimedOut, optInCancelled, rootSentinelAdmissionFailed
  }

  private static var started = false
  private static var rootSignalUsed = false
  private static var rootSignalWindowOpen = false
  private static var rootSignalObserverToken: Int32?
  private static var rootSignalReporter: (@MainActor (String) -> Void)?
  #if RAIUN_FIXTURE_ROOT_SENTINEL
  private static var observationEnded = false
  #endif

  static func runCombined() async {
    guard !started, let run = runID else { return }
    started = true
    let registered = await FixtureRegistrationProbe.run()
    let outcome: String
    if registered {
      outcome = await request(run: run)
    } else {
      outcome = "skipped-registration-failure"
    }
    save(outcome, stage: "manager", run: run)
    if outcome == "completed" {
      // Manager completion may precede extension work.
      try? await Task.sleep(for: .seconds(12))
    }
    _ = await cleanup(run: run)
  }

  static func readDomainReceipt() async -> String {
    do {
      guard let result = try await domain() else { return "domain-absent" }
      return "domain-present enabled=\(result.userEnabled) expectedName=\(result.displayName == FixtureDomain.displayName)"
    } catch {
      return "domain-query-failed"
    }
  }

  static func recordFilesObservationEnd() {
    guard let run = runID else { return }
    #if RAIUN_FIXTURE_ROOT_SENTINEL
    guard !observationEnded else { return }
    observationEnded = true
    #endif
    log.notice("FILES_ACTIVATION_END_V1 \(run, privacy: .public)")
  }

  static func runOptIn(
    rootSentinel: Bool,
    confirmed: @escaping @MainActor () -> Bool,
    cancelled: @escaping @MainActor () -> Bool,
    update: @escaping @MainActor (String) -> Void,
    reportRequest: @escaping @MainActor (String) -> Void,
    reportRootCauses: @MainActor (String) -> Void,
    reportRootForwardError: @MainActor (String) -> Void,
    reportRootCleanupStage: @MainActor (String) -> Void,
    metadataRequested: @escaping @MainActor () -> Bool,
    reportMetadata: @escaping @MainActor (String) -> Void,
    finalDomainRequested: @escaping @MainActor () -> Bool,
    reportFinalDomain: @escaping @MainActor (String) -> Void
  ) async {
    guard !started, let run = runID else { return }
    started = true
    // Registration can activate the provider before Files opens its location.
    log.notice("FILES_ACTIVATION_BEGIN_V1 \(run, privacy: .public)")
    #if RAIUN_FIXTURE_ROOT_SENTINEL
    defer { recordFilesObservationEnd() }
    #endif
    #if RAIUN_FIXTURE_GROUP_PROBE
    let availability = FixtureDomain.documentGroupAvailability
    log.notice("FILES_DOCUMENT_GROUP_HOST_V1 \(availability, privacy: .public)")
    #endif
    var rootRegistrationOwned = false
    let outcome = await request(
      run: run, rootSentinel: rootSentinel, didRegister: { rootRegistrationOwned = true },
      reportRootCauses: reportRootCauses, reportRootForwardError: reportRootForwardError
    ) { registered in
      update("waiting-for-files-opt-in")
      let clock = ContinuousClock()
      let deadline = clock.now.advanced(by: .seconds(660))
      while clock.now < deadline {
        try Task.checkCancellation()
        if cancelled() {
          if finalDomainRequested() {
            reportFinalDomain(await finalDomainReadback())
          }
          if metadataRequested() {
            let observesChildURLDiagnostic = ProcessInfo.processInfo.arguments.contains(
              "--raiun-files-fixture-child-url-diagnostic")
            if observesChildURLDiagnostic {
              log.notice("FILES_CHILD_URL_METADATA_V1 lookup-start")
            }
            let receipt = await metadataReceipt(for: registered)
            if observesChildURLDiagnostic {
              log.notice("FILES_CHILD_URL_METADATA_V1 lookup-finished")
            }
            reportMetadata(receipt)
          }
          throw CheckError.optInCancelled
        }
        if confirmed() {
          if rootSentinel {
            let (state, exact) = await exactRegisteredDomain(timeout: .seconds(6))
            guard state == "present", let exact, exact.userEnabled else {
              throw CheckError.rootSentinelAdmissionFailed
            }
            update("requesting")
            return exact
          }
          guard let admitted = try await domain() else { throw CheckError.domainMissingAfterAdd }
          if admitted.userEnabled && admitted.displayName == FixtureDomain.displayName {
            update("requesting")
            return admitted
          }
        }
        try await Task.sleep(for: .milliseconds(500))
      }
      throw CheckError.optInTimedOut
    }
    save(outcome, stage: "manager", run: run)
    reportRequest(publicRequestReceipt(outcome))
    if outcome == "completed" {
      try? await Task.sleep(for: .seconds(12))
    }
    let usesBoundedDiagnosticCleanup = ProcessInfo.processInfo.arguments.contains(
      "--raiun-files-fixture-root-signal-diagnostic")
    let cleanupResult: String
    if rootSentinel && !rootRegistrationOwned {
      reportRootCleanupStage("registration-not-owned")
      cleanupResult = "cleanup-unverified"
    } else if rootSentinel {
      cleanupResult = await cleanupWithBoundedRemoval(run: run, reportStage: reportRootCleanupStage)
    } else if usesBoundedDiagnosticCleanup {
      cleanupResult = await cleanupWithBoundedRemoval(run: run)
    } else {
      cleanupResult = await cleanup(run: run) ? "domain-absent" : "cleanup-failed"
    }
    if cleanupResult == "domain-absent" {
      update(outcome == "completed" ? "completed-and-removed" : "request-failed-domain-absent")
    } else if cleanupResult == "cleanup-timeout-unverified"
      || cleanupResult == "cleanup-unverified"
    {
      update(cleanupResult)
    } else {
      update("cleanup-failed")
    }
  }

  private static func publicRequestReceipt(_ outcome: String) -> String {
    if outcome == "completed" || outcome == "request-timeout" { return outcome }
    let fields = outcome.split(separator: " ")
    guard fields.count == 3, fields[0] == "failed", let code = Int(fields[2]) else {
      return "unrecognized"
    }
    let domains = ["NSFileProviderErrorDomain", "NSCocoaErrorDomain", "NSPOSIXErrorDomain", "NSURLErrorDomain"]
    let domain = domains.contains(String(fields[1])) ? String(fields[1]) : "other"
    return "failed \(domain) \(code)"
  }

  private static func publicForwardAddressabilityError(_ addressability: String) -> String {
    let prefix = "forward-"
    guard addressability.hasPrefix(prefix) else { return "unavailable" }
    let parts = addressability.dropFirst(prefix.count).split(separator: ":", omittingEmptySubsequences: false)
    let allowed = ["NSFileProviderErrorDomain", "NSCocoaErrorDomain", "NSPOSIXErrorDomain"]
    guard parts.count == 2, let domain = allowed.first(where: { $0 == parts[0] }),
      let code = Int(parts[1])
    else { return "unavailable" }
    return "\(domain):\(code)"
  }

  private static func publicPreAddState(_ state: String) -> String {
    ["absent", "present", "ambiguous", "timeout"].contains(state) ? state : "unverified"
  }

  private static func request(
    run: String, rootSentinel: Bool = false, didRegister: @MainActor () -> Void = {},
    reportRootCauses: @MainActor (String) -> Void = { _ in },
    reportRootForwardError: @MainActor (String) -> Void = { _ in },
    beforeRequest: (@MainActor (NSFileProviderDomain) async throws -> NSFileProviderDomain)? = nil
  ) async -> String {
    do {
      if rootSentinel {
        try Task.checkCancellation()
        let (state, _) = await exactRegisteredDomain(timeout: .seconds(6))
        let preflight = Self.publicPreAddState(state)
        log.notice("FILES_ROOT_HYDRATION_HOST_V1 pre-add-\(preflight, privacy: .public)")
        if state == "timeout" {
          // A read timeout proves neither presence nor absence. Recheck once without adding.
          try Task.checkCancellation()
          let (rechecked, _) = await exactRegisteredDomain(timeout: .seconds(3))
          let receipt = Self.publicPreAddState(rechecked)
          log.notice("FILES_ROOT_HYDRATION_HOST_V1 pre-add-recheck-\(receipt, privacy: .public)")
          guard rechecked == "absent" else { throw CheckError.domainAlreadyPresent }
        } else {
          guard state == "absent" else { throw CheckError.domainAlreadyPresent }
        }
        try Task.checkCancellation()
      } else {
        guard try await domain() == nil else { throw CheckError.domainAlreadyPresent }
      }
      let pending = NSFileProviderDomain(
        identifier: FixtureDomain.identifier, displayName: FixtureDomain.displayName)
      #if RAIUN_FIXTURE_ROOT_SENTINEL
      log.notice("FILES_ROOT_SENTINEL_HOST_V1 add-entered")
      #endif
      try await NSFileProviderManager.add(pending)
      didRegister()
      #if RAIUN_FIXTURE_ROOT_SENTINEL
      log.notice("FILES_ROOT_SENTINEL_HOST_V1 add-returned")
      #endif
      let registered: NSFileProviderDomain
      if rootSentinel {
        let (state, exact) = await exactRegisteredDomain(timeout: .seconds(6))
        guard state == "present", let exact else { throw CheckError.domainMissingAfterAdd }
        registered = exact
      } else {
        guard let existing = try await domain() else { throw CheckError.domainMissingAfterAdd }
        registered = existing
      }
      #if RAIUN_FIXTURE_ROOT_SENTINEL
      log.notice("FILES_ROOT_SENTINEL_HOST_V1 exact-domain-readback")
      let enabled = registered.userEnabled ? "enabled" : "disabled"
      log.notice("FILES_ROOT_SENTINEL_HOST_V1 domain-\(enabled, privacy: .public)")
      #endif
      log.notice("FIXTURE_HYDRATION_BEGIN_V2 \(run, privacy: .public)")
      let admitted: NSFileProviderDomain
      if let beforeRequest {
        admitted = try await beforeRequest(registered)
      } else {
        admitted = registered
      }
      guard let manager = NSFileProviderManager(for: admitted) else {
        throw CheckError.managerUnavailable
      }
      if rootSentinel {
        #if RAIUN_FIXTURE_ROOT_SENTINEL
        guard beforeRequest != nil, admitted.identifier == FixtureDomain.identifier,
          admitted.displayName == FixtureDomain.displayName, admitted.userEnabled
        else { throw CheckError.rootSentinelAdmissionFailed }
        // URL identity verifies addressability only. Byte evidence comes from the extension.
        let addressability = await roundTrip(
          FixtureDomain.rootSentinelIdentifier, using: manager, requireFileURL: true)
        let receipt: String
        switch addressability {
        case "exact", "forward-not-file", "forward-missing", "forward-timeout",
          "reverse-mismatch", "reverse-missing", "reverse-timeout":
          receipt = addressability
        default:
          receipt = addressability.hasPrefix("forward-") ? "forward-error" : "reverse-error"
        }
        log.notice("FILES_ROOT_HYDRATION_HOST_V1 addressability-\(receipt, privacy: .public)")
        if receipt == "forward-error" {
          reportRootForwardError(publicForwardAddressabilityError(addressability))
        }
        guard addressability == "exact" else { throw CheckError.rootSentinelAdmissionFailed }
        try Task.checkCancellation()
        log.notice("FILES_ROOT_HYDRATION_HOST_V1 request-dispatched")
        let request = ManagerRequest()
        let result = await request.wait(
          for: manager, item: FixtureDomain.rootSentinelIdentifier, collectCauses: true)
        reportRootCauses(request.causes)
        return result
        #else
        throw CheckError.rootSentinelAdmissionFailed
        #endif
      }
      return await ManagerRequest().wait(for: manager, item: FixtureDomain.documentIdentifier)
    } catch {
      let failure = error as NSError
      return "failed \(failure.domain) \(failure.code)"
    }
  }

  /// One bounded read of the exact registered domain before metadata and removal.
  private static func finalDomainReadback() async -> String {
    let result = await MetadataStep<String>().wait { finish in
      Task { @MainActor in
        do {
          let exact = try await NSFileProviderManager.domains().filter {
            $0.identifier == FixtureDomain.identifier
          }
          switch exact.count {
          case 0: finish("absent", nil)
          case 1:
            guard let domain = exact.first, domain.displayName == FixtureDomain.displayName else {
              finish("name-mismatch", nil)
              return
            }
            finish(domain.userEnabled ? "enabled" : "disabled", nil)
          default: finish("ambiguous", nil)
          }
        } catch {
          finish("query-failed", nil)
        }
      }
    }
    switch result {
    case .value(let state): return state
    case .inconclusive(let reason): return reason == "timeout" ? "timeout" : "unverified"
    }
  }

  static func registerRootSignalObserver(report: @escaping @MainActor (String) -> Void) -> String {
    guard rootSignalObserverToken == nil, let run = runID else {
      return "root-signal-observer-unavailable"
    }
    rootSignalReporter = report
    let name = rootSignalNotificationName("request", run: run)
    var token: Int32 = 0
    let status = name.withCString { namePointer in
      notify_register_dispatch(namePointer, &token, DispatchQueue.main) { _ in
        Task { @MainActor in await acceptRootSignal(run: run) }
      }
    }
    guard status == 0 else {
      rootSignalReporter = nil
      return "root-signal-observer-unavailable"
    }
    rootSignalObserverToken = token
    return "root-signal-observer-ready"
  }

  static func openRootSignalWindow() {
    rootSignalWindowOpen = true
  }

  static func closeRootSignalWindow() {
    rootSignalWindowOpen = false
    guard !rootSignalUsed, rootSignalObserverToken != nil, let run = runID else { return }
    rootSignalReporter?("root-signal-window-closed")
    cancelRootSignalObserver()
    postRootSignalAcknowledgment(run: run)
  }

  private static func acceptRootSignal(run: String) async {
    guard rootSignalObserverToken != nil, !rootSignalUsed else { return }
    guard rootSignalWindowOpen else {
      rootSignalReporter?("root-signal-window-closed")
      cancelRootSignalObserver()
      postRootSignalAcknowledgment(run: run)
      return
    }
    rootSignalUsed = true
    let (state, domain) = await exactRegisteredDomain(timeout: .seconds(6))
    guard state == "present", let domain, domain.userEnabled,
      let manager = NSFileProviderManager(for: domain)
    else {
      rootSignalReporter?("root-signal-domain-unverified")
      cancelRootSignalObserver()
      postRootSignalAcknowledgment(run: run)
      return
    }
    guard rootSignalWindowOpen else {
      rootSignalReporter?("root-signal-window-closed")
      cancelRootSignalObserver()
      postRootSignalAcknowledgment(run: run)
      return
    }
    let callback = await MetadataStep<String>().wait(timeout: .seconds(8)) { finish in
      manager.signalEnumerator(for: .rootContainer) { error in
        if let error {
          let failure = error as NSError
          let domains = ["NSFileProviderErrorDomain", "NSCocoaErrorDomain", "NSPOSIXErrorDomain"]
          let domain = domains.contains(failure.domain) ? failure.domain : "other"
          finish("root-signal-error-\(domain)-\(failure.code)", nil)
        } else {
          finish("root-signalled", nil)
        }
      }
    }
    let result: String
    switch callback {
    case .value(let value): result = value
    case .inconclusive(let reason): result = "root-signal-\(reason)"
    }
    rootSignalReporter?(result)
    cancelRootSignalObserver()
    postRootSignalAcknowledgment(run: run)
  }

  private static func rootSignalNotificationName(_ stage: String, run: String) -> String {
    "local.raiun.rehearsal.files.dec09.root-signal.\(stage).\(run)"
  }

  private static func postRootSignalAcknowledgment(run: String) {
    let name = rootSignalNotificationName("ack", run: run)
    _ = name.withCString { notify_post($0) }
  }

  private static func cancelRootSignalObserver() {
    if let token = rootSignalObserverToken {
      _ = notify_cancel(token)
      rootSignalObserverToken = nil
    }
    rootSignalReporter = nil
    rootSignalWindowOpen = false
  }

  private static func cleanupWithBoundedRemoval(
    run: String, reportStage: @MainActor (String) -> Void = { _ in }
  ) async -> String {
    log.notice("FIXTURE_HYDRATION_END_V2 \(run, privacy: .public)")
    cancelRootSignalObserver()
    let (domainState, domain) = await exactRegisteredDomain(timeout: .seconds(6))
    if domainState == "absent" {
      reportStage("before-remove-absent")
      save("domain-absent", stage: "cleanup", run: run)
      return "domain-absent"
    }
    guard domainState == "present", let domain else {
      reportStage(domainState == "timeout" ? "before-remove-readback-timeout" : "before-remove-readback-unverified")
      let result = domainState == "timeout" ? "cleanup-timeout-unverified" : "cleanup-unverified"
      save(result, stage: "cleanup", run: run)
      return result
    }
    let removal = await MetadataStep<String>().wait(timeout: .seconds(12)) { finish in
      NSFileProviderManager.remove(domain, mode: .removeAll) { _, error in
        if let error {
          let failure = error as NSError
          let allowed = ["NSFileProviderErrorDomain", "NSCocoaErrorDomain", "NSPOSIXErrorDomain"]
          let name = allowed.contains(failure.domain) ? failure.domain : "other"
          finish("remove-error-\(name)-\(failure.code)", nil)
        } else {
          finish("removed", nil)
        }
      }
    }
    guard case .value("removed") = removal else {
      if case .inconclusive("timeout") = removal {
        reportStage("remove-timeout")
        save("cleanup-timeout-unverified", stage: "cleanup", run: run)
        return "cleanup-timeout-unverified"
      }
      reportStage("remove-failed")
      save("cleanup-failed", stage: "cleanup", run: run)
      return "cleanup-failed"
    }
    let (finalState, _) = await exactRegisteredDomain(timeout: .seconds(6))
    guard finalState == "absent" else {
      reportStage(finalState == "timeout" ? "after-remove-readback-timeout" : "after-remove-readback-unverified")
      let result = finalState == "timeout" ? "cleanup-timeout-unverified" : "cleanup-unverified"
      save(result, stage: "cleanup", run: run)
      return result
    }
    reportStage("after-remove-absent")
    save("domain-absent", stage: "cleanup", run: run)
    return "domain-absent"
  }

  @MainActor
  private final class DomainReadback {
    var domain: NSFileProviderDomain?
  }

  @MainActor
  private static func exactRegisteredDomain(timeout: Duration) async -> (
    state: String, domain: NSFileProviderDomain?
  ) {
    let readback = DomainReadback()
    let result = await MetadataStep<String>().wait(timeout: timeout) { finish in
      NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
        guard error == nil else {
          finish(nil, error)
          return
        }
        Task { @MainActor in
          let exact = domains.filter { $0.identifier == FixtureDomain.identifier }
          if exact.isEmpty {
            finish("absent", nil)
          } else if exact.count == 1, let domain = exact.first,
            domain.displayName == FixtureDomain.displayName
          {
            readback.domain = domain
            finish("present", nil)
          } else {
            finish("ambiguous", nil)
          }
        }
      }
    }
    switch result {
    case .value(let state): return (state, readback.domain)
    case .inconclusive(let reason): return (reason == "timeout" ? "timeout" : "unverified", nil)
    }
  }

  @MainActor
  private final class PickerManagerAdmission {
    var manager: NSFileProviderManager?
  }

  static func verifiedPickerRoot() async -> VerifiedFixturePickerRoot? {
    let admission = PickerManagerAdmission()
    let eligibility = await MetadataStep<Bool>().wait { finish in
      Task { @MainActor in
        do {
          let domains = try await NSFileProviderManager.domains().filter {
            $0.identifier == FixtureDomain.identifier
          }
          guard domains.count == 1, let domain = domains.first, domain.userEnabled,
            domain.displayName == FixtureDomain.displayName
          else {
            finish(false, nil)
            return
          }
          admission.manager = NSFileProviderManager(for: domain)
          finish(admission.manager != nil, nil)
        } catch {
          finish(nil, error)
        }
      }
    }
    guard case .value(true) = eligibility, let manager = admission.manager else { return nil }
    let lookup = await MetadataStep<URL>().wait { finish in
      manager.getUserVisibleURL(for: .rootContainer, completionHandler: finish)
    }
    guard case .value(let url) = lookup, url.isFileURL else { return nil }
    let domainID = FixtureDomain.identifier.rawValue
    let rootID = NSFileProviderItemIdentifier.rootContainer.rawValue
    let reverse = await MetadataStep<Bool>().wait { finish in
      NSFileProviderManager.getIdentifierForUserVisibleFile(at: url) { item, domain, error in
        finish(item?.rawValue == rootID && domain?.rawValue == domainID, error)
      }
    }
    guard case .value(true) = reverse else { return nil }
    return VerifiedFixturePickerRoot(url: url)
  }

  private static func metadataReceipt(for registered: NSFileProviderDomain) async -> String {
    guard let manager = NSFileProviderManager(for: registered) else { return "manager-unavailable" }
    let root = await roundTrip(.rootContainer, using: manager)
    let folder = await roundTrip(NSFileProviderItemIdentifier("fixture-folder-v1"), using: manager)
    #if RAIUN_FIXTURE_ROOT_SENTINEL
    if ProcessInfo.processInfo.arguments.contains("--raiun-files-fixture-sentinel-metadata") {
      let sentinel = await roundTrip(
        FixtureDomain.rootSentinelIdentifier, using: manager)
      return "root=\(root) folder=\(folder) sentinel=\(sentinel)"
    }
    #endif
    return "root=\(root) folder=\(folder)"
  }

  private static func roundTrip(
    _ identifier: NSFileProviderItemIdentifier, using manager: NSFileProviderManager,
    requireFileURL: Bool = false
  ) async -> String {
    let lookup = await MetadataStep<URL>().wait { finish in
      manager.getUserVisibleURL(for: identifier) { url, error in
        finish(url, error)
      }
    }
    switch lookup {
    case let .value(url):
      guard !requireFileURL || url.isFileURL else { return "forward-not-file" }
      let identifierValue = identifier.rawValue
      let domainValue = FixtureDomain.identifier.rawValue
      let reverse = await MetadataStep<Bool>().wait { finish in
        NSFileProviderManager.getIdentifierForUserVisibleFile(at: url) { item, domain, error in
          let matches = item?.rawValue == identifierValue && domain?.rawValue == domainValue
          finish(matches, error)
        }
      }
      switch reverse {
      case .value(true): return "exact"
      case .value(false): return "reverse-mismatch"
      case let .inconclusive(reason): return "reverse-\(reason)"
      }
    case let .inconclusive(reason):
      return "forward-\(reason)"
    }
  }

  @MainActor
  private final class MetadataStep<Value: Sendable> {
    enum Outcome: Sendable {
      case value(Value)
      case inconclusive(String)
    }

    private var pending: CheckedContinuation<Outcome, Never>?
    private var timer: Task<Void, Never>?

    func wait(
      timeout: Duration = .seconds(3),
      start: (@escaping @Sendable (Value?, (any Error)?) -> Void) -> Void
    ) async -> Outcome {
      await withCheckedContinuation { continuation in
        pending = continuation
        timer = Task { @MainActor in
          do { try await Task.sleep(for: timeout) } catch { return }
          finish(.inconclusive("timeout"))
        }
        start { [weak self] value, error in
          let outcome: Outcome
          if let error {
            let failure = error as NSError
            let allowed = ["NSFileProviderErrorDomain", "NSCocoaErrorDomain", "NSPOSIXErrorDomain"]
            let domain = allowed.contains(failure.domain) ? failure.domain : "other"
            outcome = .inconclusive("\(domain):\(failure.code)")
          } else if let value {
            outcome = .value(value)
          } else {
            outcome = .inconclusive("missing")
          }
          Task { @MainActor [weak self] in self?.finish(outcome) }
        }
      }
    }

    private func finish(_ outcome: Outcome) {
      guard let continuation = pending else { return }
      pending = nil
      timer?.cancel()
      timer = nil
      continuation.resume(returning: outcome)
    }
  }

  private static func cleanup(run: String) async -> Bool {
    log.notice("FIXTURE_HYDRATION_END_V2 \(run, privacy: .public)")
    let outcome: String
    do {
      if let admitted = try await domain() {
        _ = try await NSFileProviderManager.remove(admitted, mode: .removeAll)
      }
      guard try await domain() == nil else { throw CheckError.domainPresentAfterRemove }
      outcome = "domain-absent"
    } catch {
      let failure = error as NSError
      outcome = "failed \(failure.domain) \(failure.code)"
    }
    save(outcome, stage: "cleanup", run: run)
    return outcome == "domain-absent"
  }

  @MainActor
  private final class ManagerRequest {
    private var pending: CheckedContinuation<String, Never>?
    private var timeout: Task<Void, Never>?
    private(set) var causes = "unobserved"
    private nonisolated static let allowedDomains = [
      "NSFileProviderErrorDomain", "NSCocoaErrorDomain", "NSPOSIXErrorDomain", "NSURLErrorDomain",
    ]

    func wait(
      for manager: NSFileProviderManager, item: NSFileProviderItemIdentifier,
      collectCauses: Bool = false
    ) async -> String {
      await withCheckedContinuation { continuation in
        pending = continuation
        timeout = Task { @MainActor in
          do { try await Task.sleep(for: .seconds(25)) } catch { return }
          self.finish("request-timeout")
        }
        manager.requestDownloadForItem(
          withIdentifier: item, requestedRange: nil
        ) { [weak self] error in
          let result: String
          let causes: String
          if let error {
            let failure = error as NSError
            let domain = collectCauses && !Self.allowedDomains.contains(failure.domain)
              ? "other" : failure.domain
            result = "failed \(domain) \(failure.code)"
            causes = collectCauses ? Self.boundedCauses(for: failure) : "unobserved"
          } else {
            result = "completed"
            causes = collectCauses ? "none" : "unobserved"
          }
          Task { @MainActor [weak self] in self?.finish(result, causes: causes) }
        }
      }
    }

    private nonisolated static func boundedCauses(for error: NSError) -> String {
      let singular = error.userInfo[NSUnderlyingErrorKey] as? NSError
      let multiple = error.userInfo[NSMultipleUnderlyingErrorsKey] as? NSArray
      var nested: [NSError] = singular.map { [$0] } ?? []
      for index in 0..<min(multiple?.count ?? 0, 2) {
        guard nested.count < 2,
          let cause = multiple?.object(at: index) as? NSError,
          cause !== error, !nested.contains(where: { $0 === cause })
        else { continue }
        nested.append(cause)
      }
      if let first = nested.first, nested.count == 1, first !== error,
        let next = first.userInfo[NSUnderlyingErrorKey] as? NSError,
        next !== first, next !== error
      {
        nested.append(next)
      }
      let codes = nested.compactMap { cause in
        cause !== error && allowedDomains.contains(cause.domain)
          ? "\(cause.domain):\(cause.code)" : nil
      }
      if nested.isEmpty { return "none" }
      return codes.isEmpty ? "unavailable" : codes.joined(separator: ",")
    }

    private func finish(_ outcome: String, causes: String = "unobserved") {
      guard let continuation = pending else { return }
      self.causes = causes
      pending = nil
      timeout?.cancel()
      timeout = nil
      continuation.resume(returning: outcome)
    }
  }

  private static var runID: String? {
    ProcessInfo.processInfo.arguments.last
      .flatMap { UUID(uuidString: $0) }?.uuidString.lowercased()
  }

  private static func save(_ outcome: String, stage: String, run: String) {
    let file = URL.cachesDirectory.appendingPathComponent(
      "raiun-files-fixture-hydration-\(stage)-\(run).txt")
    do {
      try Data((outcome + "\n").utf8).write(to: file, options: .atomic)
    } catch {
      // The runner reports a missing receipt independently of unified logging.
    }
  }

  private static func domain() async throws -> NSFileProviderDomain? {
    try await NSFileProviderManager.domains().first { $0.identifier == FixtureDomain.identifier }
  }
}
