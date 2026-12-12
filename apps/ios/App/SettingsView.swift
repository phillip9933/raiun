import AVFoundation
import Photos
import SwiftUI
import UIKit

#if DEBUG
  extension EnvironmentValues {
    @Entry var syntheticCoverCount: Int? = nil
  }
#endif

struct SettingsView: View {
  #if DEBUG
    @Environment(\.syntheticCoverCount) private var syntheticCoverCount
  #endif
  private let accountsOnly: Bool
  private let backupsOnly: Bool
  @Environment(\.raiunTheme) private var theme
  @EnvironmentObject private var store: AppStore
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.appLockSettingsActions) private var appLockSettingsActions
  @Environment(\.scenePhase) private var scenePhase
  @AppStorage("appearance") private var appearance = "system"
  @State private var addAccount = false
  @State private var pendingRemoval: SavedAccount?
  @State private var editingAccent: SavedAccount?
  @Environment(\.raiunSceneID) private var sceneID
  @State private var photoAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite)
  @State private var requestingPhotoAccess = false
  @State private var cameraBackupScope: ScanDestinationScope?
  @State private var backupAccount: AccountSearchContext?
  @State private var accountDetail: AccountDetail?
  #if RAIUN_VAULT_LINKED
    @State private var encryptedSpaces: EncryptedSpaceBrowser.Presentation?
  #endif

  private struct AccountDetail: Identifiable {
    enum Page { case information, connection }
    let page: Page
    let context: AccountSearchContext
    var id: UUID { context.id }
  }

  init(accountsOnly: Bool = false, backupsOnly: Bool = false) {
    self.accountsOnly = accountsOnly
    self.backupsOnly = backupsOnly
  }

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
      if accountsOnly {
        accountsSection
      } else {
        settingsSections
      }
    }
    .scrollContentBackground(.hidden)
    .background { RaiunMenuBackground() }
    .modifier(SettingsFormBottomScrollEffect(largeText: dynamicTypeSize.isAccessibilitySize))
    .settingsFullProbeGeometry(enabled: store.recordsSyntheticSettingsGeometry)
    .navigationTitle(accountsOnly ? LocalizedStringKey("Accounts") : "Settings")
    .navigationBarTitleDisplayMode(horizontalSizeClass == .regular ? .automatic : .inline)
    .accessibilityIdentifier(accountsOnly ? "screen.accounts" : "screen.settings")
    .opaqueNavigationBarOnModernIOS()
  }

  @ViewBuilder private var settingsSections: some View {
    Section {
      settingsLink(
        "Appearance", detail: "Theme, language and file list", icon: "paintpalette",
        identifier: "settings.appearance-link"
      ) {
        SettingsAppearanceView(appearance: $appearance)
      }
      #if DEBUG
        .accessibilityValue(
          Text(verbatim: String(syntheticCoverCount ?? 0)), isEnabled: syntheticCoverCount != nil)
      #endif
      settingsLink(
        "Opening files", detail: "Preview or ask before sharing", icon: "folder",
        identifier: "settings.opening-files-link"
      ) {
        FileOpeningSettingsView()
      }
    } header: {
      sectionHeading("Personalization")
    }
    Section {
      if let appLockSettingsActions, !store.isUITest {
        AppLockSettingsSection(access: store.appLock, actions: appLockSettingsActions)
      }
      #if RAIUN_VAULT_LINKED
        if !store.isUITest {
          Button(action: openEncryptedSpaces) {
            #if compiler(>=6.2)
              HStack(spacing: 12) {
                entry(
                  "Encrypted Spaces", detail: "Browse encrypted Spaces and manage biometric unlock",
                  icon: "lock")
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                  .font(.footnote.weight(.semibold))
                  .foregroundStyle(theme.mutedText)
                  .accessibilityHidden(true)
              }
            #else
              entry(
                "Encrypted Spaces", detail: "Browse encrypted Spaces and manage biometric unlock",
                icon: "lock")
            #endif
          }
          .disabled(!canOpenEncryptedSpaces)
          .accessibilityIdentifier("settings.encrypted-spaces")
          .raiunSettingsRowSurface()
          settingsLink(
            "Encrypted preferences", detail: "Manage saved vault biometric unlocks",
            icon: "touchid", identifier: "settings.encrypted-preferences"
          ) {
            VaultBiometricResetSettings()
          }
        }
      #endif
      settingsLink(
        "Permissions", detail: "Camera and photo library access", icon: "hand.raised",
        identifier: "settings.permissions-link"
      ) {
        SettingsPermissionsView()
      }
    } header: {
      sectionHeading("Security")
        .accessibilityIdentifier("settings.security.heading")
    } footer: {
      if appLockSettingsActions != nil && !store.isUITest {
        Text("Use Face ID, Touch ID, or your device passcode to open Raiun after it locks.")
      }
    }
    Section {
      if showsBackupHub {
        settingsLink(
          "Folder & camera backup", detail: "Set up and manage backups", icon: "externaldrive",
          identifier: "settings.backups"
        ) {
          backupHub
        }
        .disabled(store.loading || store.recoveryRequired)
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

  private func sectionHeading(_ title: LocalizedStringKey) -> some View {
    Text(title)
      .font(.subheadline.weight(.semibold))
      .foregroundStyle(Color.primary)
      .fixedSize(horizontal: false, vertical: true)
      .textCase(nil)
  }

  private var accountsSection: some View {
    let information: @MainActor () -> Void = { openAccountDetail(.information) }
    let connection: @MainActor () -> Void = { openAccountDetail(.connection) }
    let switchAccount: @MainActor (SavedAccount) -> Void = { selectAccount($0) }
    let hasAccount = store.selectedAccount != nil
    return SettingsAccountsSection(
      accounts: store.accounts, accentOverrides: store.accountAccents,
      isSampleAccount: store.isUITest,
      onEditAccent: { editingAccent = $0 },
      onRemove: { pendingRemoval = $0 }, onAdd: { addAccount = true },
      onAccountInformation: hasAccount ? information : nil,
      onServerConnection: hasAccount ? connection : nil,
      selectedAccount: accountsOnly ? store.selectedAccount : nil,
      onSelectAccount: accountsOnly ? switchAccount : nil, showsHeading: !accountsOnly)
  }

  private func selectAccount(_ account: SavedAccount) {
    guard !store.isUITest, scenePhase == .active, let sceneID,
      let revision = store.appLock.ownerSceneRevision(sceneID),
      let admission = try? store.appLock.captureAdmission(),
      account != store.selectedAccount
    else { return }
    let previous = store.selectedAccount
    Task {
      guard store.appLock.accepts(admission), store.appLock.ownerSceneRevision(sceneID) == revision,
        store.selectedAccount == previous
      else { return }
      await store.selectAccount(account)
    }
  }

  private var accountPresentations: some View {
    accountDetailNavigation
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
      #if RAIUN_VAULT_LINKED
        .sheet(item: $encryptedSpaces) {
          EncryptedSpaceBrowserView(model: store.encryptedSpaceBrowser, presentation: $0)
        }
      #endif
  }

  private var backupHub: some View {
    BackupSettingsHub(
      photoAccessNeedsPermission: photoAccess == .notDetermined,
      folderEnabled: !store.isUITest && !store.loading && !store.recoveryRequired,
      cameraEnabled: !store.isUITest && !requestingPhotoAccess && !store.loading
        && !store.recoveryRequired && sceneID != nil && store.selectedAccount != nil,
      onFolderBackups: {
        if !store.isUITest { backupAccount = store.searchContext() }
      },
      onCameraBackup: openCameraBackup)
  }

  @ViewBuilder private var accountDetailNavigation: some View {
    if backupsOnly && showsBackupHub {
      backupHub
    } else if horizontalSizeClass == .compact {
      settingsForm.navigationDestination(isPresented: showsAccountDetail) {
        if let accountDetail { accountDetailView(accountDetail) }
      }
    } else {
      settingsForm.sheet(item: $accountDetail) { detail in
        NavigationStack {
          accountDetailView(detail).toolbar {
            ToolbarItem(placement: .cancellationAction) {
              Button("Close") { accountDetail = nil }
            }
          }
        }
      }
    }
  }

  @ViewBuilder private func accountDetailView(_ detail: AccountDetail) -> some View {
    switch detail.page {
    case .information: AccountInformationView(context: detail.context)
    case .connection: ServerConnectionSettingsView(context: detail.context)
    }
  }

  private var showsAccountDetail: Binding<Bool> {
    Binding(get: { accountDetail != nil }, set: { if !$0 { accountDetail = nil } })
  }

  private var showsRemoval: Binding<Bool> {
    Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })
  }

  private func removePendingAccount() {
    guard let account = pendingRemoval else { return }
    pendingRemoval = nil
    Task { await store.removeAccount(account) }
  }

  private func openAccountDetail(_ page: AccountDetail.Page) {
    guard scenePhase == .active, let sceneID,
      store.appLock.ownerSceneRevision(sceneID) != nil, let context = store.searchContext()
    else { return }
    accountDetail = AccountDetail(page: page, context: context)
  }

  private func openCameraBackup() {
    guard !store.isUITest, !requestingPhotoAccess else { return }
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
  }

  #if RAIUN_VAULT_LINKED
    private var canOpenEncryptedSpaces: Bool {
      !store.isUITest && !store.loading && !store.recoveryRequired && !store.recoveryInProgress
        && scenePhase == .active && store.contentIsReady && store.selectedAccount != nil
        && sceneID != nil
        && sceneID.flatMap { store.appLock.ownerSceneRevision($0) } != nil
    }

    private func openEncryptedSpaces() {
      guard canOpenEncryptedSpaces, let sceneID, scenePhase == .active,
        let presentation = store.encryptedSpaceBrowser.start(in: store, ownerScene: sceneID)
      else { return }
      encryptedSpaces = presentation
    }
  #endif

  private var showsBackupHub: Bool {
    #if DEBUG
      if store.isUITest {
        return ProcessInfo.processInfo.arguments.contains("--ui-backup-settings-hub")
      }
    #endif
    return !store.isUITest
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

private struct BackupSettingsHub: View {
  @Environment(\.raiunTheme) private var theme
  let photoAccessNeedsPermission: Bool
  let folderEnabled: Bool
  let cameraEnabled: Bool
  let onFolderBackups: () -> Void
  let onCameraBackup: () -> Void

  var body: some View {
    Form {
      Section {
        Button(action: onFolderBackups) {
          Label("Folder backups", systemImage: "externaldrive")
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .disabled(!folderEnabled)
        .accessibilityIdentifier("settings.backups.folder")
        .raiunSettingsRowSurface()

        Button(action: onCameraBackup) {
          Label {
            VStack(alignment: .leading, spacing: 4) {
              Text("Camera backup")
              if photoAccessNeedsPermission {
                Text("Allow Photos access").font(.caption).foregroundStyle(theme.mutedText)
              }
            }
            .fixedSize(horizontal: false, vertical: true)
          } icon: {
            Image(systemName: "photo.on.rectangle").accessibilityHidden(true)
          }
          .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
          .contentShape(Rectangle())
        }
        .disabled(!cameraEnabled)
        .accessibilityIdentifier("settings.backups.camera")
        .raiunSettingsRowSurface()
      }
    }
    .scrollContentBackground(.hidden)
    .background { RaiunSettingsBackground() }
    .navigationTitle("Folder & camera backup")
    .navigationBarTitleDisplayMode(.inline)
    .accessibilityIdentifier("settings.backups.hub")
    .opaqueNavigationBarOnModernIOS()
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
