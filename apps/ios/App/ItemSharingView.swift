import Foundation
import RaiunCore
import SwiftUI

struct ItemSharingView: View {
  let context: ItemSharingContext
  @EnvironmentObject private var store: AppStore
  var body: some View {
    ItemSharingContent(context: context, guestCreate: store.guestInvitations)
  }
}

private struct ItemSharingContent: View {
  @Environment(\.raiunTheme) private var theme
  let context: ItemSharingContext
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var inspection: ItemSharingInspection?
  @State private var loading = false
  @State private var failure: (message: String, canRetry: Bool)?
  @State private var retryCount = 0
  @State private var requestID = UUID()
  @StateObject private var links = PublicLinksController()
  @StateObject private var internalSharing: InternalSharingController
  @StateObject private var guests = GuestPermissionsController()
  @ObservedObject private var guestCreate: GuestInvitationCreateController
  @ObservedObject private var guestManagement: GuestPermissionManagementController
  @State private var creatingLink = false
  @State private var creatingInternalShare = false
  @State private var revokingShare: ItemShareRow?
  @State private var permissionEdit: PermissionEdit?
  @State private var guestForm: GuestInvitationFormContext?

  private struct PermissionEdit: Identifiable {
    let id = UUID()
    let row: ItemShareRow
    let permissions: Int
    let scene: AppLockSceneState.ID
  }

  init(context: ItemSharingContext, guestCreate: GuestInvitationCreateController) {
    self.context = context
    self.guestCreate = guestCreate
    self.guestManagement = guestCreate.management
    _internalSharing = StateObject(wrappedValue: InternalSharingController(context: context))
  }

  private var available: Bool { store.sharingContextIsCurrent(context) }

