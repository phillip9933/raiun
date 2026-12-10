import Foundation
import RaiunCore
import SwiftUI

struct PublicLinkCreateView: View {
  @Environment(\.raiunTheme) private var theme
  let context: ItemSharingContext
  let capabilities: ItemSharingCapabilities
  let busy: Bool
  let onCreate: (PublicLinkDraft) -> Void
  let onCancel: () -> Void
  @State private var label = ""
  @State private var password = ""
  @State private var expirationEnabled = false
  @State private var expirationDate: Date
  @State private var showValidation = false
  @FocusState private var focused: Field?

  private enum Field: Hashable { case label, password }
  private static var utc: TimeZone { TimeZone(secondsFromGMT: 0)! }
  private static var calendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = utc
    return calendar
  }
  private static var tomorrow: Date {
    calendar.startOfDay(for: Date()).addingTimeInterval(86_400)
  }
  private static var lastExpiration: Date {
    calendar.date(from: DateComponents(year: 9_999, month: 12, day: 31)) ?? .distantFuture
  }

  init(
    context: ItemSharingContext, capabilities: ItemSharingCapabilities, busy: Bool,
    onCreate: @escaping (PublicLinkDraft) -> Void, onCancel: @escaping () -> Void
  ) {
    self.context = context
    self.capabilities = capabilities
    self.busy = busy
    self.onCreate = onCreate
    self.onCancel = onCancel
    _expirationDate = State(initialValue: Self.tomorrow)
  }

  private var usesExpiration: Bool {
    capabilities.publicLinkExpirationEnforced || expirationEnabled
  }
  private var maximumExpiration: Date? {
    guard capabilities.publicLinkExpirationEnforced,
      let days = capabilities.publicLinkExpirationDays, days > 0
    else { return nil }
    return Self.calendar.date(
      byAdding: .day, value: days, to: Self.calendar.startOfDay(for: Date())
    )
    .map { min($0, Self.lastExpiration) }
  }

  private var validationMessage: String? {
    guard capabilities.sharingEnabled, capabilities.publicLinksEnabled,
      capabilities.publicLinkPasswordSupported
    else {
      return "This server does not support password-protected public links."
    }
    guard label.utf8.count <= 256 else { return "Choose a shorter link name." }
    guard !hasControls(label) else { return "Enter the link name on one line." }
    guard !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return "Enter a password for the link."
    }
    guard password.utf8.count <= 4_096 else { return "Choose a shorter password." }
    guard !hasControls(password) else { return "Enter the password on one line." }
    guard !usesExpiration || capabilities.publicLinkExpirationSupported else {
      return "This server’s expiration settings could not be used. Refresh Sharing and try again."
    }
    if usesExpiration {
      if capabilities.publicLinkExpirationEnforced,
        let days = capabilities.publicLinkExpirationDays, days > 0, maximumExpiration == nil
      {
        return "This server’s expiration settings could not be used. Refresh Sharing and try again."
      }
      let day = Self.calendar.startOfDay(for: expirationDate)
      guard day >= Self.tomorrow, Self.calendar.component(.year, from: day) <= 9_999 else {
        return "Choose a future expiration date."
      }
      if let maximumExpiration, day > maximumExpiration {
        return "Choose an earlier date within the server’s allowed lifetime."
      }
    }
    return nil
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          VStack(alignment: .leading, spacing: 8) {
            detail("Account", value: context.session.account.displayName)
            detail(
              "Server",
              value: context.session.account.server.host
                ?? context.session.account.server.absoluteString)
            detail("Space", value: context.space.name)
            detail("Item", value: context.item.name)
          }
        } header: {
          caption("Item")
        }
        Section {
          VStack(alignment: .leading, spacing: 4) {
            Text("Link name").font(.caption).foregroundStyle(theme.mutedText)
            TextField(
              "Optional", text: $label,
              prompt: Text("Optional").foregroundStyle(theme.mutedText)
            )
            .textInputAutocapitalization(.sentences).autocorrectionDisabled()
            .focused($focused, equals: .label).submitLabel(.next)
            .onSubmit { focused = .password }
            .accessibilityIdentifier("public-link-create.label")
            .accessibilityLabel("Link name, optional")
          }
          VStack(alignment: .leading, spacing: 4) {
            Text("Password").font(.caption).foregroundStyle(theme.mutedText)
            SecureField(
              "Required", text: $password,
              prompt: Text("Required").foregroundStyle(theme.mutedText)
            )
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .focused($focused, equals: .password).submitLabel(.done)
            .onSubmit { focused = nil }
            .privacySensitive()
            .accessibilityIdentifier("public-link-create.password")
            .accessibilityLabel("Password, required")
          }
        } header: {
          caption("Public link")
        } footer: {
          caption("A password is required to open this link.")
        }
        .disabled(busy)
        if capabilities.publicLinkExpirationSupported {
          Section {
            if !capabilities.publicLinkExpirationEnforced {
              Toggle(isOn: $expirationEnabled) {
                Text("Set expiration date").font(.body)
                  .fixedSize(horizontal: false, vertical: true)
              }
              .accessibilityIdentifier("public-link-create.expiration-enabled")
            }
            if usesExpiration { expirationPicker }
          } header: {
            caption("Expiration")
          } footer: {
            if capabilities.publicLinkExpirationEnforced,
              let days = capabilities.publicLinkExpirationDays, days > 0
            {
              caption("An expiration date within \(days) days is required. Dates use UTC.")
            } else {
              caption(
                capabilities.publicLinkExpirationEnforced
                  ? "An expiration date is required. Dates use UTC." : "Expiration dates use UTC.")
            }
          }
          .disabled(busy)
        }
        Section {
          Label("Can view", systemImage: "eye")
        } footer: {
          caption("The link allows viewing and downloading this item.")
        }
        if !busy, let message = validationMessage, showValidation || !password.isEmpty {
          Section { Label(message, systemImage: "exclamationmark.triangle") }
            .accessibilityIdentifier("public-link-create.validation")
        }
        if busy { ProgressView("Creating public link…") }
      }
      .navigationTitle("Create public link")
      .navigationBarTitleDisplayMode(.inline)
      .scrollDismissesKeyboard(.interactively)
      .safeAreaInset(edge: .bottom) {
        Button("Create", action: submit)
          .buttonStyle(PublicLinkSubmitStyle())
          .disabled(busy || validationMessage != nil)
          .accessibilityIdentifier("public-link-create.submit")
          .padding(.horizontal)
          .padding(.vertical, 8)
          .background(Color(uiColor: .systemBackground))
      }
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button {
            password = ""
            focused = nil
            onCancel()
          } label: {
            Text("Cancel").font(.body).fixedSize()
          }.accessibilityIdentifier("public-link-create.cancel")
        }
        ToolbarItemGroup(placement: .keyboard) {
          Spacer()
          Button("Done") { focused = nil }
            .accessibilityIdentifier("public-link-create.keyboard-done")
        }
      }
      .onChange(of: context.id) { _, _ in
        password = ""
        focused = nil
      }
      .onDisappear {
        password = ""
        focused = nil
      }
    }
  }

  @ViewBuilder private var expirationPicker: some View {
    let minimum = Self.tomorrow
    if let maximumExpiration, maximumExpiration >= minimum {
      DatePicker(
        "Expires on", selection: $expirationDate, in: minimum...maximumExpiration,
        displayedComponents: .date
      )
      .environment(\.calendar, Self.calendar).environment(\.timeZone, Self.utc)
      .accessibilityIdentifier("public-link-create.expiration")
    } else {
      DatePicker(
        "Expires on", selection: $expirationDate, in: minimum...Self.lastExpiration,
        displayedComponents: .date
      )
      .environment(\.calendar, Self.calendar).environment(\.timeZone, Self.utc)
      .accessibilityIdentifier("public-link-create.expiration")
    }
  }

  private func detail(_ title: String, value: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title).font(.caption).foregroundStyle(theme.mutedText)
      Text(value).font(.body).fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel(title == "Server" ? "Server: \(value)" : value)
    }
  }

  private func caption(_ value: String) -> some View {
    Text(value).font(.caption).foregroundStyle(theme.mutedText)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func hasControls(_ value: String) -> Bool {
    value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
  }

  private func submit() {
    showValidation = true
    guard !busy, validationMessage == nil else { return }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Self.calendar
    formatter.timeZone = Self.utc
    formatter.dateFormat = "yyyy-MM-dd"
    let draft = PublicLinkDraft(
      label: label, password: password,
      expiryString: usesExpiration ? formatter.string(from: expirationDate) : nil)
    password = ""
    focused = nil
    onCreate(draft)
  }
}

private struct PublicLinkSubmitStyle: ButtonStyle {
  @Environment(\.isEnabled) private var isEnabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.body.weight(.semibold))
      .foregroundStyle(Color(uiColor: isEnabled ? .systemBackground : .label))
      .fixedSize(horizontal: false, vertical: true)
      .padding(.vertical, 10)
      .frame(maxWidth: .infinity, minHeight: 44)
      .background(Color(uiColor: isEnabled ? .label : .systemBackground), in: Capsule())
      .overlay {
        if !isEnabled { Capsule().strokeBorder(Color(uiColor: .separator), lineWidth: 1) }
      }
      .contentShape(Capsule())
      .opacity(configuration.isPressed ? 0.8 : 1)
  }
}
