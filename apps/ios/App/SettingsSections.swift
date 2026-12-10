import RaiunCore
import SwiftUI
import UIKit

// Shared by Settings and Debug section probes so diagnostics exercise the actual
// product layout. Actions and bindings are supplied by the owning Settings view.
struct SettingsAccountsSection: View {
  let accounts: [SavedAccount]
  let accentOverrides: [String: AccountAccent]
  let isSampleAccount: Bool
  let onEditAccent: (SavedAccount) -> Void
  let onRemove: (SavedAccount) -> Void
  let onAdd: () -> Void

  var body: some View {
    Section {
      ForEach(accounts) { account in
        HStack {
          Image(systemName: "person.crop.circle")
            .foregroundStyle((accentOverrides[account.id] ?? .automatic(for: account.id)).indicator)
            .accessibilityHidden(true)
          VStack(alignment: .leading) {
            Text(account.displayName).settingsProbeGeometry("Account name")
            Text(account.server.host ?? "").font(.caption).foregroundStyle(RaiunTheme.mutedText)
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
      Text("Accounts").foregroundStyle(RaiunTheme.mutedText).settingsProbeGeometry("Accounts")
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
          .fixedSize(horizontal: false, vertical: true)
      }
      Section {
        NavigationLink {
          BrowserFileDisplaySettings()
        } label: {
          Text("File list display").fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("settings.file-display")
        if UIDevice.current.userInterfaceIdiom != .pad || horizontalSizeClass != .regular {
          NavigationLink {
            RaiunDockAppearanceSettings()
          } label: {
            Text("Dock appearance").fixedSize(horizontal: false, vertical: true)
          }
          .accessibilityIdentifier("settings.dock-appearance")
          NavigationLink {
            CompactTabOrderSettings()
          } label: {
            Text("Bottom navigation").fixedSize(horizontal: false, vertical: true)
          }
          .accessibilityIdentifier("settings.tab-order")
        }
      }
    }
    .scrollContentBackground(.hidden)
    .background(RaiunTheme.canvas)
    .navigationTitle("Appearance")
    .settingsFullProbeGeometry(enabled: store.recordsSyntheticSettingsGeometry, screen: .appearance)
    .accessibilityIdentifier("screen.appearance")
    .opaqueNavigationBarOnModernIOS()
  }
}

struct SettingsAppearanceSection: View {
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
      Text("Appearance").foregroundStyle(RaiunTheme.mutedText).settingsProbeGeometry("Appearance")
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
            .foregroundStyle(RaiunTheme.accent)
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
  var body: some View {
    Section {
      LabeledContent("App") {
        Text("Raiun for iOS")
          .font(.body)
          .foregroundStyle(RaiunTheme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
          .settingsProbeGeometry("App value")
      }
      .settingsProbeGeometry("App row")

      Text("An independent OpenCloud client.")
        .font(.body)
        .foregroundStyle(RaiunTheme.mutedText)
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
        .foregroundStyle(RaiunTheme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
        .settingsProbeGeometry("License")
    } header: {
      Text("About")
        .font(.body)
        .foregroundStyle(RaiunTheme.mutedText)
        .fixedSize(horizontal: false, vertical: true)
        .settingsProbeGeometry("About")
    }
  }
}