  var body: some View {
    NavigationStack {
      List {
        Section {
          Text(context.item.name).font(.headline).fixedSize(horizontal: false, vertical: true)
          Text(context.session.account.displayName).font(.body)
            .fixedSize(horizontal: false, vertical: true)
          Text(context.session.account.server.host ?? "").font(.caption)
            .foregroundStyle(theme.mutedText).fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("Server: \(context.session.account.server.host ?? "")")
          LabeledContent("Space", value: context.space.name)
        }
        if !available {
          Text(AccountSharingError.unavailable.localizedDescription)
        } else {
          if loading { ProgressView("Checking sharing…") }
          if let failure {
            Section {
              HStack(alignment: .firstTextBaseline) {
                Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                Text(failure.message).font(.body).fixedSize(horizontal: false, vertical: true)
                  .accessibilityIdentifier("sharing.error")
              }
              if failure.canRetry {
                Button {
                  retryCount += 1
                } label: {
                  Text("Try again").font(.body).fixedSize(horizontal: false, vertical: true)
                }.disabled(loading || links.busy || internalSharing.busy)
              }
            }
          }
          if let inspection {
            publicLinkStatus(inspection)
            internalSharingStatus(inspection)
            Section {
              if inspection.rows.isEmpty {
                Text("No shares reported for this item.")
                  .accessibilityIdentifier("sharing.empty")
              }
              ForEach(inspection.rows, id: \.key) { row in
                ShareMetadataView(row: row)
                if PublicLinksController.canManage(row, item: inspection.item) {
                  VStack(alignment: .leading, spacing: 8) {
                    Button("Copy link", systemImage: "doc.on.doc") {
                      clearGuestChoices()
                      links.copy(row.id, using: linkServices)
                    }.disabled(actionsUnavailable)
                    if links.copyFeedback?.matches(row.id) == true {
                      Text(PublicLinkCopyFeedback.message).font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("sharing.link-copy-status")
                    }
                  }
                  Button(role: .destructive) {
                    clearGuestChoices()
                    revokingShare = row
                  } label: {
                    Label("Revoke link", systemImage: "link.badge.minus")
                      .foregroundStyle(
                        Color(uiColor: actionsUnavailable ? .secondaryLabel : .label))
                  }.disabled(actionsUnavailable)
                } else if InternalSharingController.canRevoke(row, item: inspection.item) {
                  if InternalSharesClient.canUpdatePermissions(row, for: inspection.item) {
                    Button("Edit share permissions", systemImage: "slider.horizontal.3") {
                      guard scenePhase == .active, let sceneID,
                        store.appLock.sceneIsActive(sceneID),
                        case .recognizedBits(let permissions) = row.permissions
                      else { return }
                      clearGuestChoices()
                      permissionEdit = PermissionEdit(
                        row: row, permissions: permissions, scene: sceneID)
                    }
                    .disabled(actionsUnavailable)
                    .accessibilityIdentifier("sharing.internal-edit")
                  }
                  Button("Revoke share", systemImage: "person.badge.minus", role: .destructive) {
                    clearGuestChoices()
                    revokingShare = row
                  }.disabled(actionsUnavailable)
                }
              }
            } header: {
              sharingCaption("Reported shares")
            } footer: {
              sharingCaption(
                "These shares describe server records. Access can also depend on Space membership and other server rules."
              )
            }
            GuestPermissionsSection(
              controller: guests, supported: inspection.capabilities.guestInvitationsEnabled,
              canBegin: !actionsUnavailable && !creatingLink && !creatingInternalShare
                && revokingShare == nil && guestForm == nil,
              canManage: { guest in
                guestWorkReady && !guests.busy && !guestCreate.busy && !guestManagement.busy
                  && guestForm == nil
                  && !guestCreate.needsRefresh(for: context.id)
                  && guestManagement.canChoose(
                    guest, id: context.id, readID: guests.completedRead?.id)
              },
              onEdit: {
                _ = guestManagement.open(
                  $0, id: context.id, readID: guests.completedRead?.id, revoking: false)
              },
              onRevoke: {
                _ = guestManagement.open(
                  $0, id: context.id, readID: guests.completedRead?.id, revoking: true)
              },
              onLoad: loadGuestPermissions)
            GuestPermissionManagementPanel(
              context: context, controller: guestManagement,
              canBegin: { guestWorkReady && !guests.busy && !guestCreate.busy && guestForm == nil },
              onAccepted: clearGuestChoices)
            if inspection.capabilities.guestInvitationsEnabled { guestInvitationActions }
          }
        }
      }
      .opaqueNavigationBarOnModernIOS()
      .navigationTitle("Sharing")
      .safeAreaInset(edge: .bottom) {
        Button {
          links.cancel()
          internalSharing.cancel()
          guests.invalidate()
          guestCreate.close(presentationID: context.id)
          guestManagement.close(id: context.id)
          dismiss()
        } label: {
          Text("Close").font(.body).fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(uiColor: .label))
        .accessibilityIdentifier("sharing.close")
        .padding()
        .background(.bar)
      }
      .task(id: "\(retryCount):\(available)") { _ = await load() }
      .refreshable {
        if available && !loading && !links.busy && !internalSharing.busy && !guests.busy
          && !guestCreate.busy && !guestManagement.busy
          && !guestManagement.hasForm(id: context.id) && guestForm == nil && permissionEdit == nil
        {
          _ = await load()
        }
      }
      .sheet(isPresented: $creatingLink) {
        if let inspection {
          PublicLinkCreateView(
            context: context, capabilities: inspection.capabilities, busy: links.busy,
            onCreate: { draft in
              creatingLink = false
              links.create(draft, using: linkServices)
            }, onCancel: { creatingLink = false })
        }
      }
      .sheet(
        item: Binding(
          get: { guestForm },
          set: { value in
            if let previous = guestForm, value == nil { guestCreate.dismissForm(previous.id) }
            guestForm = value
          })
      ) { form in
        GuestInvitationCreateView(
          context: form, controller: guestCreate,
          current: {
            guestCreate.formIsCurrent(form) && guests.completedRead?.id == form.readID
              && guestWorkReady && !guests.busy
          }, onSend: { sendGuestInvitation($0, form: form) }, onCancel: closeGuestForm)
      }
      .sheet(
        isPresented: Binding(
          get: { creatingInternalShare },
          set: { presented in
            if creatingInternalShare && !presented { internalSharing.cancel() }
            creatingInternalShare = presented
          })
      ) {
        InternalShareCreateView(
          context: context, controller: internalSharing, services: internalServices,
          onCreate: { permissions in
            creatingInternalShare = false
            internalSharing.create(permissions: permissions, using: internalServices)
          }, onCancel: { creatingInternalShare = false })
      }
      .sheet(item: $permissionEdit) { edit in
        InternalShareEditView(
          context: context, share: edit.row, permissions: edit.permissions,
          current: { editIsCurrent(edit) },
          onSave: { permissions in
            guard editIsCurrent(edit) else { return }
            internalSharing.update(
              edit.row, permissions: permissions, using: internalServices(updatingFrom: edit.scene))
            permissionEdit = nil
          },
          onCancel: { permissionEdit = nil })
      }
      .confirmationDialog(
        revokingShare?.kind == .publicLink ? "Revoke this public link?" : "Revoke this share?",
        isPresented: Binding(get: { revokingShare != nil }, set: { if !$0 { revokingShare = nil } })
      ) {
        Button(
          revokingShare?.kind == .publicLink ? "Revoke link" : "Revoke share", role: .destructive
        ) {
          if let row = revokingShare {
            revokingShare = nil
            if row.kind == .publicLink {
              links.revoke(row.id, using: linkServices)
            } else {
              internalSharing.revoke(row, using: internalServices)
            }
          }
        }
      } message: {
        Text(
          "This removes the selected share for “\(context.item.name)”. Other shares and Space membership are unchanged."
        )
      }
      .onChange(of: available) { _, current in
        if !current {
          creatingLink = false
          creatingInternalShare = false
          revokingShare = nil
          permissionEdit = nil
          links.invalidate()
          internalSharing.invalidate()
          guests.invalidate()
          closeGuestForm()
          guestCreate.close(presentationID: context.id)
          guestManagement.close(id: context.id)
        }
      }
      .onDisappear {
        // A child form can cover this sheet on compact layouts. It has no active
        // operation until explicit confirmation; account invalidation closes both views.
        if !creatingLink && !creatingInternalShare && guestForm == nil && permissionEdit == nil
          && !guestManagement.hasForm(id: context.id)
        {
          links.invalidate()
          internalSharing.invalidate()
          guests.invalidate()
          guestCreate.close(presentationID: context.id)
          guestManagement.close(id: context.id)
        }
      }
      .onChange(of: scenePhase) { _, phase in
        if phase != .active {
          permissionEdit = nil
          closeGuestForm()
          guests.invalidate()
          guestCreate.close(presentationID: context.id)
          guestManagement.close(id: context.id)
        }
      }
    }
  }

