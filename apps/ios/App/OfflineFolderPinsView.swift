import RaiunCore
import SwiftUI

struct OfflineFolderPinsView: View {
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @Environment(\.dismiss) private var dismiss
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunTheme) private var theme
  let context: AccountSearchContext
  @State private var refresh: FolderOfflineDownloadAccess?
  @State private var pendingRemoval: FolderOfflineDownloadAccess?
  @State private var failure = false

  private var current: Bool {
    scenePhase == .active && store.searchContextIsCurrent(context)
      && sceneID.flatMap { store.appLock.ownerSceneRevision($0) } != nil
      && library.isAccountAdmitted(context.account.id)
  }

  private var pins: [OfflineFolderPin] {
    guard current else { return [] }
    return library.offlineFolderPins.filter {
      $0.accountID.utf8.elementsEqual(context.account.id.utf8)
    }
    .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
  }

  var body: some View {
    NavigationStack {
      List {
        if current {
          if pins.isEmpty {
            ContentUnavailableView(
              "No pinned folders", systemImage: "pin",
              description: Text("Pin a folder from its offline download review in Files.")
            )
            .listRowBackground(theme.canvas)
          }
          ForEach(pins) { pin in
            Button {
              refresh = access(for: pin)
            } label: {
              Label(pin.displayName, systemImage: "folder")
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Review files to refresh")
            .contextMenu {
              Button("Unpin folder", systemImage: "pin.slash", role: .destructive) {
                pendingRemoval = access(for: pin)
              }
            }
          }
        }
      }
      .scrollContentBackground(.hidden)
      .background(theme.canvas)
      .privacySensitive()
      .navigationTitle("Pinned folders")
      .navigationBarTitleDisplayMode(.inline)
      .opaqueNavigationBarOnModernIOS()
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
      }
      .sheet(item: $refresh) { access in
        FolderOfflineDownloadSheet(access: access, downloads: store.ordinaryFileDownloads)
      }
      .confirmationDialog(
        "Unpin folder?", isPresented: showsRemoval, titleVisibility: .visible,
        presenting: pendingRemoval
      ) { access in
        Button("Unpin folder", role: .destructive) { remove(access) }
        Button("Cancel", role: .cancel) {}
      } message: { access in
        Text("Downloads from \(access.name) will stay on this device.")
      }
      .alert("Pinned folders", isPresented: $failure) {
        Button("Close", role: .cancel) {}
      } message: {
        Text("Raiun could not update the pinned folder.")
      }
    }
    .onChange(of: current, initial: true) { _, available in
      if !available {
        pendingRemoval = nil
        refresh = nil
        failure = false
        dismiss()
      }
    }
  }

  private var showsRemoval: Binding<Bool> {
    Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })
  }

  private func access(for pin: OfflineFolderPin) -> FolderOfflineDownloadAccess? {
    guard current, let sceneID else { return nil }
    do { return try FolderOfflineDownloadAccess(pin: pin, store: store, scene: sceneID) } catch {
      failure = true
      return nil
    }
  }

  private func remove(_ access: FolderOfflineDownloadAccess) {
    guard current else { return }
    pendingRemoval = nil
    do { try store.unpinOfflineFolder(access) } catch { failure = true }
  }
}
