import RaiunCore
import SwiftUI
import UIKit

// Shared by Settings and Debug section probes so diagnostics exercise the actual
// product layout. Actions and bindings are supplied by the owning Settings view.
struct SettingsAccountsSection: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.dynamicTypeSize) private var textSize
  let accounts: [SavedAccount]
  let accentOverrides: [String: AccountAccent]
  let isSampleAccount: Bool
  let onEditAccent: (SavedAccount) -> Void
  let onRemove: (SavedAccount) -> Void
  let onAdd: () -> Void
  var onAccountInformation: (@MainActor () -> Void)? = nil
  var onServerConnection: (@MainActor () -> Void)? = nil
  var selectedAccount: SavedAccount? = nil
  var onSelectAccount: (@MainActor (SavedAccount) -> Void)? = nil
  var showsHeading = true

  var body: some View {
    Section {
      ForEach(accounts) { account in
        Group {
          if textSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
              accountIdentity(account)
              HStack {
                accountIcon(account)
                Spacer(minLength: 0)
                accountControls(account)
              }
            }
          } else {
            HStack {
              accountIcon(account)
              accountIdentity(account)
              Spacer(minLength: 0)
              accountControls(account)
            }
          }
        }
        .raiunSettingsRowSurface()
        if !isSampleAccount {
          Button {
            onEditAccent(account)
          } label: {
            Label("Account color", systemImage: "paintpalette")
          }
          .accessibilityLabel("Account color for \(account.displayName)")
          .accessibilityValue(Text(accentOverrides[account.id]?.label ?? "Automatic"))
          .raiunSettingsRowSurface(.secondary)
        }
      }
      if let onAccountInformation, !isSampleAccount {
        Button("Account information", systemImage: "person.text.rectangle") {
          onAccountInformation()
        }
        .accessibilityIdentifier("settings.account-information")
        .raiunSettingsRowSurface()
      }
      if let onServerConnection, !isSampleAccount {
        Button("Server connection", systemImage: "network") { onServerConnection() }
          .accessibilityIdentifier("settings.server-connection")
          .raiunSettingsRowSurface()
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
      .accessibilityIdentifier("settings.account.add")
      .settingsProbeGeometry("Add account")
      .raiunSettingsRowSurface(.primary)
    } header: {
      if showsHeading {
        Text("Accounts").foregroundStyle(theme.mutedText).settingsProbeGeometry("Accounts")
      }
    }
  }

  private func accountIdentity(_ account: SavedAccount) -> some View {
    VStack(alignment: .leading) {
      Text(verbatim: account.displayName)
        .font(.body)
        .fixedSize(horizontal: false, vertical: true)
        .settingsProbeGeometry("Account name")
      Text(account.server.host ?? "").font(.caption).foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel("Server: \(account.server.host ?? "")")
        .settingsProbeGeometry("Server")
    }
  }

  private func accountIcon(_ account: SavedAccount) -> some View {
    Image(systemName: "person.crop.circle")
      .foregroundStyle((accentOverrides[account.id] ?? .automatic(for: account.id)).indicator)
      .accessibilityHidden(true)
  }

  @ViewBuilder private func accountControls(_ account: SavedAccount) -> some View {
    if selectedAccount == account {
      Image(systemName: "checkmark.circle.fill")
        .foregroundStyle(theme.accent)
        .accessibilityLabel("Selected account")
    } else if let onSelectAccount, !isSampleAccount {
      Button("Switch account", systemImage: "arrow.left.arrow.right") {
        onSelectAccount(account)
      }
      .labelStyle(.iconOnly)
      .buttonStyle(.borderless)
      .accessibilityLabel("Switch to \(account.displayName)")
    }
    Button(role: .destructive) {
      onRemove(account)
    } label: {
      Image(systemName: "person.crop.circle.badge.minus")
    }
    .accessibilityLabel("Remove \(account.displayName)")
    .buttonStyle(.borderless)
    .disabled(isSampleAccount)
    .settingsProbeGeometry("Remove account")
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
        paletteLink.raiunSettingsRowSurface()
      }
      if UIDevice.current.userInterfaceIdiom != .pad || horizontalSizeClass != .regular {
        Section {
          NavigationLink {
            CompactTabOrderSettings()
          } label: {
            Text("Bottom navigation").font(.body).fixedSize(horizontal: false, vertical: true)
          }
          .accessibilityIdentifier("settings.tab-order")
          .raiunSettingsRowSurface()
        }
        Section {
          SettingsChromeAppearanceLink(surface: .dock)
            .raiunSettingsRowSurface()
          SettingsChromeAppearanceLink(surface: .topBar)
            .raiunSettingsRowSurface()
          SettingsChromeAppearanceLink(surface: .menu)
            .raiunSettingsRowSurface()
        }
      }
      RaiunBackgroundSettings()
      BrowserFileDisplaySettings()
    }
    .scrollContentBackground(.hidden)
    .background { RaiunSettingsBackground() }
    .navigationTitle("Appearance")
    .navigationBarTitleDisplayMode(horizontalSizeClass == .regular ? .automatic : .inline)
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
  @Environment(\.dynamicTypeSize) private var textSize
  @AppStorage private var preference: String
  let surface: RaiunChromeSurface

  init(surface: RaiunChromeSurface) {
    self.surface = surface
    _preference = AppStorage(wrappedValue: RaiunSurfaceFinish.opaque.rawValue, surface.storageKey)
  }

  var body: some View {
    let selected = RaiunSurfaceFinish(rawValue: preference) ?? .opaque
    let layout =
      textSize >= .xxxLarge
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
      : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
    NavigationLink {
      RaiunChromeAppearanceSettings(surface: surface)
    } label: {
      layout {
        Text(surface.title)
          .font(.body)
          .frame(maxWidth: .infinity, alignment: .leading)
        Text(selected.title)
          .font(.subheadline)
          .foregroundStyle(theme.mutedText)
          .layoutPriority(1)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
    }
    .accessibilityLabel(Text(surface.title))
    .accessibilityValue(Text(selected.title))
    .accessibilityIdentifier(surface.accessibilityID)
  }

}

