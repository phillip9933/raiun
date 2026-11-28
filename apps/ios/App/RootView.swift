import SwiftUI

struct RootView: View {
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @ObservedObject private var pickerCopies = UploadPickerCopies.shared

  var body: some View {
    Group {
      if store.recoveryRequired {
        ContentUnavailableView {
          Label(
            "Account recovery required", systemImage: "person.crop.circle.badge.exclamationmark")
        } description: {
          Text("Unlock your device and retry to finish opening or removing saved accounts.")
        } actions: {
          Button("Retry") { Task { await store.retryRecovery() } }
            .disabled(store.recoveryInProgress)
          if store.recoveryInProgress { ProgressView() }
        }
      } else if store.accounts.isEmpty {
        LoginView()
      } else {
        TabView {
          NavigationStack { BrowserView() }
            .tabItem { Label("Files", systemImage: "folder") }
          NavigationStack { OfflineView() }
            .tabItem { Label("Offline", systemImage: "arrow.down.circle") }
          NavigationStack { TransfersView() }
            .tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }
          NavigationStack { SettingsView() }
            .tabItem { Label("Settings", systemImage: "gearshape") }
        }
      }
    }
    .safeAreaInset(edge: .bottom) {
      if pickerCopies.failedCount > 0 {
        Button("Retry temporary file cleanup") {
          do { try pickerCopies.retryFailed() }
          catch { library.message = UploadPickerError.cleanup.localizedDescription }
        }
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("app.retry-picker-cleanup")
        .padding()
      }
    }
    .alert(
      "Raiun",
      isPresented: Binding(
        get: { store.message != nil || library.message != nil },
        set: {
          if !$0 {
            store.message = nil
            library.message = nil
          }
        })
    ) {
      Button("OK") {
        store.message = nil
        library.message = nil
      }
    } message: {
      Text(store.message ?? library.message ?? "")
    }
  }
}
