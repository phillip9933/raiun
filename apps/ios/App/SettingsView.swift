import AVFoundation
import Photos
import SwiftUI
import UIKit

struct SettingsView: View {
  @Environment(\.raiunTheme) private var theme
  @EnvironmentObject private var store: AppStore
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.appLockSettingsActions) private var appLockSettingsActions
  @AppStorage("appearance") private var appearance = "system"
  @State private var addAccount = false
  @State private var pendingRemoval: SavedAccount?
  @State private var editingAccent: SavedAccount?
  @Environment(\.raiunSceneID) private var sceneID
  @State private var photoAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite)
  @State private var requestingPhotoAccess = false
  @State private var cameraBackupScope: ScanDestinationScope?
  @State private var backupAccount: AccountSearchContext?
  @State private var accountInformation: AccountSearchContext?
  @State private var serverConnection: AccountSearchContext?
  var body: some View {
    accountPresentations
      .confirmationDialog("Remove account from this device?", isPresented: showsRemoval) {
        Button("Remove account", role: .destructive) { removePendingAccount() }
      } message: {
        Text("Server files are not deleted. You will need to sign in again to reconnect.")
      }
  }

  private var settingsForm: some View {
    Form {
      Section {
        settingsLink(
          "Appearance", detail: "Theme, language and file list", icon: "paintpalette",
          identifier: "settings.appearance-link"
        ) {
          SettingsAppearanceView(appearance: $appearance)
        }
        settingsLink(
          "Opening files", detail: "Preview or ask before sharing", icon: "folder",
          identifier: "settings.opening-files-link"
        ) {
          FileOpeningSettingsView()
        }
      } header: {
        sectionHeading("Personalization")
      }
      if let appLockSettingsActions, !store.isUITest {
        AppLockSettingsSection(access: store.appLock, actions: appLockSettingsActions)
      }
      Section {
        settingsLink(
          "Permissions", detail: "Camera and photo library access", icon: "hand.raised",
          identifier: "settings.permissions-link"
        ) {
          SettingsPermissionsView()
        }
      }
      Section {
        if !store.isUITest {
          Button("Folder backups", systemImage: "externaldrive") {
            backupAccount = store.searchContext()
          }
          .disabled(store.loading || store.recoveryRequired)
          .raiunSettingsRowSurface()
          Button {
            guard !requestingPhotoAccess else { return }
            if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
              // Permission can change the scene revision. Require a new tap afterwards;
              // never present a chooser from a pre-permission account or scene admission.
              requestingPhotoAccess = true
              Task { @MainActor in
                photoAccess = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                requestingPhotoAccess = false
              }
              return
            }
            guard let sceneID else { return }
            cameraBackupScope = try? store.cameraBackupDestinationScope(scene: sceneID)
          } label: {
            if photoAccess == .notDetermined {
              entry("Camera backup", detail: "Allow Photos access", icon: "photo.on.rectangle")
            } else {
              Label("Camera backup", systemImage: "photo.on.rectangle")
            }
          }
          .disabled(
            requestingPhotoAccess || store.loading || store.recoveryRequired || sceneID == nil
              || store.selectedAccount == nil
          )
          .accessibilityIdentifier("settings.camera-backup")
          .raiunSettingsRowSurface()
        }
        settingsLink(
          "Temporary local files", detail: "View local cleanup status",
          icon: "clock.arrow.circlepath",
          identifier: "settings.temporary-files-link"
        ) {
          TemporaryFilesSettingsView(previews: store.onlinePreview)
        }
      } header: {
        sectionHeading("Data")
      }
      accountsSection
      SettingsAboutSection()
    }
    .scrollContentBackground(.hidden)
    .background { RaiunMenuBackground() }
    .modifier(SettingsFormBottomScrollEffect(largeText: dynamicTypeSize.isAccessibilitySize))
    .settingsFullProbeGeometry(enabled: store.recordsSyntheticSettingsGeometry)
    .navigationTitle("Settings")
    .navigationBarTitleDisplayMode(horizontalSizeClass == .regular ? .automatic : .inline)
    .accessibilityIdentifier("screen.settings")
    .opaqueNavigationBarOnModernIOS()
  }

  private func sectionHeading(_ title: LocalizedStringKey) -> some View {
    Text(title)
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(Color.primary)
      .fixedSize(horizontal: false, vertical: true)
      .textCase(nil)
  }

  private var accountsSection: some View {
    let information: @MainActor () -> Void = { openAccountInformation() }
    let connection: @MainActor () -> Void = { openServerConnection() }
    let hasAccount = store.selectedAccount != nil
    return SettingsAccountsSection(
      accounts: store.accounts, accentOverrides: store.accountAccents,
      isSampleAccount: store.isUITest,
      onEditAccent: { editingAccent = $0 },
      onRemove: { pendingRemoval = $0 }, onAdd: { addAccount = true },
      onAccountInformation: hasAccount ? information : nil,
      onServerConnection: hasAccount ? connection : nil)
  }

  private var accountPresentations: some View {
    settingsForm
      .fullScreenCover(isPresented: $addAccount) { LoginView(showsCancel: true) }
      .sheet(item: $editingAccent) { account in
        AccountAccentView(account: account, choice: store.accountAccents[account.id]) { accent in
          try store.setAccountAccent(accent, for: account)
        }
      }
      .sheet(item: $cameraBackupScope) { scope in
        CameraBackupSettingsFlow(scope: scope)
      }
      .sheet(item: $backupAccount) { session in
        FolderBackupProfilesView(session: session, runs: store.folderBackupRuns)
      }
      .sheet(item: $accountInformation) { context in
        NavigationStack {
          AccountInformationView(context: context)
            .toolbar {
              ToolbarItem(placement: .cancellationAction) {
                Button("Close") { accountInformation = nil }
              }
            }
        }
      }
      .sheet(item: $serverConnection) { context in
        NavigationStack {
          ServerConnectionSettingsView(context: context)
            .toolbar {
              ToolbarItem(placement: .cancellationAction) {
                Button("Close") { serverConnection = nil }
              }
            }
        }
      }
  }

  private var showsRemoval: Binding<Bool> {
    Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })
  }

  private func removePendingAccount() {
    guard let account = pendingRemoval else { return }
    pendingRemoval = nil
    Task { await store.removeAccount(account) }
  }

  private func openAccountInformation() {
    accountInformation = store.searchContext()
  }

  private func openServerConnection() {
    serverConnection = store.searchContext()
  }

  private func settingsLink<Destination: View>(
    _ title: LocalizedStringKey, detail: LocalizedStringKey, icon: String, identifier: String,
    @ViewBuilder destination: @escaping () -> Destination
  ) -> some View {
    NavigationLink {
      destination()
    } label: {
      #if compiler(>=6.2)
        HStack(spacing: 12) {
          entry(title, detail: detail, icon: icon)
          Spacer(minLength: 0)
          Image(systemName: "chevron.forward")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(theme.mutedText)
            .accessibilityHidden(true)
        }
      #else
        entry(title, detail: detail, icon: icon)
      #endif
    }
    #if compiler(>=6.2)
      .navigationLinkIndicatorVisibility(.hidden)
    #endif
    .accessibilityIdentifier(identifier)
    .raiunSettingsRowSurface()
  }

  private func entry(
    _ title: LocalizedStringKey, detail: LocalizedStringKey, icon: String
  ) -> some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: icon).frame(width: 24).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(title)
        Text(detail).font(.caption).foregroundStyle(theme.mutedText)
      }
      .fixedSize(horizontal: false, vertical: true)
    }
  }

}

