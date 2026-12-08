import Foundation
import SwiftUI

@MainActor
struct ProjectSpaceCreationSheet: View {
  enum State: Equatable {
    case checkingPermission, ready, denied, creating
    case awaitingDiscovery(UUID)
    case unconfirmed(UUID)
    case verifying(UUID)
    case created, unavailable, failed, anotherWindow, warningCleared
  }

  enum CloseReason {
    case cancelled, closed, created, reviewSpaces
  }

  let context: AccountSearchContext
  let state: State
  let windowIsCurrent: Bool
  let isCurrent: (AccountSearchContext) -> Bool
  let reviewedName: (String) -> String?
  let onCreate: (String) -> Void
  let onVerify: (UUID) -> Void
  let onClearWarning: (UUID) -> Void
  let onClose: (CloseReason) -> Void

  @Environment(\.scenePhase) private var scenePhase
  @State private var draft = ""
  @State private var review: String?
  @State private var submitted = false
  @State private var invalidated = false
  @State private var closing = false
  @State private var reviewWarning: UUID?
  @FocusState private var nameFocused: Bool
  @AccessibilityFocusState private var reviewFocused: Bool

  private var available: Bool {
    !invalidated && scenePhase == .active && windowIsCurrent && isCurrent(context)
  }

  private var canEdit: Bool { available && state == .ready && !submitted && !closing }

