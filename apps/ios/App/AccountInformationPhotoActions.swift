import PhotosUI
import RaiunCore
import SwiftUI

struct AccountInformationPhotoActions: View {
  let context: AccountSearchContext
  let scene: AppLockSceneState.ID
  let revision: UUID
  let editingAvailable: Bool
  let photoAvailable: Bool
  let onChanged: @MainActor () -> Void

  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @State private var selection: PhotosPickerItem?
  @State private var pending: AccountInformationPhotoImport?
  @State private var confirmingRemoval = false
  @State private var mutation: Task<Void, Never>?
  @State private var attempt: UUID?
  @State private var notice: Notice?

  private enum Notice {
    case importFailed, uploadFailed, removalFailed, uncertain

    var text: LocalizedStringKey {
      switch self {
      case .importFailed: "Choose a JPEG or PNG photo up to 10 MB."
      case .uploadFailed: "The profile photo could not be uploaded."
      case .removalFailed: "The profile photo could not be removed."
      case .uncertain:
        "The server may have changed your profile photo. Check it before trying again."
      }
    }
  }

  private var current: Bool {
    scenePhase == .active && store.accountInformationIsCurrent(context, in: scene)
      && store.appLock.ownerSceneRevision(scene) == revision
  }

  var body: some View {
    Section {
      choosePhoto
      if photoAvailable { removePhoto }
      if current, let pending { uploadReview(pending) }
      if current, selection != nil || mutation != nil {
        ProgressView(selection != nil ? "Preparing photo…" : "Updating profile photo…")
      }
      if current, let notice {
        Text(notice.text)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("account-information.photo.notice")
      }
    }
    .task(id: selection) {
      if let selection { await prepare(selection) }
    }
    .confirmationDialog(
      "Remove profile photo?", isPresented: $confirmingRemoval, titleVisibility: .visible
    ) {
      Button("Remove photo", role: .destructive) {
        guard photoAvailable else { return }
        submit(.remove)
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("This removes the photo from your server account.")
    }
    .onChange(of: current) { _, active in if !active { withdraw() } }
    .onDisappear { withdraw() }
  }

  private var choosePhoto: some View {
    PhotosPicker(selection: $selection, matching: .images, preferredItemEncoding: .compatible) {
      Label(photoAvailable ? "Replace profile photo" : "Choose profile photo", systemImage: "photo")
    }
    .disabled(!current || !editingAvailable || selection != nil || mutation != nil)
    .accessibilityIdentifier("account-information.photo.choose")
  }

  private var removePhoto: some View {
    Button("Remove photo", systemImage: "trash", role: .destructive) {
      guard current, editingAvailable, selection == nil, mutation == nil else { return }
      pending = nil
      confirmingRemoval = true
    }
    .disabled(!current || !editingAvailable || selection != nil || mutation != nil)
    .accessibilityIdentifier("account-information.photo.remove")
  }

  private func uploadReview(_ photo: AccountInformationPhotoImport) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      if let image = UIImage(data: photo.jpeg) {
        Image(uiImage: image).resizable().scaledToFill()
          .frame(width: 72, height: 72).clipShape(Circle()).accessibilityHidden(true)
      }
      Text("Upload this photo to your server account?").fixedSize(horizontal: false, vertical: true)
      Button("Upload photo", systemImage: "arrow.up.circle") { submit(.replace(photo.jpeg)) }
        .buttonStyle(.borderless)
        .frame(minHeight: 44)
        .disabled(!editingAvailable || selection != nil || mutation != nil)
        .accessibilityIdentifier("account-information.photo.upload")
      Button("Cancel", role: .cancel) { pending = nil }
        .buttonStyle(.borderless)
        .frame(minHeight: 44)
    }
  }

  private func prepare(_ item: PhotosPickerItem) async {
    guard current, editingAvailable, !Task.isCancelled, selection == item else { return }
    pending = nil
    notice = nil
    do {
      let photo = try await item.loadTransferable(type: AccountInformationPhotoImport.self)
      guard current, !Task.isCancelled, selection == item else { return }
      pending = photo
      if photo == nil { notice = .importFailed }
    } catch is CancellationError {
      if current, !Task.isCancelled, selection == item { selection = nil }
      return
    } catch {
      guard current, !Task.isCancelled, selection == item else { return }
      notice = .importFailed
    }
    selection = nil
  }

  private func submit(_ change: AccountInformationPhotoChange) {
    guard current, editingAvailable, selection == nil, mutation == nil else { return }
    let id = UUID()
    attempt = id
    pending = nil
    notice = nil
    mutation = Task { @MainActor in
      defer {
        if attempt == id {
          attempt = nil
          mutation = nil
        }
      }
      do {
        try await store.changeAccountInformationPhoto(
          change, context: context, in: scene, revision: revision)
        guard current, !Task.isCancelled, attempt == id else { return }
        onChanged()
      } catch is CancellationError {
        return
      } catch {
        guard current, !Task.isCancelled, attempt == id else { return }
        if (error as? PhotoMutationError) == .uncertainOutcome {
          notice = .uncertain
          onChanged()
        } else {
          switch change {
          case .replace: notice = .uploadFailed
          case .remove: notice = .removalFailed
          }
        }
      }
    }
  }

  private func withdraw() {
    attempt = nil
    mutation?.cancel()
    mutation = nil
    selection = nil
    pending = nil
    confirmingRemoval = false
    notice = nil
  }
}
