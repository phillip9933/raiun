import RaiunCore
import SwiftUI

extension AccountAccent {
  var label: LocalizedStringKey {
    switch self {
    case .teal: "Teal"
    case .jade: "Jade"
    case .purple: "Purple"
    case .rose: "Rose"
    case .amber: "Amber"
    case .blue: "Blue"
    case .forest: "Forest green"
    case .plum: "Plum"
    }
  }

  var indicator: Color {
    let hex: UInt32 =
      switch self {
      case .teal: 0x00677F
      case .jade: 0x267A68
      case .purple: 0x7057A5
      case .rose: 0xA94F6D
      case .amber: 0x9A6416
      case .blue: 0x345B9E
      case .forest: 0x34634D
      case .plum: 0x843E75
      }
    return Color(
      uiColor: UIColor { traits in
        let white: CGFloat = traits.userInterfaceStyle == .dark ? 0.35 : 0
        return UIColor(
          red: CGFloat((hex >> 16) & 0xFF) / 255 * (1 - white) + white,
          green: CGFloat((hex >> 8) & 0xFF) / 255 * (1 - white) + white,
          blue: CGFloat(hex & 0xFF) / 255 * (1 - white) + white,
          alpha: 1)
      })
  }
}

struct AccountAccentView: View {
  @Environment(\.raiunTheme) private var theme
  let account: SavedAccount
  let onSave: (AccountAccent?) throws -> Void
  @Environment(\.dismiss) private var dismiss
  @Environment(\.dynamicTypeSize) private var textSize
  @State private var choice: AccountAccent?
  @State private var saveFailed = false

  init(
    account: SavedAccount, choice: AccountAccent?, onSave: @escaping (AccountAccent?) throws -> Void
  ) {
    self.account = account
    self.onSave = onSave
    _choice = State(initialValue: choice)
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          Text("This setting changes the account color on this device.")
            .font(.subheadline).foregroundStyle(theme.mutedText)
            .fixedSize(horizontal: false, vertical: true)
          if let host = account.server.host {
            Text(verbatim: host)
              .font(.caption).foregroundStyle(theme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityLabel("Server: \(host)")
          }
          let layout =
            textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
          layout {
            preview("Light", style: .light)
            preview("Dark", style: .dark)
          }
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("account-color.previews")
        }
        Section {
          Picker("Account color", selection: $choice) {
            option("Automatic", accent: .automatic(for: account.id)).tag(nil as AccountAccent?)
            ForEach(AccountAccent.allCases, id: \.self) { accent in
              option(accent.label, accent: accent).tag(Optional(accent))
            }
          }.pickerStyle(.inline)
        }
      }
      .navigationTitle("Account color")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            do {
              try onSave(choice)
              dismiss()
            } catch { saveFailed = true }
          }
        }
      }
      .alert("Could not save the account color", isPresented: $saveFailed) {
        Button("OK", role: .cancel) {}
      } message: {
        Text("Check that the account is still available, then try again.")
      }
    }
  }

  private func preview(_ title: LocalizedStringKey, style: UIUserInterfaceStyle) -> some View {
    let traits = UITraitCollection(userInterfaceStyle: style)
    let accent = choice ?? .automatic(for: account.id)
    let marker = Color(uiColor: UIColor(accent.indicator).resolvedColor(with: traits))
    let background = Color(uiColor: UIColor(theme.surface).resolvedColor(with: traits))
    let label = Color(uiColor: UIColor.label.resolvedColor(with: traits))
    let divider = Color(uiColor: UIColor(theme.divider).resolvedColor(with: traits))
    return VStack(alignment: .leading, spacing: 8) {
      Text(title).font(.caption.weight(.semibold))
        .accessibilityAddTraits(.isHeader)
      Text(verbatim: account.displayName.first.map { String($0).uppercased() } ?? "?")
        .font(.headline).foregroundStyle(marker)
        .padding(8).frame(minWidth: 36, minHeight: 36)
        .background(marker.opacity(0.10), in: Circle())
        .overlay { Circle().strokeBorder(marker) }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityHidden(true)
      Text(verbatim: account.displayName)
        .font(.caption).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .foregroundStyle(label)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .padding(10)
    .background(background, in: RoundedRectangle(cornerRadius: 10))
    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(divider) }
  }

  private func option(_ label: LocalizedStringKey, accent: AccountAccent) -> some View {
    Label {
      Text(label)
    } icon: {
      Image(systemName: "circle.fill").foregroundStyle(accent.indicator)
        .accessibilityHidden(true)
    }
  }
}
