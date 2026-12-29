@preconcurrency import FileProvider
import Foundation
import RaiunCore
import SwiftUI
import UIKit

/// Simulator integration. A separate, explicit export, never automatic mirroring of Offline.
@MainActor
enum FilesLocationController {
  private static var inFlight = false

  static func installed() async throws -> UUID? {
    let storage = try FilesDomain.storage()
    let ids = try await NSFileProviderManager.domains().compactMap {
      FilesDomain.uuid($0.identifier)
    }
    let active = try storage.currentDomain()
    let known = Set(ids + [active].compactMap { $0 })
    guard known.count <= 1 else { throw CocoaError(.fileReadCorruptFile) }
    return known.first
  }

  static func publish(
    _ review: BulkFilesCopyReview, store: AppStore, revision: UUID
  ) async throws {
    guard !inFlight else { throw CancellationError() }
    inFlight = true
    defer { inFlight = false }
    guard try await installed() == nil else { throw CocoaError(.fileWriteFileExists) }
    let check: @MainActor @Sendable () throws -> Void = {
      try Task.checkCancellation()
      guard review.activeRevision(in: store) == revision else { throw CancellationError() }
    }
    try check()
    try review.consume(in: store, revision: revision)
    let connection = store.browsingTransport(review.account, admission: review.admission) {
      try check()
    }
    let authorization = try await store.credential(review.account)
    let account = store.makeClient(review.account).account
    let parent = review.source
    var files: [(name: String, bytes: Data)] = []
    var remaining: Int64 = 128 * 1_024 * 1_024
    for target in review.targets {
      try check()
      let item = target.item
      guard let length = item.size, length >= 0, length <= remaining else {
        throw CloudError.responseTooLarge
      }
      let reader = connection.ordinaryCopyReader(account: account, item: item, space: parent.space)
      let copy = try await store.network {
        try await reader.read(
          for: item, in: parent.space, credential: authorization, expectedParentID: parent.itemID,
          requireCurrent: { try await check() })
      }
      try check()
      guard copy.name.utf8.elementsEqual(item.name.utf8), copy.bytes.count == length else {
        throw CloudError.preconditionRequired
      }
      remaining -= length
      files.append((name: copy.name, bytes: copy.bytes))
    }

    _ = try await writeAndRegister(files: files, requireCurrent: check)
  }

  static func publishFixture() async throws -> UUID {
    guard !inFlight else { throw CancellationError() }
    inFlight = true
    defer { inFlight = false }
    let check: @MainActor () throws -> Void = {
      try Task.checkCancellation()
      let arguments = ProcessInfo.processInfo.arguments
      guard arguments.contains("--ui-testing"), arguments.contains("--ui-files-location"),
        UIApplication.shared.applicationState == .active,
        UIApplication.shared.isProtectedDataAvailable
      else { throw CancellationError() }
    }
    try check()
    guard try await installed() == nil else { throw CocoaError(.fileWriteFileExists) }
    return try await writeAndRegister(
      files: [
        ("Demo.txt", Data("Raiun sample\n".utf8)),
        ("Guide.md", Data("# Guide\n".utf8)),
        ("Empty.txt", Data()),
      ],
      requireCurrent: check)
  }

  private static func writeAndRegister(
    files: [(name: String, bytes: Data)], requireCurrent: @MainActor () throws -> Void
  ) async throws -> UUID {
    try requireCurrent()
    let storage = try FilesDomain.storage()
    let writer = Task.detached(priority: .userInitiated) { [files] in
      try storage.publish(files: files)
    }
    let id = try await withTaskCancellationHandler {
      try await writer.value
    } onCancel: {
      writer.cancel()
    }
    do {
      try requireCurrent()
      let domain = NSFileProviderDomain(
        identifier: FilesDomain.identifier(id), displayName: FilesDomain.name)
      try await NSFileProviderManager.add(domain)
      try requireCurrent()
      let registered = try await NSFileProviderManager.domains().compactMap {
        FilesDomain.uuid($0.identifier)
      }
      guard registered == [id], try storage.currentDomain() == id,
        try storage.entries(domain: id).count == files.count
      else { throw CocoaError(.fileReadUnknown) }
      try requireCurrent()
      return id
    } catch {
      // Once the writer returns an ID, rollback must finish even if the
      // view's task was cancelled while registration was suspended.
      try await Task { try await revoke(id) }.value
      throw error
    }
  }

