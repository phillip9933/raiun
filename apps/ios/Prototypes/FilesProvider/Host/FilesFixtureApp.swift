import FileProvider
import Foundation
import SwiftUI

@main
struct FilesFixtureApp: App {
  var body: some Scene {
    WindowGroup {
      if ProcessInfo.processInfo.arguments.contains("--raiun-files-fixture-registration") {
        Text("Checking the synthetic Files location…")
          .task { await FixtureRegistrationProbe.run() }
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

  static func run() async {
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
  }

  private static func domain() async throws -> NSFileProviderDomain? {
    try await NSFileProviderManager.domains().first { $0.identifier == FixtureDomain.identifier }
  }
}
