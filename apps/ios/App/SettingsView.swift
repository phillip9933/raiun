import AVFoundation
import Observation
import Photos
import RaiunCore
import SwiftUI
import UIKit

#if DEBUG
  extension EnvironmentValues {
    @Entry var syntheticCoverCount: Int? = nil
  }
#endif

#if RAIUN_VAULT_LINKED
  extension EnvironmentValues {
    @Entry var settingsVaultRoute: Binding<EncryptedSpaceBrowser.Presentation?>? = nil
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
  @State private var accountDetail: AccountDetail?
  #if RAIUN_VAULT_LINKED
    @Environment(\.settingsVaultRoute) private var settingsVaultRoute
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
        if !store.isUITest || syntheticVaultReturn {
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
        }
        if !store.isUITest {
          Button(action: openOfflineSnapshot) {
            entry(
              "Offline vault snapshot", detail: "Open a saved copy with the vault password",
              icon: "lock.doc")
          }
          .disabled(!canOpenEncryptedSpaces)
          .accessibilityIdentifier("settings.offline-vault-snapshot")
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
      Button {
        openAccountDetail(.connection)
      } label: {
        HStack(spacing: 12) {
          entry(
            "Wi-Fi & certificates", detail: "Check your connection and test a client certificate",
            icon: "wifi")
          Spacer(minLength: 0)
          Image(systemName: "chevron.forward")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(theme.mutedText)
            .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
      }
      .disabled(store.selectedAccount == nil || store.loading || store.recoveryRequired)
      .accessibilityIdentifier("settings.server-connection")
      .raiunSettingsRowSurface()
    } header: {
      sectionHeading("Security")
        .accessibilityIdentifier("settings.security.heading")
    } footer: {
      if appLockSettingsActions != nil && !store.isUITest {
        Text("Use Face ID, Touch ID, or your device passcode to open Raiun after it locks.")
      }
    }
    Section {
      settingsLink(
        "Temporary local files", detail: "Review and clear temporary copies",
        icon: "clock.arrow.circlepath",
        identifier: "settings.temporary-files-link"
      ) {
        TemporaryFilesSettingsView(previews: store.onlinePreview)
      }
      settingsLink(
        "Photo gallery", detail: "Choose Spaces and media",
        icon: "photo.on.rectangle", identifier: "settings.photo-gallery-link"
      ) {
        GallerySettingsView(preferences: store.galleryPreferences)
      }
      .disabled(store.searchContext() == nil)
      if let account = store.selectedAccount {
        settingsLink(
          "Transfer diagnostics", detail: "View recent status without file names",
          icon: "waveform.path.ecg", identifier: "settings.transfer-diagnostics-link"
        ) {
          TransferDiagnosticsView(accountID: account.id)
        }
        .disabled(!store.contentIsReady || store.recoveryRequired)
      }
    } header: {
      sectionHeading("Data")
    }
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
    let switchAccount: @MainActor (SavedAccount) -> Void = { selectAccount($0) }
    let hasAccount = store.selectedAccount != nil
    return SettingsAccountsSection(
      accounts: store.accounts, accentOverrides: store.accountAccents,
      isSampleAccount: store.isUITest,
      onEditAccent: { editingAccent = $0 },
      onRemove: { pendingRemoval = $0 }, onAdd: { addAccount = true },
      onAccountInformation: hasAccount ? information : nil,
      selectedAccount: store.selectedAccount,
      onSelectAccount: switchAccount, showsHeading: false)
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
      #if RAIUN_VAULT_LINKED
        .sheet(item: $encryptedSpaces) {
          EncryptedSpaceBrowserView(model: store.encryptedSpaceBrowser, presentation: $0)
        }
      #endif
  }

  private var backupHub: some View {
    BackupSettingsHub(
      access: store.appLock,
      photoAccessNeedsPermission: photoAccess == .notDetermined,
      cameraEnabled: !store.isUITest && !requestingPhotoAccess && !store.loading
        && !store.recoveryRequired && sceneID != nil && store.selectedAccount != nil,
      requestingPhotoAccess: requestingPhotoAccess,
      onCameraBackup: openCameraBackup)
  }

  @ViewBuilder private var accountDetailNavigation: some View {
    if backupsOnly {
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
    private var syntheticVaultReturn: Bool {
      #if DEBUG
        store.isUITest && ProcessInfo.processInfo.arguments.contains("--ui-vault-settings-return")
      #else
        false
      #endif
    }

    private var canOpenEncryptedSpaces: Bool {
      return (!store.isUITest || syntheticVaultReturn) && !store.loading && !store.recoveryRequired
        && !store.recoveryInProgress
        && scenePhase == .active && store.contentIsReady && store.selectedAccount != nil
        && sceneID != nil
        && sceneID.flatMap { store.appLock.ownerSceneRevision($0) } != nil
    }

    private func openEncryptedSpaces() {
      guard canOpenEncryptedSpaces, let sceneID, scenePhase == .active else { return }
      #if DEBUG
        // Exercise the actual screen and exit with no admission or network activity.
        if syntheticVaultReturn {
          settingsVaultRoute?.wrappedValue = .init(id: UUID(), isFolderInventory: false)
          return
        }
      #endif
      guard let presentation = store.encryptedSpaceBrowser.start(in: store, ownerScene: sceneID)
      else { return }
      showVault(presentation)
    }

    private func openOfflineSnapshot() {
      guard canOpenEncryptedSpaces, let sceneID,
        let presentation = store.encryptedSpaceBrowser.startOffline(in: store, ownerScene: sceneID)
      else { return }
      showVault(presentation)
    }

    private func showVault(_ presentation: EncryptedSpaceBrowser.Presentation) {
      if let settingsVaultRoute {
        settingsVaultRoute.wrappedValue = presentation
      } else {
        encryptedSpaces = presentation
      }
    }
  #endif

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

struct GallerySettingsView: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @ObservedObject var preferences: GalleryPreferences
  @State private var session: AccountSearchContext?

  var body: some View {
    Form {
      if let session, isCurrent(session), !preferences.unavailable {
        galleryOptions(for: session)
        if preferences.failed {
          Text("Gallery preferences couldn’t be saved.").foregroundStyle(.secondary)
        }
      } else {
        Text("Photo gallery settings are unavailable.")
      }
    }
    .navigationTitle("Photo gallery")
    .accessibilityIdentifier("settings.photo-gallery")
    .onAppear {
      if session == nil { session = store.searchContext() }
    }
  }

  @ViewBuilder private func galleryOptions(for session: AccountSearchContext) -> some View {
    Section {
      Picker("Gallery source", selection: preference(\.mode, session: session)) {
        Text("All Spaces").tag(GalleryMode.all)
        Text("Current folder").tag(GalleryMode.current)
        Text("Selected Spaces").tag(GalleryMode.selected)
      }
      .pickerStyle(.inline)
      .accessibilityIdentifier("settings.photo-gallery.source")
    } footer: {
      Text(sourceDescription)
    }
    if preferences.mode == .selected {
      selectedSpaces(for: session)
    }
    Section {
      Toggle("Include videos", isOn: preference(\.includeVideos, session: session))
        .accessibilityIdentifier("settings.photo-gallery.include-videos")
    } footer: {
      Text("The gallery uses Raiun files only. It never scans your photo library.")
    }
  }

  private var sourceDescription: LocalizedStringKey {
    switch preferences.mode {
    case .all:
      "Show media from ordinary Personal and project folders browsed during this sign-in."
    case .current:
      "Show media from the folder where you open the gallery and its cached subfolders."
    case .selected:
      "Show media from ordinary folders browsed during this sign-in in the Spaces you select."
    }
  }

  private var ordinarySpaces: [CloudSpace] {
    CloudSpace.galleryChoices(store.spaces)
  }

  private func selectedSpaces(for session: AccountSearchContext) -> some View {
    let spaces = ordinarySpaces
    let hasSelection = spaces.contains { preferences.selectedIDs.contains($0.gallerySettingsID) }
    return Section {
      if spaces.isEmpty {
        Text("No Spaces are available.")
      }
      ForEach(spaces, id: \.gallerySettingsID) { space in
        Toggle(isOn: selection(for: space.gallerySettingsID, session: session)) {
          if space.isPersonal == true && space.isProject != true {
            Text("Personal")
          } else {
            Text(verbatim: space.name)
          }
        }
      }
    } header: {
      Text("Selected Spaces")
    } footer: {
      if !hasSelection { Text("Select at least one Space to show media.") }
    }
  }

  private func isCurrent(_ session: AccountSearchContext) -> Bool {
    store.galleryPreferences === preferences && scenePhase == .active
      && sceneID.map { store.appLock.sceneIsActive($0) } == true
      && store.searchContextIsCurrent(session) && store.searchContext() != nil
  }

  private func preference<Value>(
    _ keyPath: ReferenceWritableKeyPath<GalleryPreferences, Value>, session: AccountSearchContext
  ) -> Binding<Value> {
    Binding(
      get: { preferences[keyPath: keyPath] },
      set: { value in
        guard isCurrent(session) else { return }
        preferences[keyPath: keyPath] = value
      })
  }

  private func selection(for id: Data, session: AccountSearchContext) -> Binding<Bool> {
    Binding(
      get: { preferences.selectedIDs.contains(id) },
      set: { selected in
        guard isCurrent(session), preferences.mode == .selected,
          ordinarySpaces.contains(where: { $0.gallerySettingsID == id })
        else { return }
        if selected {
          preferences.selectedIDs.insert(id)
        } else {
          preferences.selectedIDs.remove(id)
        }
      })
  }
}

extension CloudSpace {
  var gallerySettingsID: Data { Data(id.utf8) }

  static func galleryChoices(_ spaces: [CloudSpace]) -> [CloudSpace] {
    let byID = Dictionary(grouping: spaces, by: \.gallerySettingsID)
    return spaces.filter { space in
      !space.id.isEmpty && ((space.isPersonal == true) != (space.isProject == true))
        && byID[space.gallerySettingsID]?.count == 1
    }
  }
}

/// A temporary interruption hides the controls but must not turn a root
/// destination into a permanently dismissed sheet.
enum BackupHubContext: Equatable {
  case interrupted
  case unavailable
  case ready(SavedAccount, UUID)

  func session(retaining previous: AccountSearchContext?) -> AccountSearchContext? {
    switch self {
    case .interrupted: return previous
    case .unavailable: return nil
    case .ready(let account, let generation):
      if let previous, previous.generation == generation, previous.account == account,
        previous.account.id.utf8.elementsEqual(account.id.utf8),
        previous.account.server.absoluteString.utf8.elementsEqual(
          account.server.absoluteString.utf8)
      {
        return previous
      }
      return AccountSearchContext(account: account, generation: generation)
    }
  }
}

/// Per-scene navigation only. A rebuilt hub must still acquire a fresh session.
@MainActor
@Observable
final class BackupHubTabSelection {
  private struct AccountIdentity: Equatable {
    let id: Data
    let server: Data

    init(_ account: SavedAccount) {
      id = Data(account.id.utf8)
      server = Data(account.server.absoluteString.utf8)
    }
  }

  private var syncOwner: AccountIdentity?

  func showsSync(for account: SavedAccount) -> Bool { syncOwner == AccountIdentity(account) }

  func selectSync(_ showsSync: Bool, for account: SavedAccount) {
    syncOwner = showsSync ? AccountIdentity(account) : nil
  }
}

extension EnvironmentValues {
  @Entry var raiunBackupHubTab: BackupHubTabSelection? = nil
}

private struct BackupSettingsHub: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.raiunBackupHubTab) private var sceneTab
  @ObservedObject var access: AppLockController
  @State private var session: AccountSearchContext?
  @State private var localTab = BackupHubTabSelection()
  let photoAccessNeedsPermission: Bool
  let cameraEnabled: Bool
  let requestingPhotoAccess: Bool
  let onCameraBackup: () -> Void

  private var context: BackupHubContext {
    if scenePhase == .background { return .unavailable }
    guard scenePhase == .active, let sceneID, access.sceneIsActive(sceneID) else {
      return .interrupted
    }
    if let session, store.searchContextIsCurrent(session) {
      return .ready(session.account, session.generation)
    }
    guard let fresh = store.searchContext() else { return .unavailable }
    return .ready(fresh.account, fresh.generation)
  }

  private func syncTab(for session: AccountSearchContext) -> Binding<Bool> {
    let tab = sceneTab ?? localTab
    return Binding(
      get: { tab.showsSync(for: session.account) },
      set: { showsSync in
        guard scenePhase == .active, let sceneID, access.sceneIsActive(sceneID),
          store.searchContextIsCurrent(session)
        else { return }
        tab.selectSync(showsSync, for: session.account)
      })
  }

  var body: some View {
    Group {
      if let session, context != .unavailable,
        context == .interrupted || store.searchContextIsCurrent(session)
      {
        FolderBackupProfilesView(
          session: session, runs: store.folderBackupRuns, showingSync: syncTab(for: session),
          photoAccessNeedsPermission: photoAccessNeedsPermission,
          cameraEnabled: cameraEnabled, requestingPhotoAccess: requestingPhotoAccess,
          onCameraBackup: onCameraBackup
        )
        .id(session.id)
        .disabled(context == .interrupted)
      } else if store.loading || context != .unavailable {
        ProgressView()
      } else {
        Text("Select an account")
      }
    }
    .onChange(of: context, initial: true) { _, next in
      session = next.session(retaining: session)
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
      Section("Photo and video metadata") {
        Text(
          "Backups keep original files. They can include the capture date and GPS location. Raiun does not need your current location to back them up."
        )
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("settings.permissions.metadata")
        .raiunSettingsRowSurface()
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
