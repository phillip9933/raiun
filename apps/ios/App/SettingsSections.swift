import RaiunCore
import SwiftUI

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

struct SettingsAppearanceSection: View {
  @Binding var appearance: String

  var body: some View {
    Section {
      Picker(selection: $appearance) {
        Text("System").settingsProbeGeometry("System").tag("system")
        Text("Light").settingsProbeGeometry("Light").tag("light")
        Text("Dark").settingsProbeGeometry("Dark").tag("dark")
      } label: {
        Text("Theme").font(.body)
          .fixedSize(horizontal: false, vertical: true)
          .settingsProbeGeometry("Theme")
      }
      .pickerStyle(.inline)
      .accessibilityIdentifier("settings.appearance")
      .settingsProbeGeometry("Theme picker")
    } header: {
      Text("Appearance").foregroundStyle(RaiunTheme.mutedText).settingsProbeGeometry("Appearance")
    }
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