  private func editIsCurrent(_ edit: PermissionEdit) -> Bool {
    permissionEdit?.id == edit.id && available && !actionsUnavailable
      && scenePhase == .active && sceneID == edit.scene && store.appLock.sceneIsActive(edit.scene)
  }

  private var actionsUnavailable: Bool {
    !available || loading || links.busy || links.needsRefresh
      || internalSharing.busy || internalSharing.needsRefresh || guests.busy || guestCreate.busy
      || guestForm != nil || guestManagement.busy || guestManagement.hasForm(id: context.id)
      || failure != nil
  }

  private var linkServices: PublicLinkServices {
    let services = store.publicLinkServices(context: context, refresh: { await load() })
    return PublicLinkServices(
      current: {
        services.current() && !internalSharing.busy && !internalSharing.needsRefresh
          && !guests.busy && !guestCreate.busy && !guestManagement.busy
      },
      create: services.create, retrieve: services.retrieve, revoke: services.revoke,
      refresh: services.refresh, copy: services.copy)
  }

  private var internalServices: InternalSharingServices { internalServices(updatingFrom: nil) }

  private func internalServices(updatingFrom scene: AppLockSceneState.ID?)
    -> InternalSharingServices
  {
    InternalSharingServices(
      current: {
        store.sharingContextIsCurrent(context) && scene.map(store.appLock.sceneIsActive) != false
      },
      canBegin: {
        !loading && failure == nil && !links.busy && !links.needsRefresh && !guests.busy
          && !guestCreate.busy && !guestManagement.busy
      },
      search: { try await store.searchShareRecipients(query: $0, context: context) },
      create: { recipient, permissions, selectionContext in
        try await store.createInternalShare(
          recipient, permissions: permissions, recipientContext: selectionContext, context: context)
      },
      update: { row, permissions in
        guard let scene else { throw AccountSharingError.unavailable }
        return try await store.updateInternalShare(
          row, permissions: permissions, context: context, from: scene)
      },
      revoke: { try await store.revokeInternalShare($0, context: context) },
      refresh: { await load() })
  }

