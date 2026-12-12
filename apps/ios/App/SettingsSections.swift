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
  var selectedAccount: SavedAccount? = nil
  var onSelectAccount: (@MainActor (SavedAccount) -> Void)? = nil
  var showsHeading = true

  var body: some View {
    Section {
      Button(action: onAdd) {
        HStack(spacing: 12) {
          Image(systemName: "plus").frame(width: 32).accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 4) {
            Text("Add account").settingsProbeGeometry("Add account label")
            Text("Sign in to another OpenCloud server")
              .font(.subheadline).foregroundStyle(theme.mutedText)
          }
          .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Color.primary)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
      }
      .accessibilityLabel("Add account")
      .accessibilityHint("Sign in to another OpenCloud server")
      .accessibilityIdentifier("settings.account.add")
      .settingsProbeGeometry("Add account")
      .raiunSettingsRowSurface()
    } header: {
      if showsHeading {
        Text("Accounts").foregroundStyle(theme.mutedText).settingsProbeGeometry("Accounts")
      }
    }
    ForEach(accounts) { account in
      Section {
        let selected = selectedAccount == account
        let layout =
          textSize.isAccessibilitySize
          ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
          : AnyLayout(HStackLayout(spacing: 4))
        layout {
          HStack(alignment: .top, spacing: 10) {
            avatar(account)
            accountIdentity(account)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          HStack(spacing: 0) {
            if textSize.isAccessibilitySize { Spacer(minLength: 0) }
            accountControls(account, selected: selected)
          }
        }
        .listRowBackground(selected ? theme.selectedTile : theme.settingsCard)
      }
    }
  }

  private func accountIdentity(_ account: SavedAccount) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      PreferredSizeNotice(text: account.displayName, identifier: "settings.account.display-name")
        .settingsProbeGeometry("Account name")
      if !account.username.isEmpty && account.username != account.displayName {
        Text(verbatim: account.username).font(.subheadline).foregroundStyle(theme.mutedText)
      }
      Text(verbatim: account.server.host ?? "").font(.subheadline).foregroundStyle(theme.mutedText)
        .accessibilityLabel("Server: \(account.server.host ?? "")")
        .settingsProbeGeometry("Server")
      if selectedAccount == account, let onAccountInformation, !isSampleAccount {
        Button("Account information", action: onAccountInformation)
          .font(.subheadline).buttonStyle(.borderless)
          .frame(minHeight: 44)
          .accessibilityIdentifier("settings.account-information")
      }
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder private func avatar(_ account: SavedAccount) -> some View {
    let accent = accentOverrides[account.id] ?? .automatic(for: account.id)
    let initial =
      account.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
      .first.map { String($0).uppercased() } ?? "?"
    let badge = Text(verbatim: initial)
      .font(.body).lineLimit(1).minimumScaleFactor(0.5)
      .frame(width: 32, height: 32)
      .overlay { Circle().strokeBorder(accent.indicator, lineWidth: 2) }
      .foregroundStyle(Color.primary)
    if isSampleAccount {
      badge.accessibilityHidden(true)
    } else {
      Button {
        onEditAccent(account)
      } label: {
        badge.frame(width: 44, height: 44).contentShape(Rectangle())
      }
      .buttonStyle(.borderless)
      .accessibilityLabel("Account color for \(account.displayName)")
      .accessibilityValue(Text(accentOverrides[account.id]?.label ?? "Automatic"))
    }
  }

  @ViewBuilder private func accountControls(_ account: SavedAccount, selected: Bool) -> some View {
    if selected {
      Image(systemName: "largecircle.fill.circle")
        .foregroundStyle(theme.accent)
        .frame(width: 44, height: 44)
        .accessibilityLabel("Selected account")
        .accessibilityAddTraits(.isSelected)
    } else if let onSelectAccount, !isSampleAccount {
      Button {
        onSelectAccount(account)
      } label: {
        Image(systemName: "circle").foregroundStyle(theme.mutedText)
          .frame(width: 44, height: 44).contentShape(Rectangle())
      }
      .buttonStyle(.borderless)
      .accessibilityLabel("Switch to \(account.displayName)")
    }
    Button(role: .destructive) {
      onRemove(account)
    } label: {
      Image(systemName: "trash.fill").frame(width: 44, height: 44).contentShape(Rectangle())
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
          NavigationLink("Glass") { RaiunChromeAppearanceSettings() }
            .accessibilityIdentifier("settings.glass")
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
