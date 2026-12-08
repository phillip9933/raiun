import FileProvider
import Foundation
import OSLog
import SwiftUI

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

// The app owns registration, hydration, and cleanup in one process.
@MainActor
private enum FixtureHydrationProbe {
  private static let log = Logger(
    subsystem: "local.raiun.rehearsal.files.dec09", category: "synthetic-hydration")

  private enum CheckError: Error {
    case domainAlreadyPresent, domainMissingAfterAdd, domainPresentAfterRemove, managerUnavailable
  }

  private static var started = false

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
    await cleanup(run: run)
  }

  private static func request(run: String) async -> String {
    do {
      guard try await domain() == nil else { throw CheckError.domainAlreadyPresent }
      let pending = NSFileProviderDomain(
        identifier: FixtureDomain.identifier, displayName: FixtureDomain.displayName)
      try await NSFileProviderManager.add(pending)
      guard let admitted = try await domain() else { throw CheckError.domainMissingAfterAdd }
      guard let manager = NSFileProviderManager(for: admitted) else {
        throw CheckError.managerUnavailable
      }
      log.notice("FIXTURE_HYDRATION_BEGIN_V2 \(run, privacy: .public)")
      return await ManagerRequest().wait(for: manager)
    } catch {
      let failure = error as NSError
      return "failed \(failure.domain) \(failure.code)"
    }
  }

  private static func cleanup(run: String) async {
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
  }

  @MainActor
  private final class ManagerRequest {
    private var pending: CheckedContinuation<String, Never>?
    private var timeout: Task<Void, Never>?

    func wait(for manager: NSFileProviderManager) async -> String {
      await withCheckedContinuation { continuation in
        pending = continuation
        timeout = Task { @MainActor in
          do { try await Task.sleep(for: .seconds(25)) } catch { return }
          self.finish("request-timeout")
        }
        manager.requestDownloadForItem(
          withIdentifier: FixtureDomain.documentIdentifier, requestedRange: nil
        ) { [weak self] error in
          let result: String
          if let error {
            let failure = error as NSError
            result = "failed \(failure.domain) \(failure.code)"
          } else {
            result = "completed"
          }
          Task { @MainActor [weak self] in self?.finish(result) }
        }
      }
    }

    private func finish(_ outcome: String) {
      guard let continuation = pending else { return }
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
