import Foundation
import RaiunCore
import SwiftUI

struct RelocateItemView: View {
  @Environment(\.raiunTheme) private var theme
  let target: RelocationTarget
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @State private var destinationSpace: CloudSpace?
  @State private var trail: [DestinationFolder]
  @State private var folders: [CloudItem] = []
  @State private var name: String
  @State private var browsing = false
  @State private var saving = false
  @State private var confirming = false
  @State private var errorMessage: String?
  @State private var browseError: String?
  @State private var operation: Task<Void, Never>?
  @State private var requestID = UUID()
  @FocusState private var nameFocused: Bool

  private struct DestinationFolder {
    let name: String
    let url: URL
  }

  init(target: RelocationTarget) {
    self.target = target
    _name = State(initialValue: target.item.name)
    _destinationSpace = State(initialValue: target.space)
    _trail = State(initialValue: [
      DestinationFolder(name: target.space.name, url: target.space.davRoot)
    ])
  }

  private var contextAvailable: Bool { store.relocationContextIsCurrent(target) }
  private var destinationFolder: URL? { trail.last?.url }
  private var busy: Bool { browsing || saving }

  private var validationMessage: String? {
    guard contextAvailable else { return RelocationError.unavailable.localizedDescription }
    guard let destinationSpace, let destinationFolder else {
      return "Choose a destination Space and folder."
    }
    do {
      _ = try store.relocationDestination(
        for: target, space: destinationSpace, folder: destinationFolder, name: name)
      return nil
    } catch { return presentationMessage(error) }
  }

