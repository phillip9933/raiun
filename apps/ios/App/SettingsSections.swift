import RaiunCore
import SwiftUI
import UIKit

// Shared by Settings and Debug section probes so diagnostics exercise the actual
// product layout. Actions and bindings are supplied by the owning Settings view.
struct SettingsAccountsSection: View {
  @Environment(\.raiunTheme) private var theme
  let accounts: [SavedAccount]
  let accentOverrides: [String: AccountAccent]
  let isSampleAccount: Bool
  let onEditAccent: (SavedAccount) -> Void
  let onRemove: (SavedAccount) -> Void
  let onAdd: () -> Void
  var onAccountInformation: (@MainActor () -> Void)? = nil
  var onServerConnection: (@MainActor () -> Void)? = nil

  var body: some View {
    Section {
      ForEach(accounts) { account in
        HStack {
          Image(systemName: "person.crop.circle")
            .foregroundStyle((accentOverrides[account.id] ?? .automatic(for: account.id)).indicator)
            .accessibilityHidden(true)
          VStack(alignment: .leading) {
            Text(account.displayName).settingsProbeGeometry("Account name")
            Text(account.server.host ?? "").font(.caption).foregroundStyle(theme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityLabel("Server: \(account.server.host ?? "")")
              .settingsProbeGeometry("Server")
          }
          Spacer()
          Button(role: .destructive) {
            onRemove(account)
          } label: {
            Image(systemName: "person.crop.circle.badge.minus")
          }.accessibilityLabel("Remove \(account.displayName)")
            .disabled(isSampleAccount)
            .settingsProbeGeometry("Remove account")
        }
        if !isSampleAccount {
          Button {
            onEditAccent(account)
          } label: {
            Label("Account color", systemImage: "paintpalette")
          }
          .accessibilityLabel("Account color for \(account.displayName)")
          .accessibilityValue(Text(accentOverrides[account.id]?.label ?? "Automatic"))
        }
      }
      if let onAccountInformation, !isSampleAccount {
        Button("Account information", systemImage: "person.text.rectangle") {
          onAccountInformation()
        }
        .accessibilityIdentifier("settings.account-information")
      }
      if let onServerConnection, !isSampleAccount {
        Button("Server connection", systemImage: "network") { onServerConnection() }
          .accessibilityIdentifier("settings.server-connection")
      }
      Button(action: onAdd) {
        HStack {
          Image(systemName: "person.badge.plus").accessibilityHidden(true)
          Text("Add account")
            .fixedSize(horizontal: false, vertical: true)
            .settingsProbeGeometry("Add account label")
        }
        .font(.body)
      }
      .settingsProbeGeometry("Add account")
    } header: {
      Text("Accounts").foregroundStyle(theme.mutedText).settingsProbeGeometry("Accounts")
    }
  }
}

enum FileListAppearance {
  static let dividersKey = "showFileRowDividers"
  static let dividersDefault = true
}

struct SettingsAppearanceView: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.raiunTheme) private var theme
  @AppStorage(RaiunPalettePreference.key) private var palettePreference = ""
  @Binding var appearance: String

  var body: some View {
    Form {
      SettingsAppearanceSection(appearance: $appearance)
      Section {
        if let settings = URL(string: UIApplication.openSettingsURLString) {
          Link(destination: settings) {
            Text("Language")
              .font(.body)
              .foregroundStyle(.primary)
              .fixedSize(horizontal: false, vertical: true)
              .settingsProbeGeometry("Language label")
          }
          .accessibilityIdentifier("settings.language")
          .settingsProbeGeometry("Language link")
        }
      } footer: {
        Text("Change Raiun’s language in iOS Settings.")
          .font(.footnote)
          .foregroundStyle(theme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
      }
      Section {
        paletteLink
      }
      if UIDevice.current.userInterfaceIdiom != .pad || horizontalSizeClass != .regular {
        Section {
          NavigationLink {
            CompactTabOrderSettings()
          } label: {
            Text("Bottom navigation").font(.body).fixedSize(horizontal: false, vertical: true)
          }
          .accessibilityIdentifier("settings.tab-order")
        }
        Section {
          SettingsChromeAppearanceLink(surface: .dock)
          SettingsChromeAppearanceLink(surface: .topBar)
          SettingsChromeAppearanceLink(surface: .menu)
        }
      }
      RaiunBackgroundSettings()
      Section {
        NavigationLink {
          BrowserFileDisplaySettings()
        } label: {
          Text("File list display").font(.body).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("settings.file-display")
      }
    }
    .scrollContentBackground(.hidden)
    .background(theme.canvas)
    .navigationTitle("Appearance")
    .settingsFullProbeGeometry(enabled: store.recordsSyntheticSettingsGeometry, screen: .appearance)
    .accessibilityIdentifier("screen.appearance")
    .opaqueNavigationBarOnModernIOS()
  }

  private var paletteLink: some View {
    let selection = RaiunPalettePreference.selection(from: palettePreference)
    return NavigationLink {
      RaiunPaletteSettings(selection: selection) { saved in
        palettePreference = RaiunPalettePreference.encode(saved)
      }
    } label: {
      HStack(spacing: 8) {
        VStack(alignment: .leading, spacing: 4) {
          Text("Color palette").fixedSize(horizontal: false, vertical: true)
          Text(selection.palette.title)
            .font(.subheadline)
            .foregroundStyle(theme.mutedText)
            .fixedSize(horizontal: false, vertical: true)
        }
        if !dynamicTypeSize.isAccessibilitySize {
          Spacer(minLength: 0)
          RaiunPaletteSwatches(selection: selection)
        }
      }
    }
    .accessibilityLabel(Text("Color palette"))
    .accessibilityValue(Text(selection.palette.title))
    .accessibilityIdentifier("settings.color-palette")
  }
}

private struct SettingsChromeAppearanceLink: View {
  @Environment(\.raiunTheme) private var theme
  @AppStorage private var preference: String
  let surface: RaiunChromeSurface

  init(surface: RaiunChromeSurface) {
    self.surface = surface
    _preference = AppStorage(wrappedValue: RaiunSurfaceFinish.opaque.rawValue, surface.storageKey)
  }

  var body: some View {
    let selected = RaiunSurfaceFinish(rawValue: preference) ?? .opaque
    NavigationLink {
      RaiunChromeAppearanceSettings(surface: surface)
    } label: {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 8) {
          Text(surface.title).font(.body).fixedSize()
          Spacer(minLength: 8)
          finish(selected).fixedSize()
        }
        VStack(alignment: .leading, spacing: 4) {
          Text(surface.title).font(.body).fixedSize(horizontal: false, vertical: true)
          finish(selected).fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .accessibilityLabel(Text(surface.title))
    .accessibilityValue(Text(selected.title))
    .accessibilityIdentifier(surface.accessibilityID)
  }

  private func finish(_ selected: RaiunSurfaceFinish) -> some View {
    Text(selected.title).font(.subheadline).foregroundStyle(theme.mutedText)
  }
}

struct SettingsAppearanceSection: View {
  @Environment(\.raiunTheme) private var theme
  @Binding var appearance: String

  var body: some View {
    Section {
      Text("Theme").font(.body)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("settings.appearance")
        .settingsProbeGeometry("Theme")
      choice("System", value: "system", probe: "System")
      choice("Light", value: "light", probe: "Light")
      choice("Dark", value: "dark", probe: "Dark")
    } header: {
      Text("Appearance").foregroundStyle(theme.mutedText).settingsProbeGeometry("Appearance")
    }
  }

  private func choice(_ title: LocalizedStringKey, value: String, probe: String) -> some View {
    let selected = appearance == value
    return Button {
      appearance = value
    } label: {
      HStack {
        Text(title)
          .fixedSize(horizontal: false, vertical: true)
          .settingsProbeGeometry(probe)
        Spacer(minLength: 8)
        if selected {
          Image(systemName: "checkmark")
            .foregroundStyle(theme.accent)
            .accessibilityHidden(true)
        }
      }
      .font(.body)
      .foregroundStyle(.primary)
      .frame(minHeight: 44)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

struct SettingsAboutSection: View {
  @Environment(\.raiunTheme) private var theme
  var body: some View {
    Section {
      LabeledContent("App") {
        Text("Raiun for iOS")
          .font(.body)
          .foregroundStyle(theme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
          .settingsProbeGeometry("App value")
      }
      .settingsProbeGeometry("App row")

      Text("An independent OpenCloud client.")
        .font(.body)
        .foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
        .settingsProbeGeometry("Description")

      Link(destination: URL(string: "https://github.com/phillip9933/raiun")!) {
        Text("Source and support")
          .font(.body)
          .underline()
          .foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
          .contentShape(Rectangle())
      }
      .settingsProbeGeometry("Source and support")

      Text("Licensed under AGPL-3.0-only.")
        .font(.caption)
        .foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
        .settingsProbeGeometry("License")
    } header: {
      Text("About")
        .font(.body)
        .foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
        .settingsProbeGeometry("About")
    }
  }
}
