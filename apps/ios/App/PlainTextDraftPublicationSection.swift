import Foundation
import RaiunCore
import SwiftUI

@MainActor
struct PlainTextDraftPublicationSection: View {
  let session: NewTextDraftSession
  let revision: UUID
  let current: Bool
  let dirty: Bool
  let dismissKeyboard: () -> Void
  @Binding var publishing: Bool

  @EnvironmentObject private var store: AppStore
  @State private var review: DraftUploadReview?
  @State private var confirmUpload = false
  @State private var operation: Task<Void, Never>?
  @State private var operationID: UUID?
  @State private var checking = false
  @State private var marker: NewNotePublicationMarker?
  @State private var canStart = false
  @State private var requiresDestinationCheck = false
  @State private var status: LocalizedStringKey?

  private var admitted: Bool { current && store.isLocalTextDraftSessionCurrent(session) }

  var body: some View {
    Section {
      if let operation {
        Button(checking ? "Cancel" : "Stop upload", role: .cancel) { operation.cancel() }
          .accessibilityIdentifier("text-draft.stop-upload")
      } else if store.draftUploadDestination(session) == nil {
        Text("Open the original folder in Files before uploading this draft.")
      } else if let marker {
        Button("Check upload destination") { recheck(marker) }
          .accessibilityIdentifier("text-draft.check-upload")
      } else if canStart {
        Button("Upload saved draft", action: prepareReview)
          .disabled(dirty)
          .accessibilityIdentifier("text-draft.review-upload")
      }
      if let status {
        Text(status).accessibilityIdentifier("text-draft.upload-status")
      }
    }
    .alert("Upload file?", isPresented: $confirmUpload, presenting: review) { reviewed in
      Button("Upload") { upload(reviewed) }
      Button("Cancel", role: .cancel) { review = nil }
    } message: { reviewed in
      Text(
        "Upload \(reviewed.filename) to \(reviewed.destination.folderName) in \(reviewed.destination.space.name)?"
      )
    }
    .onChange(of: revision, initial: true) { _, _ in
      if operation == nil { readPublication() }
    }
    .onChange(of: current) { _, isCurrent in
      if !isCurrent { retire() }
    }
    .onDisappear { retire() }
  }

  private func readPublication() {
    guard admitted else { return }
    canStart = false
    do {
      marker = try store.draftPublication(session)
      canStart = marker == nil && !requiresDestinationCheck
    } catch {
      status = "The draft or destination changed. Reopen the draft to check it again."
    }
  }

  private func prepareReview() {
    guard admitted, canStart, operation == nil, marker == nil, !dirty else { return }
    dismissKeyboard()
    do {
      review = try store.reviewDraftUpload(session, revision: revision)
      status = nil
      confirmUpload = true
    } catch {
      readPublication()
      status = "The draft or destination changed. Reopen the draft to check it again."
    }
  }

  private func upload(_ reviewed: DraftUploadReview) {
    guard admitted, canStart, marker == nil, !dirty, review?.id == reviewed.id else { return }
    review = nil
    run(checking: false) {
      let outcome = try await store.uploadDraft(reviewed, session: session)
      switch outcome {
      case .uploaded: return ("Draft uploaded.", false)
      case .occupied: return ("A file with this name already exists in the destination.", false)
      case .notSent:
        return ("Upload stopped before sending. The draft is saved on this device.", false)
      case .unknown: return ("Check the destination before trying this upload again.", true)
      }
    }
  }

  private func recheck(_ candidate: NewNotePublicationMarker) {
    guard admitted, marker?.attemptID == candidate.attemptID else { return }
    run(checking: true) {
      let occupied = try await store.reconcileDraftPublication(candidate, session: session)
      return (
        occupied
          ? "A file with this name already exists in the destination." : "Destination checked.",
        false
      )
    }
  }

  private func run(
    checking: Bool,
    _ action: @escaping @MainActor () async throws -> (LocalizedStringKey, Bool)
  ) {
    guard admitted, operation == nil else { return }
    let id = UUID()
    operationID = id
    publishing = true
    self.checking = checking
    status = nil
    operation = Task {
      let result: (message: LocalizedStringKey, requiresCheck: Bool)
      do {
        result = try await action()
      } catch {
        let message: LocalizedStringKey =
          checking
          ? "The previous upload could not be checked. Try checking the destination again."
          : "The draft or destination changed. Reopen the draft to check it again."
        result = (message, requiresDestinationCheck)
      }
      guard operationID == id else { return }
      operationID = nil
      operation = nil
      publishing = false
      self.checking = false
      guard admitted else { return }
      status = result.message
      requiresDestinationCheck = result.requiresCheck
      readPublication()
    }
  }

  private func retire() {
    operationID = nil
    operation?.cancel()
    operation = nil
    publishing = false
    confirmUpload = false
    review = nil
    checking = false
    marker = nil
    canStart = false
    requiresDestinationCheck = false
    status = nil
  }
}