  private var canSubmit: Bool {
    !busy && !store.loading && !store.isUITest && validationMessage == nil && browseError == nil
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          Text(target.item.name)
          LabeledContent("Account") {
            Text(target.account.displayName).foregroundStyle(theme.mutedText)
          }
          LabeledContent("Server") {
            Text(target.account.server.host ?? target.account.server.absoluteString)
              .foregroundStyle(theme.mutedText)
          }
          Text("From \(target.space.name) / \(sourceFolderName)")
            .font(.caption).foregroundStyle(theme.mutedText)
        } header: {
          Text("Source").foregroundStyle(theme.mutedText)
        }
        Section {
          if let destinationSpace {
            LabeledContent("Space") {
              Text(destinationSpace.name).foregroundStyle(theme.mutedText)
            }
            LabeledContent("Folder") {
              Text(destinationPath).foregroundStyle(theme.mutedText)
            }
            .accessibilityIdentifier("relocation.destination")
            Button("Choose another Space") {
              self.destinationSpace = nil
              trail = []
              folders = []
              browseError = nil
              errorMessage = nil
            }
            .disabled(busy || !contextAvailable)
          } else {
            ForEach(availableSpaces) { space in
              Button(space.name, systemImage: "square.stack.3d.up") {
                browse(
                  space: space, trail: [DestinationFolder(name: space.name, url: space.davRoot)])
              }
              .disabled(busy || !contextAvailable)
            }
            if availableSpaces.isEmpty { Text("No ordinary Spaces are available.") }
          }
        } header: {
          Text("Destination").foregroundStyle(theme.mutedText)
        }
        Section {
          TextField("File or folder name", text: $name)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .focused($nameFocused).submitLabel(.done)
            .onSubmit { nameFocused = false }
            .disabled(busy || !contextAvailable)
            .accessibilityIdentifier("relocation.name")
        } header: {
          Text("Name at destination").foregroundStyle(theme.mutedText)
        }
        if destinationSpace != nil {
          Section {
            if trail.count > 1 {
              Button("Up one folder", systemImage: "arrow.up") {
                guard let destinationSpace else { return }
                browse(space: destinationSpace, trail: Array(trail.dropLast()))
              }
              .disabled(busy || !contextAvailable)
            }
            ForEach(folders) { folder in
              Button {
                guard let destinationSpace else { return }
                browse(
                  space: destinationSpace,
                  trail: trail + [DestinationFolder(name: folder.name, url: folder.url)])
              } label: {
                Label(folder.name, systemImage: "folder")
              }
              .disabled(busy || !contextAvailable)
            }
            if folders.isEmpty && !browsing && browseError == nil {
              Text("No ordinary child folders. You can use this folder.")
                .foregroundStyle(theme.mutedText)
            }
          } header: {
            Text("Browse folders").foregroundStyle(theme.mutedText)
          }
        }
        if browsing { Section { ProgressView("Loading folders…") } }
        if saving { Section { ProgressView("\(target.operation.title) in progress…") } }
        if let browseError {
          Section {
            Label(browseError, systemImage: "exclamationmark.triangle")
            Button("Retry loading folders") {
              guard let destinationSpace else { return }
              browse(space: destinationSpace, trail: trail)
            }
            .disabled(busy || !contextAvailable)
          }
        }
        if let message = errorMessage ?? validationMessage {
          Section { Label(message, systemImage: "exclamationmark.triangle") }
        }
        Section {
          Text("Raiun checks the destination folder before sending the request.")
          Text(
            "If the operation is interrupted after confirmation, check both folders before trying again."
          )
          .font(.caption).foregroundStyle(theme.mutedText)
        }
      }
      .scrollDismissesKeyboard(.interactively)
      .navigationTitle(target.operation.title)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", role: .cancel) {
            operation?.cancel()
            dismiss()
          }
          .accessibilityIdentifier("relocation.cancel")
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(target.operation.title) {
            nameFocused = false
            confirming = true
          }
          .disabled(!canSubmit)
          .accessibilityIdentifier("relocation.submit")
        }
        ToolbarItemGroup(placement: .keyboard) {
          Spacer()
          Button("Done") { nameFocused = false }
        }
      }
      .confirmationDialog("\(target.operation.title) this item?", isPresented: $confirming) {
        Button(target.operation.title) { submit() }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text(
          """
          \(target.item.name) → \(destinationSpace?.name ?? "") / \(destinationPath) / \(name)
          Account: \(target.account.displayName)
          """)
      }
      .interactiveDismissDisabled(saving)
      .task { browse(space: target.space, trail: trail) }
      .onChange(of: name) { _, _ in errorMessage = nil }
      .onChange(of: contextAvailable) { _, available in
        if !available {
          operation?.cancel()
          browsing = false
          errorMessage = RelocationError.unavailable.localizedDescription
        }
      }
      .onDisappear { operation?.cancel() }
    }
  }

  private var availableSpaces: [CloudSpace] {
    (try? store.relocationSpaces(for: target)) ?? []
  }

  private var sourceFolderName: String {
    let parts = (target.folder ?? target.space.davRoot).pathComponents
      .dropFirst(target.space.davRoot.pathComponents.count)
    return parts.isEmpty ? "Space root" : parts.joined(separator: "/")
  }

  private var destinationPath: String {
    trail.count < 2 ? "Space root" : trail.dropFirst().map(\.name).joined(separator: "/")
  }

  private func browse(space: CloudSpace, trail nextTrail: [DestinationFolder]) {
    guard !busy, contextAvailable, let folder = nextTrail.last?.url else { return }
    operation?.cancel()
    let request = UUID()
    requestID = request
    destinationSpace = space
    trail = nextTrail
    folders = []
    browsing = true
    browseError = nil
    errorMessage = nil
    operation = Task {
      defer { if requestID == request { browsing = false } }
      do {
        let result = try await store.relocationFolders(for: target, space: space, folder: folder)
        try Task.checkCancellation()
        guard requestID == request, contextAvailable else { return }
        folders = result
      } catch is CancellationError {
        if !Task.isCancelled { browseError = RelocationError.unavailable.localizedDescription }
      } catch {
        if requestID == request, contextAvailable { browseError = presentationMessage(error) }
      }
    }
  }

  private func submit() {
    guard canSubmit, let destinationSpace, let destinationFolder else { return }
    let requestedName = name
    saving = true
    errorMessage = nil
    operation = Task {
      defer { saving = false }
      do {
        try await store.relocate(
          target, to: destinationSpace, folder: destinationFolder, name: requestedName)
        try Task.checkCancellation()
        dismiss()
      } catch is CancellationError {
        if !Task.isCancelled { errorMessage = RelocationError.unavailable.localizedDescription }
      } catch { errorMessage = presentationMessage(error) }
    }
  }

  private func presentationMessage(_ error: Error) -> String {
    if let cloud = error as? CloudError { return cloud.localizedDescription }
    if let placement = error as? OrdinaryPlacementError { return placement.localizedDescription }
    if let relocation = error as? RelocationError { return relocation.localizedDescription }
    if let session = error as? OAuthSessionError { return session.localizedDescription }
    return "The operation could not finish. Check your connection, sign-in and server permissions."
  }
}
