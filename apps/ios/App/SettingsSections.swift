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

struct SettingsAppearanceSection: View {
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Binding var appearance: String
  @AppStorage(FileListAppearance.dividersKey)
  private var showFileRowDividers = FileListAppearance.dividersDefault

  var body: some View {
    Section {
      Text("Theme").font(.body)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("settings.appearance")
        .settingsProbeGeometry("Theme")
      choice("System", value: "system", probe: "System")
      choice("Light", value: "light", probe: "Light")
      choice("Dark", value: "dark", probe: "Dark")
      Toggle(isOn: $showFileRowDividers) {
        Text("Show file row dividers")
          .fixedSize(horizontal: false, vertical: true)
          .settingsProbeGeometry("File row dividers label")
      }
      .accessibilityIdentifier("settings.file-row-dividers")
      .settingsProbeGeometry("File row dividers switch")
      NavigationLink {
        BrowserFileDisplaySettings()
      } label: {
        Text("File list display").fixedSize(horizontal: false, vertical: true)
      }
      .accessibilityIdentifier("settings.file-display")
      if UIDevice.current.userInterfaceIdiom != .pad || horizontalSizeClass != .regular {
        NavigationLink {
          CompactTabOrderSettings()
        } label: {
          Text("Tab order").fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("settings.tab-order")
      }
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
