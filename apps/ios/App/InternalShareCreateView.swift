import Foundation
import RaiunCore
import SwiftUI

struct InternalShareCreateView: View {
  let context: ItemSharingContext
  @ObservedObject var controller: InternalSharingController
  let services: InternalSharingServices
  let onCreate: (Int) -> Void
  let onCancel: () -> Void
  @State private var permissions = 1
  @FocusState private var queryFocused: Bool
  @ScaledMetric(relativeTo: .body) private var queryLineMinimum = 24

  private var available: Bool { services.current() }
  private var ready: Bool {
    available && services.canBegin() && !controller.busy && !controller.needsRefresh
  }
  private var queryReady: Bool {
    let query = controller.query
    return query.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count >= 2
      && query.utf8.count <= 4_096
      && !query.unicodeScalars.contains {
        CharacterSet.controlCharacters.union(.newlines).contains($0)
      }
  }
  private var canCreate: Bool {
    guard ready,
      InternalSharesClient.allowsCreatePermissions(permissions, forFolder: context.item.isFolder),
      let page = controller.page, let selection = controller.selection,
      selection.context.id == page.context.id
    else { return false }
    return page.recipients.contains {
      $0.key == selection.key && $0.context.id == page.context.id
    }
  }

  var body: some View {
    NavigationStack {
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
        searchSection
        statusSection
        recipientsSection
        Section {
          if let selection = controller.selection {
            detail("Selected \(kind(selection))", value: selection.label)
            detail("Recipient ID", value: selection.id)
              .accessibilityIdentifier("internal-share-create.selection")
          } else {
            Text("Choose a person or group from the search results.")
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("internal-share-create.no-selection")
          }
        } header: {
          caption("New share")
        }
        permissionSection
      }
      .font(.body)
      .navigationTitle("Share with people")
      .navigationBarTitleDisplayMode(.inline)
      .scrollDismissesKeyboard(.interactively)
      .safeAreaInset(edge: .bottom) { actions }
      .toolbar {
        ToolbarItemGroup(placement: .keyboard) {
          Spacer()
          Button("Done") { queryFocused = false }
        }
      }
      // The parent owns operation cancellation and dismissal. In particular,
      // covering or dismissing this form must not clear a committed selection.
      .onDisappear { queryFocused = false }
      .onChange(of: available) { _, current in
        if !current { queryFocused = false }
      }
    }
  }

  private var permissionSection: some View {
    Section {
      Text("Can view and download")
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("internal-share-create.permissions")
      permissionToggle("Can edit", bit: 2, identifier: "edit")
      if context.item.isFolder {
        permissionToggle("Can add files", bit: 4, identifier: "add")
        permissionToggle("Can delete", bit: 8, identifier: "delete")
      }
      permissionToggle("Can share", bit: 16, identifier: "share")
    } header: {
      Text("Permissions")
    } footer: {
      Text("Other shares and Space membership can provide additional access.")
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private func permissionToggle(
    _ title: LocalizedStringKey, bit: Int, identifier: String
  ) -> some View {
    Toggle(
      title,
      isOn: Binding(
        get: { permissions & bit != 0 },
        set: { enabled in
          guard ready else { return }
          permissions = enabled ? permissions | bit : permissions & ~bit
        }))
    .disabled(!ready)
    .accessibilityIdentifier("internal-share-create.permission.\(identifier)")
  }

  private var searchSection: some View {
    Section {
      VStack(alignment: .leading, spacing: 4) {
        caption("Name or recipient ID")
        TextField(
          "Search people and groups",
          text: Binding(get: { controller.query }, set: { controller.setQuery($0) }),
          prompt: Text("Search people and groups").foregroundStyle(RaiunTheme.mutedText)
        )
        .font(.body).fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: queryLineMinimum)
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .submitLabel(.search).focused($queryFocused)
        .onSubmit { search() }
        .disabled(!ready)
        .accessibilityLabel("Search people and groups")
        .accessibilityIdentifier("internal-share-create.query")
      }
      Button {
        search()
      } label: {
        Text("Search").font(.body).foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, minHeight: 48)
      }
      .buttonStyle(.bordered)
      .disabled(!ready || !queryReady)
      .accessibilityIdentifier("internal-share-create.search")
      if !controller.query.isEmpty && !queryReady {
        Text(RecipientSearchError.invalidQuery.localizedDescription)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("internal-share-create.query-validation")
      }
    } header: {
      caption("Find a recipient")
    } footer: {
      caption("Enter at least two characters on one line, then choose Search.")
    }
  }

  @ViewBuilder private var statusSection: some View {
    if !available {
      Section {
        Text(AccountSharingError.unavailable.localizedDescription)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("internal-share-create.unavailable")
      }
    } else if controller.needsRefresh {
      Section {
        Text("Close this form and refresh Sharing before another action.")
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("internal-share-create.recovery")
      }
    } else if !services.canBegin() && !controller.busy {
      Section {
        Text("Sharing is not ready for this action. Close this form and check Sharing again.")
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("internal-share-create.not-ready")
      }
    }
    if controller.busy {
      Section {
        ProgressView("Checking sharing…")
          .accessibilityIdentifier("internal-share-create.busy")
      }
    }
    if let notice = controller.notice {
      Section {
        Text(notice).fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("internal-share-create.notice")
      }
    }
  }

  private var recipientsSection: some View {
    Section {
      if let page = controller.page {
        if page.recipients.isEmpty {
          Text("No matches on this page. Refine your search.")
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("internal-share-create.empty")
        }
        ForEach(page.recipients, id: \.key) { recipient in
          recipientRow(recipient)
        }
      } else if !controller.busy {
        Text("Search the server directory to choose a person or group.")
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("internal-share-create.initial")
      }
    } header: {
      caption("Recipients")
    } footer: {
      caption("Only the first page is searched. Refine your search to find other recipients.")
        .accessibilityIdentifier("internal-share-create.coverage")
    }
  }

  private func recipientRow(_ recipient: ShareRecipient) -> some View {
    let selected =
      controller.selection?.key == recipient.key
      && controller.selection?.context.id == recipient.context.id
    return Button {
      guard ready else { return }
      queryFocused = false
      controller.select(recipient)
    } label: {
      HStack(alignment: .top, spacing: 8) {
        VStack(alignment: .leading, spacing: 4) {
          Text(recipient.label).font(.body).foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
          caption(kind(recipient).capitalized)
          caption("Recipient ID: \(recipient.id)")
          if let additional = recipient.additionalInfo, !additional.isEmpty {
            caption(additional)
          }
        }
        Spacer(minLength: 0)
        if selected {
          Image(systemName: "checkmark").foregroundStyle(.primary).accessibilityHidden(true)
        }
      }
      .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
    }
    .disabled(!ready)
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityIdentifier("internal-share-create.recipient")
  }

  private var actions: some View {
    VStack(spacing: 8) {
      Button {
        guard canCreate else { return }
        queryFocused = false
        onCreate(permissions)
      } label: {
        Text("Create share").font(.body).foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, minHeight: 48)
      }
      .buttonStyle(.bordered)
      .disabled(!canCreate)
      .accessibilityIdentifier("internal-share-create.submit")
      Button {
        queryFocused = false
        controller.cancel()
        onCancel()
      } label: {
        Text("Cancel").font(.body).foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, minHeight: 48)
      }
      .buttonStyle(.bordered)
      .accessibilityIdentifier("internal-share-create.cancel")
    }
    .padding()
    .background(.bar)
  }

  private func detail(_ title: String, value: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      caption(title)
      Text(value).font(.body).fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel(title == "Server" ? "Server: \(value)" : value)
    }
  }

  private func caption(_ value: String) -> some View {
    Text(value).font(.caption).foregroundStyle(RaiunTheme.mutedText)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func kind(_ recipient: ShareRecipient) -> String {
    recipient.kind == .user ? "person" : "group"
  }

  private func search() {
    guard ready, queryReady else { return }
    queryFocused = false
    controller.search(using: services)
  }
}