struct SettingsAppearanceSection: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.dynamicTypeSize) private var textSize
  @Binding var appearance: String

  private var currentLanguage: String {
    let identifier =
      Bundle.main.preferredLocalizations.first ?? Bundle.main.developmentLocalization
      ?? "en"
    let language = Locale(identifier: identifier)
    return language.localizedString(forIdentifier: identifier)?.capitalized(with: language)
      ?? identifier
  }

  var body: some View {
    Section {
      Picker(selection: $appearance) {
        Text("System").tag("system")
        Text("Light").tag("light")
        Text("Dark").tag("dark")
      } label: {
        RaiunAppearanceRowLabel("Theme", icon: "paintpalette")
      }
      .pickerStyle(.menu)
      .accessibilityIdentifier("settings.appearance")
      .settingsProbeGeometry("Theme")
      .raiunSettingsRowSurface()
      if let settings = URL(string: UIApplication.openSettingsURLString) {
        let layout =
          textSize >= .xxxLarge
          ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
          : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        Link(destination: settings) {
          layout {
            RaiunAppearanceRowLabel("Language", icon: "globe")
              .font(.body)
              .foregroundStyle(.primary)
              .frame(maxWidth: .infinity, alignment: .leading)
              .settingsProbeGeometry("Language label")
            Text(verbatim: currentLanguage)
              .font(.subheadline)
              .foregroundStyle(theme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
              .layoutPriority(1)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .contentShape(Rectangle())
        }
        .accessibilityLabel("Language")
        .accessibilityValue(Text(verbatim: currentLanguage))
        .accessibilityIdentifier("settings.language")
        .settingsProbeGeometry("Language link")
        .raiunSettingsRowSurface()
      }
    } header: {
      Text("Theme and language")
        .foregroundStyle(theme.mutedText)
        .settingsProbeGeometry("Theme and language")
    } footer: {
      Text("Change Raiun’s language in iOS Settings.")
        .font(.footnote)
        .foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

struct RaiunAppearanceRowLabel: View {
  @Environment(\.raiunTheme) private var theme
  @Environment(\.dynamicTypeSize) private var textSize
  let title: LocalizedStringKey
  let icon: String

  init(_ title: LocalizedStringKey, icon: String) {
    self.title = title
    self.icon = icon
  }

  var body: some View {
    HStack(spacing: 12) {
      if !textSize.isAccessibilitySize {
        Image(systemName: icon)
          .foregroundStyle(theme.mutedText)
          .frame(width: 22)
          .accessibilityHidden(true)
      }
      Text(title)
        .font(.body)
        .fixedSize(horizontal: false, vertical: true)
    }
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
      .raiunSettingsRowSurface()

      Text("An independent OpenCloud client.")
        .font(.body)
        .foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
        .settingsProbeGeometry("Description")
        .raiunSettingsRowSurface()

      Link(destination: URL(string: "https://github.com/phillip9933/raiun")!) {
        Text("Source and support")
          .underline()
          .foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .settingsProbeGeometry("Source and support")
      .raiunSettingsRowSurface()

      Text("Licensed under AGPL-3.0-only.")
        .font(.caption)
        .foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
        .settingsProbeGeometry("License")
        .raiunSettingsRowSurface()
    } header: {
      Text("About")
        .font(.body)
        .foregroundStyle(theme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
        .settingsProbeGeometry("About")
    }
  }
}