  @ViewBuilder
  private func internalSharingStatus(_ inspection: ItemSharingInspection) -> some View {
    Section {
      if let notice = internalSharing.notice {
        Text(notice).font(.body).fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("sharing.internal-status")
      }
      if internalSharing.busy {
        ProgressView("Checking sharing…")
        Button("Cancel operation", role: .cancel) { internalSharing.cancel() }
      }
      if internalSharing.needsRefresh {
        Button("Refresh sharing") { retryCount += 1 }
          .disabled(loading || links.busy || internalSharing.busy)
      }
      if inspection.capabilities.sharingEnabled {
        Button {
          clearGuestChoices()
          creatingInternalShare = true
        } label: {
          Text("Share with people").font(.body).fixedSize(horizontal: false, vertical: true)
        }
        .disabled(actionsUnavailable)
        .accessibilityIdentifier("sharing.internal-create")
      }
    } header: {
      sharingCaption("People and groups")
    }
  }

  @ViewBuilder
  private func publicLinkStatus(_ inspection: ItemSharingInspection) -> some View {
    Section {
      if let notice = links.notice,
        !inspection.rows.contains(where: {
          PublicLinksController.canManage($0, item: inspection.item)
            && links.copyFeedback?.matches($0.id) == true
        })
      {
        Text(notice).fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("sharing.link-status")
      }
      if links.busy {
        ProgressView("Checking the public link…")
        Button("Cancel operation", role: .cancel) { links.cancel() }
      }
      if links.needsRefresh {
        Button("Refresh sharing") { retryCount += 1 }
          .disabled(loading || links.busy || internalSharing.busy)
      }
      if inspection.capabilities.sharingEnabled && inspection.capabilities.publicLinksEnabled
        && inspection.capabilities.publicLinkPasswordSupported
      {
        Button {
          clearGuestChoices()
          creatingLink = true
        } label: {
          HStack {
            // The title supplies the action; the icon adds no separate meaning.
            Image(systemName: "link.badge.plus").accessibilityHidden(true)
            Text("Create protected link").font(.body)
              .fixedSize(horizontal: false, vertical: true)
          }
        }.disabled(actionsUnavailable)
      }
    } footer: {
      sharingCaption(
        "New links allow viewing and downloading and require a password. A copied link stays on this device’s clipboard for five minutes."
      )
    }
  }

