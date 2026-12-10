import RaiunCore
import SwiftUI

struct AccountInformationView: View {
  let context: AccountSearchContext
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.raiunTheme) private var theme
  @State private var visible = false
  @State private var refreshID = UUID()
  @State private var loaded: Loaded?
  @State private var loadedPhoto: LoadedPhoto?
  @State private var failedRequest: Request?
  @State private var colorRequest: Request?

  private struct Request: Equatable, Identifiable {
    let contextID: UUID
    let scene: AppLockSceneState.ID
    let revision: UUID
    let refreshID: UUID
    var id: UUID { refreshID }
  }

  private struct Loaded {
    let request: Request
    let profile: AccountInformation
  }

  private struct LoadedPhoto {
    let request: Request
    let photo: AccountInformationPhoto
  }

  private var request: Request? {
    guard visible, scenePhase == .active, let sceneID,
      store.accountInformationIsCurrent(context, in: sceneID),
      let revision = store.appLock.ownerSceneRevision(sceneID)
    else { return nil }
    return Request(contextID: context.id, scene: sceneID, revision: revision, refreshID: refreshID)
  }

  private var result: AccountInformation? {
    loaded?.request == request ? loaded?.profile : nil
  }

  private var accent: AccountAccent? { store.accountAccents[context.account.id] }
  private var indicator: Color { (accent ?? .automatic(for: context.account.id)).indicator }

  var body: some View {
    let current = request
    List {
      if current != nil {
        Section { badge }
        if let current {
          AccountInformationPhotoActions(
            context: context, scene: current.scene, revision: current.revision,
            editingAvailable: result != nil, photoAvailable: loadedPhoto?.request == current,
            onChanged: reloadInformation)
        }
        Section { colorEntry }
        Section {
          if let result {
            information(result)
          } else if failedRequest == current {
            Text("Account information could not be loaded.")
          } else {
            ProgressView("Loading account information…")
          }
        }
      } else {
        Text("Account information is unavailable.")
      }
    }
    .privacySensitive()
    .navigationTitle("Account information")
    .navigationBarTitleDisplayMode(.inline)
    .accessibilityIdentifier("screen.account-information")
    .opaqueNavigationBarOnModernIOS()
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        Button("Refresh", systemImage: "arrow.clockwise", action: reloadInformation)
          .disabled(current == nil)
          .accessibilityIdentifier("account-information.refresh")
      }
    }
    .onAppear { visible = true }
    .onDisappear {
      visible = false
      reset()
      colorRequest = nil
    }
    .onChange(of: current) { _, next in
      if loaded?.request != next { loaded = nil }
      if loadedPhoto?.request != next { loadedPhoto = nil }
      if failedRequest != next { failedRequest = nil }
      if colorRequest != next { colorRequest = nil }
    }
    .task(id: current) {
      if let current { await load(current) }
    }
    .sheet(item: $colorRequest) { captured in
      AccountAccentView(account: context.account, choice: accent) { value in
        guard request == captured else { throw CancellationError() }
        try store.setAccountAccent(value, for: context.account)
      }
    }
  }

  private var badge: some View {
    let name = result?.displayName ?? result?.username ?? context.account.displayName
    return VStack(spacing: 10) {
      if let loadedPhoto, loadedPhoto.request == request {
        Image(decorative: loadedPhoto.photo.bitmap, scale: 1)
          .resizable().scaledToFill()
          .frame(width: 74, height: 74)
          .clipShape(Circle())
          .overlay { Circle().strokeBorder(indicator) }
          .accessibilityIdentifier("account-information.photo")
          .accessibilityHidden(true)
      } else {
        Text(verbatim: name.first.map { String($0).uppercased() } ?? "?")
          .font(.title2.weight(.semibold))
          .foregroundStyle(indicator)
          .frame(minWidth: 62, minHeight: 62)
          .padding(6)
          .background(indicator.opacity(0.12), in: Circle())
          .overlay { Circle().strokeBorder(indicator) }
          .accessibilityHidden(true)
      }
      Text(verbatim: name).font(.headline)
        .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 8)
  }

  private var colorEntry: some View {
    Button {
      colorRequest = request
    } label: {
      Label {
        VStack(alignment: .leading, spacing: 4) {
          Text("Account color")
          Text(accent?.label ?? "Automatic").font(.caption).foregroundStyle(theme.mutedText)
          Text("This setting changes the account color on this device.")
            .font(.caption).foregroundStyle(theme.mutedText)
        }
        .fixedSize(horizontal: false, vertical: true)
      } icon: {
        Image(systemName: "circle.fill").foregroundStyle(indicator).accessibilityHidden(true)
      }
    }
    .accessibilityIdentifier("account-information.color")
  }

  @ViewBuilder
  private func information(_ profile: AccountInformation) -> some View {
    row("Username", profile.username)
    if let name = profile.displayName { row("First and last name", name) }
    if let email = profile.email { row("Email", email) }
    if let quota = profile.quota {
      let used = ByteCountFormatter.string(fromByteCount: quota.used, countStyle: .file)
      let total = ByteCountFormatter.string(fromByteCount: quota.total, countStyle: .file)
      row("Personal storage", String(localized: "\(used) used of \(total)"))
    }
    if !profile.groups.isEmpty { row("Group memberships", profile.groups.joined(separator: ", ")) }
  }

  private func row(_ label: LocalizedStringKey, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(label).font(.caption).foregroundStyle(theme.mutedText)
      Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .combine)
  }

  private func load(_ current: Request) async {
    do {
      let profile = try await store.accountInformation(
        context, in: current.scene, revision: current.revision)
      guard !Task.isCancelled, request == current else { return }
      loaded = Loaded(request: current, profile: profile)
      do {
        let photo = try await store.accountInformationPhoto(
          context, in: current.scene, revision: current.revision)
        guard !Task.isCancelled, request == current else { return }
        if let photo { loadedPhoto = LoadedPhoto(request: current, photo: photo) }
      } catch {
        // The avatar is optional; account details and the monogram remain usable.
        guard !Task.isCancelled, request == current else { return }
      }
    } catch is CancellationError {
      return
    } catch {
      guard !Task.isCancelled, request == current else { return }
      failedRequest = current
    }
  }

  private func reset() {
    loadedPhoto = nil
    loaded = nil
    failedRequest = nil
  }

  private func reloadInformation() {
    reset()
    refreshID = UUID()
  }
}
