import PhotosUI
import SwiftUI

struct RaiunBackgroundSettings: View {
  @Environment(\.raiunTheme) private var theme
  @EnvironmentObject private var background: RaiunBackgroundImageStore
  @State private var selectedPhoto: PhotosPickerItem?
  @State private var showingPreview = false

  var body: some View {
    let hasImage = background.image != nil
    Section {
      PhotosPicker(selection: $selectedPhoto, matching: .images, preferredItemEncoding: .current) {
        if hasImage {
          RaiunAppearanceRowLabel("Replace image", icon: "photo")
        } else {
          RaiunAppearanceRowLabel("Choose from photos", icon: "photo")
        }
      }
      .disabled(!background.isReady || background.isBusy)
      .accessibilityIdentifier("settings.background.choose")
      .raiunSettingsRowSurface()
      if hasImage {
        Button("Preview") { showingPreview = true }
          .accessibilityIdentifier("settings.background.preview")
          .raiunSettingsRowSurface(.secondary)
        Button("Use default background") {
          Task { await background.remove() }
        }
        .disabled(!background.isReady || background.isBusy)
        .accessibilityIdentifier("settings.background.remove")
        .raiunSettingsRowSurface(.secondary)
      }
      if background.isBusy {
        ProgressView("Loading image…")
          .raiunSettingsRowSurface()
      }
      if background.hasFailed {
        Text("Couldn’t update the background image.")
          .foregroundStyle(.red)
          .accessibilityIdentifier("settings.background.error")
          .raiunSettingsRowSurface()
      }
    } header: {
      Text("Background image")
        .font(.subheadline.weight(.semibold)).foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
        .textCase(nil)
    } footer: {
      Text("Stored only on this device.")
        .font(.footnote).foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
    }
    .task(id: selectedPhoto) {
      guard let photo = selectedPhoto else { return }
      await background.replacePhoto {
        try await photo.loadTransferable(type: RaiunBackgroundPhoto.self)
      }
      selectedPhoto = nil
    }
    .sheet(isPresented: $showingPreview) {
      NavigationStack {
        Group {
          if let image = background.image {
            Image(uiImage: image)
              .resizable()
              .scaledToFit()
              .accessibilityLabel("Background image")
          }
        }
        .navigationTitle("Background image")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .confirmationAction) {
            Button("Close") { showingPreview = false }
          }
        }
      }
    }
    .onChange(of: background.isReady) { _, ready in
      if !ready {
        selectedPhoto = nil
        showingPreview = false
      }
    }
  }
}