  var body: some View {
    NavigationStack {
      Form {
        if available {
          destination
          if canEdit {
            if let review {
              reviewSection(review)
            } else {
              nameSection
            }
          } else {
            statusSection
          }
        } else {
          Section {
            status("This window or account changed. Open Create Space again to continue.")
          }
        }
      }
      .navigationTitle("Create Space")
      .navigationBarTitleDisplayMode(.inline)
      .scrollDismissesKeyboard(.interactively)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(closeTitle, role: .cancel) { close() }
            .frame(minWidth: 44, minHeight: 44)
            .disabled(closing)
            .accessibilityIdentifier("project-space-create.close")
        }
      }
    }
    .confirmationDialog(
      "Clear the local creation warning?",
      isPresented: Binding(
        get: { available && reviewWarning != nil },
        set: { if !$0 { reviewWarning = nil } }
      ), titleVisibility: .visible, presenting: reviewWarning
    ) { attemptID in
      Button("Clear warning", role: .destructive) {
        guard available, !closing, state == .unconfirmed(attemptID) else { return }
        onClearWarning(attemptID)
      }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text("Review Spaces before continuing. The earlier request may still create a Space.")
    }
    .interactiveDismissDisabled()
    .onChange(of: available, initial: true) { _, current in
      guard !current else { return }
      invalidated = true
      nameFocused = false
      reviewFocused = false
      draft = ""
      review = nil
      reviewWarning = nil
    }
  }

  private var destination: some View {
    Section("Destination") {
      VStack(alignment: .leading, spacing: 4) {
        Text("Account").font(.headline)
        Text(verbatim: context.account.displayName).fixedSize(horizontal: false, vertical: true)
        if context.account.username != context.account.displayName {
          Text(verbatim: context.account.username).fixedSize(horizontal: false, vertical: true)
        }
      }
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("project-space-create.account")
      if let server = serverLabel {
        VStack(alignment: .leading, spacing: 4) {
          Text("Server").font(.headline)
          Text(verbatim: server).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("project-space-create.server")
      }
    }
  }

  private var serverLabel: String? {
    guard
      var components = URLComponents(url: context.account.server, resolvingAgainstBaseURL: false),
      components.host != nil
    else { return nil }
    components.user = nil
    components.password = nil
    components.query = nil
    components.fragment = nil
    return components.string
  }

  private var nameSection: some View {
    Section {
      TextField("Space name", text: $draft)
        .frame(minHeight: 44)
        .focused($nameFocused)
        .submitLabel(.done)
        .onSubmit { nameFocused = false }
        .accessibilityIdentifier("project-space-create.name")
      if !draft.isEmpty && reviewedName(draft) == nil {
        Text("Enter a valid Space name.")
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("project-space-create.name-error")
      }
      action("Review", id: "review") { showReview() }
        .disabled(reviewedName(draft) == nil || serverLabel == nil)
    } header: {
      Text("Name")
    }
  }

  private func reviewSection(_ name: String) -> some View {
    Section {
      Text("Review Space")
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
        .accessibilityFocused($reviewFocused)
        .accessibilityIdentifier("project-space-create.review-heading")
      VStack(alignment: .leading, spacing: 4) {
        Text("Space name")
        Text(verbatim: name).fixedSize(horizontal: false, vertical: true)
      }
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("project-space-create.review-name")
      action("Create Space", id: "submit") { create(name) }
      action("Edit name", id: "edit") {
        guard canEdit else { return }
        reviewFocused = false
        review = nil
      }
    }
  }

  private var statusSection: some View {
    Section {
      switch state {
      case .checkingPermission:
        progress("Checking permission to create Spaces…")
      case .ready, .creating:
        progress("Creating Space…")
      case .denied:
        status("This account does not have permission to create Spaces.")
      case .awaitingDiscovery(let attemptID):
        status("The server accepted the request. Raiun is waiting to confirm the Space.")
        action("Check again", id: "verify") {
          guard available, !closing, state == .awaitingDiscovery(attemptID) else { return }
          onVerify(attemptID)
        }
      case .unconfirmed(let attemptID):
        status("A previous request may have created a Space. You can look for it in Spaces.")
        action("Review Spaces", id: "review-spaces") {
          guard available, !closing, state == .unconfirmed(attemptID) else { return }
          closing = true
          onClose(.reviewSpaces)
        }
        action("Clear local warning", id: "review-warning") {
          guard available, !closing, state == .unconfirmed(attemptID) else { return }
          reviewWarning = attemptID
        }
      case .anotherWindow:
        status("A Space request is still finishing. Open Create Space again when it finishes.")
      case .warningCleared:
        status("Warning cleared. Open Create Space to start a new request.")
      case .verifying:
        progress("Checking Spaces…")
      case .created:
        status("Space created.")
      case .unavailable:
        status("Space creation is unavailable for this account.")
      case .failed:
        status("Could not create the Space.")
      }
    }
  }

  private var closeTitle: LocalizedStringKey {
    guard available else { return "Close" }
    if state == .created { return "Done" }
    return canEdit || state == .checkingPermission ? "Cancel" : "Close"
  }

  private func action(
    _ title: LocalizedStringKey, id: String, perform: @escaping () -> Void
  ) -> some View {
    Button(action: perform) {
      Text(title)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }
    .accessibilityIdentifier("project-space-create.\(id)")
  }

  private func status(_ message: LocalizedStringKey) -> some View {
    Text(message)
      .fixedSize(horizontal: false, vertical: true)
      .accessibilityIdentifier("project-space-create.status")
  }

  private func progress(_ message: LocalizedStringKey) -> some View {
    ProgressView(message)
      .fixedSize(horizontal: false, vertical: true)
      .accessibilityIdentifier("project-space-create.progress")
  }

  private func showReview() {
    guard canEdit, serverLabel != nil, let name = reviewedName(draft) else { return }
    nameFocused = false
    review = name
    reviewFocused = true
  }

  private func create(_ name: String) {
    guard canEdit, serverLabel != nil, let review, review.utf8.elementsEqual(name.utf8),
      let currentName = reviewedName(draft), currentName.utf8.elementsEqual(name.utf8)
    else { return }
    submitted = true
    nameFocused = false
    reviewFocused = false
    draft = ""
    self.review = nil
    onCreate(name)
  }

  private func close() {
    guard !closing else { return }
    let reason: CloseReason
    if available && state == .created {
      reason = .created
    } else if canEdit || (available && state == .checkingPermission) {
      reason = .cancelled
    } else {
      reason = .closed
    }
    closing = true
    nameFocused = false
    reviewFocused = false
    draft = ""
    review = nil
    onClose(reason)
  }
}
