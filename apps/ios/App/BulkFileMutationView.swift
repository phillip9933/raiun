import RaiunCore
import SwiftUI

struct BulkFileMutationView: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  let review: BulkFileMutationReview

  @State private var path: [DestinationStep]
  @State private var browseID = UUID()
  @State private var loadedBrowseID: UUID?
  @State private var folders: [CloudItem] = []
  @State private var browseFailed = false
  @State private var running: Task<Void, Never>?
  @State private var stopping = false
  @State private var processed = 0
  @State private var report: BulkFileMutationReport?

  private struct DestinationStep {
    let name: String
    let folder: BulkMutationFolder
  }

  init(review: BulkFileMutationReview) {
    self.review = review
    _path = State(initialValue: [
      DestinationStep(name: review.source.space.name, folder: .root(review.source.space))
    ])
  }

  private var destination: BulkMutationFolder? {
    review.operation == .delete ? nil : path.last?.folder
  }

  private var canSubmit: Bool {
    report == nil && running == nil && !store.loading && scenePhase == .active
      && review.contextIsCurrent(in: store)
      && (review.operation == .delete
        || (loadedBrowseID == browseID
          && destination.map {
            store.bulkMutationDestinationIsValid($0, review: review)
          } == true))
  }

  var body: some View {
    NavigationStack {
      Form {
        Section("Source") {
          LabeledContent("Account", value: review.account.displayName)
          LabeledContent(
            "Server", value: review.account.server.host ?? review.account.server.absoluteString)
          LabeledContent("Folder", value: review.sourcePath)
        }
        if review.operation != .delete { destinationSection }
        Section {
          ForEach(Array(review.targets.enumerated()), id: \.element.id) { index, target in
            VStack(alignment: .leading) {
              Label(target.item.name, systemImage: target.item.isFolder ? "folder" : "doc")
              if let report {
                Text(report.outcomes[index].label).font(.caption).foregroundStyle(.secondary)
              }
            }
            .accessibilityElement(children: .combine)
          }
        } header: {
          Text("\(review.targets.count) selected")
        } footer: {
          if review.operation == .delete {
            if review.targets.contains(where: { $0.item.isFolder }) {
              Text("Deleting a folder also deletes its contents.")
            }
            Text("If someone edits an item during deletion, their changes may be deleted too.")
          } else {
            Text(
              "Avoid changes in both folders until the operation finishes. A simultaneous edit could be overwritten."
            )
          }
        }
        if running != nil {
          Section {
            ProgressView(value: Double(processed), total: Double(review.targets.count)) {
              Text(stopping ? "Stopping…" : "Processing selected items…")
            } currentValueLabel: {
              Text("\(processed) of \(review.targets.count)")
            }
          }
        }
        if let report {
          Section {
            Text(
              "\(report.outcomes.count(where: { $0 == .completed })) of \(report.outcomes.count) completed"
            )
            if report.refreshRequired || report.outcomes.contains(where: { $0 != .completed }) {
              Text("Refresh and check the folders before trying again.")
                .foregroundStyle(.secondary)
            }
          }
          .accessibilityIdentifier("files.selection.mutation-result")
        }
      }
      .navigationTitle(review.operation.reviewTitle)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          if let running {
            Button("Stop", role: .cancel) {
              stopping = true
              running.cancel()
            }
            .disabled(stopping)
          } else {
            Button(report == nil ? "Cancel" : "Close", role: .cancel) { dismiss() }
          }
        }
        if report == nil && running == nil {
          ToolbarItem(placement: .confirmationAction) {
            Button(
              review.operation.actionTitle, role: review.operation == .delete ? .destructive : nil,
              action: submit
            )
            .disabled(!canSubmit)
            .accessibilityIdentifier("files.selection.mutation-confirm")
          }
        }
      }
      .interactiveDismissDisabled(running != nil)
      .task(id: browseID) { await browse() }
      .onChange(of: review.contextIsCurrent(in: store)) { _, available in
        if !available {
          running?.cancel()
          dismiss()
        }
      }
      .onChange(of: scenePhase) { _, phase in
        if phase != .active {
          running?.cancel()
          dismiss()
        }
      }
      .onDisappear { running?.cancel() }
    }
  }

  private var destinationSection: some View {
    Section {
      if let destination {
        LabeledContent("Folder", value: path.map(\.name).joined(separator: " / "))
          .accessibilityIdentifier("files.selection.mutation-destination")
        if report == nil && running == nil {
          Button("Choose another Space") { choose([]) }
          if path.count > 1 {
            Button("Up one folder", systemImage: "arrow.up") { choose(Array(path.dropLast())) }
          }
          ForEach(folders) { child in
            Button(child.name, systemImage: "folder") {
              choose(
                path + [
                  DestinationStep(
                    name: child.name,
                    folder: BulkMutationFolder(
                      space: destination.space, url: child.url, itemID: child.id))
                ])
            }
          }
          if browseFailed {
            Text("The folder could not be checked.").foregroundStyle(.secondary)
            Button("Retry loading folders") { choose(path) }
          } else if loadedBrowseID != browseID {
            ProgressView("Loading folders…")
          } else if !store.bulkMutationDestinationIsValid(destination, review: review) {
            Text("Choose a different destination folder.").foregroundStyle(.secondary)
          }
        }
      } else {
        ForEach(store.spaces) { space in
          Button(space.name, systemImage: "square.stack.3d.up") {
            choose([DestinationStep(name: space.name, folder: .root(space))])
          }
        }
      }
    } header: {
      Text("Destination")
    } footer: {
      Text("Existing names are skipped.")
    }
  }

  private func choose(_ newPath: [DestinationStep]) {
    guard report == nil, running == nil else { return }
    folders = []
    browseFailed = false
    path = newPath
    browseID = UUID()
  }

  private func browse() async {
    guard let destination else { return }
    let request = browseID
    do {
      let result = try await store.browseBulkMutationDestination(destination, review: review)
      try Task.checkCancellation()
      guard browseID == request else { return }
      folders = result
      loadedBrowseID = request
    } catch {
      if !Task.isCancelled && browseID == request { browseFailed = true }
    }
  }

  private func submit() {
    guard canSubmit else { return }
    let folder = destination
    running = Task {
      defer { running = nil }
      do {
        let result = try await store.applyBulkFileMutation(review, destination: folder) {
          processed = $0
        }
        if review.contextIsCurrent(in: store) { report = result }
      } catch {
        if review.contextIsCurrent(in: store) {
          report = BulkFileMutationReport(
            outcomes: Array(repeating: .notStarted, count: review.targets.count),
            refreshRequired: true)
        }
      }
    }
  }
}

extension BulkFileOperation {
  fileprivate var reviewTitle: LocalizedStringKey {
    switch self {
    case .copy: "Review copy"
    case .move: "Review move"
    case .delete: "Review deletion"
    }
  }

  fileprivate var actionTitle: LocalizedStringKey {
    switch self {
    case .copy: "Copy selected"
    case .move: "Move selected"
    case .delete: "Delete selected"
    }
  }
}

extension BulkFileMutationOutcome {
  fileprivate var label: LocalizedStringKey {
    switch self {
    case .completed: "Completed"
    case .refused: "Could not complete"
    case .uncertain: "Check server"
    case .notStarted: "Not started"
    }
  }
}
