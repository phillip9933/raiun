import Foundation
import RaiunCore
import SwiftUI

struct PublicLinkCreateView: View {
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
  @State private var formIsVisible = false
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
      ScrollViewReader { proxy in
        Form {
          Section {
            detail("Account", value: context.session.account.displayName)
            detail(
              "Server",
              value: context.session.account.server.host
                ?? context.session.account.server.absoluteString)
            detail("Space", value: context.space.name)
            detail("Item", value: context.item.name)
          } header: {
            caption("Item")
          }
          Section {
            VStack(alignment: .leading, spacing: 4) {
              Text("Link name").font(.caption).foregroundStyle(RaiunTheme.mutedText)
              TextField(
                "Optional", text: $label,
                prompt: Text("Optional").foregroundStyle(RaiunTheme.mutedText)
              )
              .textInputAutocapitalization(.sentences).autocorrectionDisabled()
              .focused($focused, equals: .label).submitLabel(.next)
              .onSubmit {
                #if DEBUG
                  recordDraftProbe(.nameSubmitted)
                #endif
                focused = .password
              }
              .accessibilityIdentifier("public-link-create.label")
              .accessibilityLabel("Link name, optional")
            }
            .id(Field.label)
            .passwordProbeFrame("labelRow", enabled: passwordProbeEnabled)
            VStack(alignment: .leading, spacing: 4) {
              Text("Password").font(.caption).foregroundStyle(RaiunTheme.mutedText)
              SecureField(
                "Required", text: $password,
                prompt: Text("Required").foregroundStyle(RaiunTheme.mutedText)
              )
              .textInputAutocapitalization(.never).autocorrectionDisabled()
              .focused($focused, equals: .password).submitLabel(.done)
              .onSubmit {
                #if DEBUG
                  recordDraftProbe(.passwordSubmitted)
                #endif
                focused = nil
              }
              .privacySensitive()
              .accessibilityIdentifier("public-link-create.password")
              .accessibilityLabel("Password, required")
              .passwordProbeFrame("passwordField", enabled: passwordProbeEnabled)
            }
            .id(Field.password)
            .passwordProbeFrame("passwordRow", enabled: passwordProbeEnabled)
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
                    ? "An expiration date is required. Dates use UTC." : "Expiration dates use UTC."
                )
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
        .passwordProbeFrame("form", enabled: passwordProbeEnabled)
        .onGeometryChange(for: CGSize.self) { geometry in
          geometry.size
        } action: { size in
          // Keyboard presentation can shrink the viewport after focus scrolling.
          // Observe its size, not row positions changed by the scroll itself.
          guard formIsVisible, !busy, size.width > 0, size.height > 0,
            let field = focused
          else { return }
          #if DEBUG
            if passwordProbeEnabled { PasswordLayoutTrace.shared.record(.viewportScrollRequested) }
          #endif
          proxy.scrollTo(field, anchor: .center)
          #if DEBUG
            if passwordProbeEnabled { PasswordLayoutTrace.shared.record(.scrollReturned) }
          #endif
        }
        .navigationTitle("Create public link")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: focused) { _, field in
          #if DEBUG
            if passwordProbeEnabled {
              PasswordLayoutTrace.shared.focusChanged(
                field == .label ? 1 : (field == .password ? 2 : 0))
            }
          #endif
          guard !busy, let field else { return }
          #if DEBUG
            if passwordProbeEnabled { PasswordLayoutTrace.shared.record(.scrollRequested) }
          #endif
          proxy.scrollTo(field, anchor: .center)
          #if DEBUG
            if passwordProbeEnabled { PasswordLayoutTrace.shared.record(.scrollReturned) }
          #endif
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
          ToolbarItem(placement: .confirmationAction) {
            Button {
              submit()
            } label: {
              Text("Create").font(.body).fixedSize()
                .foregroundStyle(
                  busy || validationMessage != nil ? RaiunTheme.mutedText : RaiunTheme.accent)
            }
            .buttonStyle(.plain)
            .disabled(busy || validationMessage != nil)
            .accessibilityIdentifier("public-link-create.submit")
          }
          ToolbarItemGroup(placement: .keyboard) {
            Spacer()
            Button("Done") { focused = nil }
              .passwordProbeFrame("keyboardDone", enabled: passwordProbeEnabled)
          }
        }
        .onChange(of: context.id) { _, _ in
          password = ""
          focused = nil
        }
        .onAppear { formIsVisible = true }
        .onDisappear {
          formIsVisible = false
          password = ""
          focused = nil
        }
      }
      .passwordProbeFrame("reader", enabled: passwordProbeEnabled)
      .passwordLayoutProbe(enabled: passwordProbeEnabled)
      .publicLinkDraftProbe(matches: syntheticDraftMatches)
    }
  }

  private var passwordProbeEnabled: Bool {
    #if DEBUG
      PublicLinksUITestFixture.enabled
        && ProcessInfo.processInfo.arguments.contains("--ui-password-layout-probe")
        && context.session.account == UITestFiles.account
        && context.space == UITestFiles.space && context.item == UITestFiles.items[2]
    #else
      false
    #endif
  }

  private var syntheticDraftMatches: (name: Bool, password: Bool, passwordIsEmpty: Bool)? {
    #if DEBUG
      guard
        PublicLinksUITestFixture.allowsDraftProbe(
          account: context.session.account, space: context.space, item: context.item)
      else { return nil }
      return (
        label == PublicLinksUITestFixture.expectedCreatedName,
        password == PublicLinksUITestFixture.expectedCreatedPassword,
        password.isEmpty
      )
    #else
      nil
    #endif
  }

  #if DEBUG
    private func recordDraftProbe(_ stage: PublicLinkDraftTrace.Stage) {
      guard let matches = syntheticDraftMatches else { return }
      PublicLinkDraftTrace.shared.record(
        stage,
        comparison: PublicLinkDraftComparison(
          nameMatchesExpected: matches.name, passwordMatchesExpected: matches.password,
          passwordIsEmpty: matches.passwordIsEmpty))
    }
  #endif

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
      Text(title).font(.caption).foregroundStyle(RaiunTheme.mutedText)
      Text(value).font(.body).fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel(title == "Server" ? "Server: \(value)" : value)
    }
  }

  private func caption(_ value: String) -> some View {
    Text(value).font(.caption).foregroundStyle(RaiunTheme.mutedText)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func hasControls(_ value: String) -> Bool {
    value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
  }

  private func submit() {
    #if DEBUG
      recordDraftProbe(.createRequested)
    #endif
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
    #if DEBUG
      recordDraftProbe(.draftPrepared)
    #endif
    password = ""
    focused = nil
    onCreate(draft)
  }
}