  static func remove(_ id: UUID) async throws {
    guard !inFlight else { throw CancellationError() }
    inFlight = true
    defer { inFlight = false }
    guard try await installed() == id else { throw CancellationError() }
    try await Task { try await revoke(id) }.value
  }

  private static func revoke(_ id: UUID) async throws {
    let storage = try FilesDomain.storage()
    for attempt in 0..<10 {
      do {
        try storage.retire(domain: id)
        break
      } catch FilesSnapshot.Failure.staleDomain {
        // Registration can survive a restart after storage was withdrawn.
        guard try storage.currentDomain() == nil else { throw CancellationError() }
        break
      } catch FilesSnapshot.Failure.busy where attempt < 9 {
        try await Task.sleep(for: .milliseconds(100))
      }
    }
    if let domain = try await NSFileProviderManager.domains().first(where: {
      $0.identifier == FilesDomain.identifier(id)
    }) {
      _ = try await NSFileProviderManager.remove(domain, mode: .removeAll)
    }
    guard try await installed() == nil else { throw CocoaError(.fileWriteUnknown) }
  }
}

@MainActor
struct FilesLocationPanel: View {
  let review: BulkFilesCopyReview?
  var finished: () -> Void = {}
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var phase
  @State private var work: Task<Void, Never>?
  @State private var domain: UUID?
  @State private var ready = false
  @State private var failed = false
  @State private var confirm = false

  var body: some View {
    Group {
      if work != nil {
        ProgressView()
      } else if failed {
        Text("Check Raiun Copies in Files before trying again.")
        Button("Refresh") { refresh() }
      } else if let domain {
        Button("Remove Raiun Copies from Files", role: .destructive) { confirm = true }
          .confirmationDialog("Remove this location and its saved copies?", isPresented: $confirm) {
            Button("Remove", role: .destructive) { remove(domain) }
            Button("Cancel", role: .cancel) {}
          }
        Text("Copies already saved by other apps remain outside Raiun.")
      } else if let review, ready {
        Text(
          "These read-only copies stay in Files outside App Lock until removed. Other apps can read or save them. The copies do not update."
        )
        Button("Make available in Raiun Copies") { confirm = true }
          .confirmationDialog("Make these copies available outside Raiun?", isPresented: $confirm) {
            Button("Export copies") { publish(review) }
            Button("Cancel", role: .cancel) {}
          }
      }
    }
    .task { refresh() }
    .onChange(of: phase) { _, phase in if phase != .active { work?.cancel() } }
    .onDisappear { work?.cancel() }
  }

  private func refresh() {
    guard work == nil else { return }
    work = Task {
      defer { work = nil }
      do {
        domain = try await FilesLocationController.installed()
        failed = false
        ready = true
      } catch { failed = true }
    }
  }

  private func publish(_ review: BulkFilesCopyReview) {
    guard work == nil, let revision = review.activeRevision(in: store) else { return }
    work = Task {
      defer { work = nil }
      do {
        try await FilesLocationController.publish(review, store: store, revision: revision)
        finished()
      } catch { failed = true }
    }
  }

  private func remove(_ id: UUID) {
    guard work == nil, domain == id, phase == .active, store.contentIsReady else { return }
    work = Task {
      defer { work = nil }
      do {
        try await FilesLocationController.remove(id)
        domain = nil
      } catch { failed = true }
    }
  }
}