private struct SettingsPermissionsView: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.scenePhase) private var scenePhase
  @State private var camera: AVAuthorizationStatus = .notDetermined
  @State private var photos: PHAuthorizationStatus = .notDetermined

  var body: some View {
    Form {
      Section {
        LabeledContent("Camera") { status(cameraStatus) }
          .accessibilityIdentifier("settings.permissions.camera")
          .raiunSettingsRowSurface()
        LabeledContent("Photo library") { status(photosStatus) }
          .accessibilityIdentifier("settings.permissions.photos")
          .raiunSettingsRowSurface()
      } footer: {
        Text(
          "Scanning uses the camera. Camera backup uses the photo library. You can pick a background without giving Raiun photo library access."
        )
        .foregroundStyle(theme.mutedText)
      }
      Section {
        if let settings = URL(string: UIApplication.openSettingsURLString) {
          Link("Open iOS Settings", destination: settings)
            .accessibilityIdentifier("settings.permissions.open-system")
            .raiunSettingsRowSurface()
        }
      }
    }
    .scrollContentBackground(.hidden)
    .background { RaiunSettingsBackground() }
    .navigationTitle("Permissions")
    .navigationBarTitleDisplayMode(horizontalSizeClass == .regular ? .automatic : .inline)
    .opaqueNavigationBarOnModernIOS()
    .onChange(of: scenePhase, initial: true) { _, phase in
      guard phase == .active else { return }
      camera = AVCaptureDevice.authorizationStatus(for: .video)
      photos = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }
  }

  private func status(_ label: LocalizedStringKey) -> some View {
    Text(label)
      .font(.body)
      .foregroundStyle(theme.mutedText)
      .fixedSize(horizontal: false, vertical: true)
  }

  private var cameraStatus: LocalizedStringKey {
    switch camera {
    case .notDetermined: "Not requested"
    case .restricted: "Restricted"
    case .denied: "Denied"
    case .authorized: "Allowed"
    @unknown default: "Status unavailable"
    }
  }

  private var photosStatus: LocalizedStringKey {
    switch photos {
    case .notDetermined: "Not requested"
    case .restricted: "Restricted"
    case .denied: "Denied"
    case .authorized: "Allowed"
    case .limited: "Limited selection"
    @unknown default: "Status unavailable"
    }
  }
}

private struct SettingsFormBottomScrollEffect: ViewModifier {
  let largeText: Bool

  @ViewBuilder
  func body(content: Content) -> some View {
    #if compiler(>=6.2)
      if #available(iOS 26, *), largeText {
        content.scrollEdgeEffectHidden(true, for: .bottom)
      } else {
        content
      }
    #else
      content
    #endif
  }
}