  private func sharingCaption(_ value: String) -> some View {
    Text(value).font(.caption).foregroundStyle(theme.mutedText)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func load() async -> ItemSharingInspection? {
    guard !Task.isCancelled, !guests.busy else { return nil }
    clearGuestChoices()
    if let captured = store.guestPermissionsContext(for: context) {
      guestCreate.present(using: store.guestPermissionsServices(context: captured))
      guestManagement.present(using: store.guestPermissionsServices(context: captured))
    }
    links.clearCopyFeedback()
    let ticket = UUID()
    requestID = ticket
    failure = nil
    guard available else {
      inspection = nil
      loading = false
      return nil
    }
    loading = true
    defer { if requestID == ticket { loading = false } }
    do {
      let result = try await store.inspectSharing(context: context)
      try Task.checkCancellation()
      guard available, requestID == ticket else { return nil }
      inspection = result
      links.observedRefresh(result)
      internalSharing.observedRefresh(result)
      return result
    } catch is CancellationError {
    } catch {
      guard !Task.isCancelled, available, requestID == ticket else { return nil }
      if let known = error as? AccountSharingError {
        failure = (known.localizedDescription, known != .sampleAccount)
      } else if let known = error as? ItemSharingError {
        failure = (known.localizedDescription, true)
      } else if let known = error as? CloudError {
        failure = (known.localizedDescription, true)
      } else if let known = error as? OAuthSessionError {
        failure = (known.localizedDescription, true)
      } else if error is SearchHydrationError {
        failure = ("This item changed. Refresh its folder and try again.", true)
      } else {
        failure = (
          "Sharing could not be checked. Check your connection and sign-in, then try again.", true
        )
      }
    }
    return nil
  }

  private func loadGuestPermissions() {
    Task {
      let boundary = guestManagement.inventoryBoundary
      if let read = await refreshGuestInventory(boundary: guestCreate.inventoryBoundary) {
        guestCreate.observed(read, presentationID: context.id)
        guestManagement.observed(read, id: context.id, boundary: boundary)
      }
    }
  }

  private func refreshGuestInventory(boundary: UUID, ownMutation: Bool = false) async
    -> GuestInventoryObservation?
  {
    guard let captured = store.guestPermissionsContext(for: context) else {
      guests.invalidate()
      return nil
    }
    let service = store.guestPermissionsServices(context: captured)
    let work = guests.load(
      using: GuestPermissionsServices(
        context: captured, current: service.current,
        canBegin: {
          guestWorkReady && guestForm == nil && !guestManagement.hasForm(id: context.id)
            && !guestManagement.busy && (ownMutation || !guestCreate.busy)
        }, invalidations: service.invalidations, list: service.list), mutationBoundary: boundary)
    guard let work else { return nil }
    await withTaskCancellationHandler {
      await work.value
    } onCancel: {
      work.cancel()
    }
    return guests.completedRead
  }

  private var guestWorkReady: Bool {
    scenePhase == .active && !loading && failure == nil && !links.busy && !links.needsRefresh
      && !internalSharing.busy && !internalSharing.needsRefresh
      && !creatingLink && !creatingInternalShare && revokingShare == nil
  }

  private var guestInvitationActions: some View {
    GuestInvitationActionsSection(
      notice: guestCreate.notice(for: context.id), busy: guestCreate.busy,
      canInvite: guestWorkReady && !guests.busy && !guestManagement.busy
        && !guestManagement.hasForm(id: context.id) && !guestManagement.needsRefresh(id: context.id)
        && guestForm == nil
        && guestCreate.canInvite(presentationID: context.id, readID: guests.completedRead?.id),
      onInvite: {
        guard guestWorkReady, !guests.busy, !guestManagement.busy,
          !guestManagement.hasForm(id: context.id), !guestManagement.needsRefresh(id: context.id),
          guestForm == nil
        else { return }
        guestForm = guestCreate.openForm(
          presentationID: context.id, readID: guests.completedRead?.id)
      },
      onCancel: {
        guestCreate.cancel()
        guests.cancel()
      })
  }

  private func sendGuestInvitation(
    _ draft: GuestInvitationCreateDraft, form: GuestInvitationFormContext
  ) {
    let service = store.guestInvitationCreateServices(
      context: form.source,
      canBegin: {
        guestWorkReady && !guests.busy && !guestManagement.busy
          && !guestManagement.needsRefresh(id: context.id)
      },
      refresh: { await refreshGuestInventory(boundary: $0, ownMutation: true) })
    let accepted = guestCreate.send(draft, form: form, using: service) != nil
    closeGuestForm()
    if accepted { guests.cancel() }
  }
  private func closeGuestForm() {
    if let form = guestForm { guestCreate.dismissForm(form.id) }
    guestForm = nil
  }
  private func clearGuestChoices() {
    guests.cancel()
    guestCreate.discardChoices(presentationID: context.id)
    guestManagement.discardChoices(id: context.id)
  }
}

private struct ShareMetadataView: View {
  @Environment(\.raiunTheme) private var theme
  let row: ItemShareRow
  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title).font(.headline)
      Text(kind).font(.subheadline).foregroundStyle(theme.mutedText)
      if let additional = row.additionalInfo { Text(additional).font(.body) }
      Text(permissionDescription).font(.body)
      if let expiration = row.expiration { Text("Expires: \(expiration)").font(.caption) }
      if row.association == .otherResource {
        Text("Reported for a different item.").font(.caption).foregroundStyle(theme.mutedText)
      } else if row.association == .unspecified {
        Text("The server did not identify the associated item.").font(.caption)
          .foregroundStyle(theme.mutedText)
      }
    }.fixedSize(horizontal: false, vertical: true).padding(.vertical, 4)
  }

  private var title: String { row.label ?? row.displayName ?? row.recipientID ?? kind }
  private var kind: String {
    switch row.kind {
    case .user: "Person"
    case .group: "Group"
    case .publicLink: "Public link"
    case .unsupported: "Other share"
    }
  }

  private var permissionDescription: String {
    switch row.permissions {
    case .recognizedBits(let bits):
      let labels = [
        (1, "Can view"), (2, "Can edit"), (4, "Can add files"), (8, "Can delete"),
        (16, "Can share"),
      ]
      .filter { bits & $0.0 != 0 }.map(\.1)
      return labels.isEmpty ? "No permissions reported." : labels.joined(separator: ", ")
    case .unsupportedBits: return "Permissions could not be interpreted."
    case .unspecified: return "Permissions not provided."
    }
  }
}
