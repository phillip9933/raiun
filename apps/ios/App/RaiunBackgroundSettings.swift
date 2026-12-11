import PhotosUI
import SwiftUI

struct RaiunBackgroundSettings: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.dynamicTypeSize) private var textSize
  @EnvironmentObject private var background: RaiunBackgroundImageStore
  @State private var selectedPhoto: PhotosPickerItem?

  var body: some View {
    let hasImage = background.image != nil
    let showIcon = !textSize.isAccessibilitySize
    Section {
      PhotosPicker(selection: $selectedPhoto, matching: .images, preferredItemEncoding: .current) {
        HStack(spacing: 12) {
          if showIcon {
            Image(systemName: "photo").frame(width: 22).accessibilityHidden(true)
          }
          Text(hasImage ? LocalizedStringKey("Replace image") : "Choose from photos")
            .font(.body)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .disabled(!background.isReady || background.isBusy)
      .accessibilityIdentifier("settings.background.choose")
      .raiunSettingsRowSurface()
      if hasImage {
        NavigationLink("Preview") { RaiunBackgroundPreview() }
          .disabled(!background.isReady || background.isBusy)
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
    .onChange(of: background.isReady) { _, ready in
      if !ready { selectedPhoto = nil }
    }
  }
}

private struct RaiunBackgroundPreview: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.raiunTheme) private var theme
  @EnvironmentObject private var background: RaiunBackgroundImageStore

  var body: some View {
    ZStack {
      theme.canvas
      if background.isReady, let image = background.image {
        Image(uiImage: image)
          .resizable()
          .scaledToFit()
          .accessibilityLabel("Background image")
          .accessibilityIdentifier("settings.background.preview.image")
      }
    }
    .navigationTitle("Background image")
    .navigationBarTitleDisplayMode(.inline)
    .opaqueNavigationBarOnModernIOS()
    .onChange(of: background.isReady) { _, ready in
      if !ready { dismiss() }
    }
  }
}
