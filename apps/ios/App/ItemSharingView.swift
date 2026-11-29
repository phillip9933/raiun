import Foundation
import RaiunCore
import SwiftUI

struct ItemSharingView: View {
  let context: ItemSharingContext
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @State private var inspection: ItemSharingInspection?
  @State private var loading = false
  @State private var failure: String?
  @State private var retryCount = 0
  @State private var requestID = UUID()
  @StateObject private var links = PublicLinksController()
  @State private var creatingLink = false
  @State private var revokingLink: ItemShareRow?

  private var available: Bool { store.sharingContextIsCurrent(context) }

  var body: some View {
    NavigationStack {
      List {
        Section {
          Text(context.item.name).font(.headline).fixedSize(horizontal: false, vertical: true)
          Text(context.session.account.displayName).font(.body)
            .fixedSize(horizontal: false, vertical: true)
          Text(context.session.account.server.host ?? "").font(.caption)
            .foregroundStyle(RaiunTheme.mutedText).fixedSize(horizontal: false, vertical: true)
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
                Text(failure).font(.body).fixedSize(horizontal: false, vertical: true)
                  .accessibilityIdentifier("sharing.error")
              }
              Button {
                retryCount += 1
              } label: {
                Text("Try again").font(.body).fixedSize(horizontal: false, vertical: true)
              }.disabled(loading || links.busy)
            }
          }
          if let inspection {
            publicLinkStatus(inspection)
            Section {
              if inspection.rows.isEmpty {
                Text("No shares reported for this item.")
                  .accessibilityIdentifier("sharing.empty")
              }
              ForEach(inspection.rows, id: \.key) { row in
                ShareMetadataView(row: row)
                if PublicLinksController.canManage(row, item: inspection.item) {
                  Button("Copy link", systemImage: "doc.on.doc") {
                    links.copy(row.id, using: linkServices)
                  }.disabled(actionsUnavailable)
                  Button("Revoke link", systemImage: "link.badge.minus", role: .destructive) {
                    revokingLink = row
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
          }
        }
      }
      .navigationTitle("Sharing")
      .safeAreaInset(edge: .bottom) {
        Button {
          links.cancel()
          dismiss()
        } label: {
          Text("Close").font(.body).fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("sharing.close")
        .padding()
        .background(.bar)
      }
      .task(id: "\(retryCount):\(available)") { _ = await load() }
      .refreshable { if available && !loading && !links.busy { _ = await load() } }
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
      .confirmationDialog(
        "Revoke this public link?",
        isPresented: Binding(get: { revokingLink != nil }, set: { if !$0 { revokingLink = nil } })
      ) {
        Button("Revoke link", role: .destructive) {
          if let row = revokingLink {
            revokingLink = nil
            links.revoke(row.id, using: linkServices)
          }
        }
      } message: {
        Text(
          "This ends access through the selected link to “\(context.item.name)”. Other shares and Space membership are unchanged."
        )
      }
      .onChange(of: available) { _, current in
        if !current {
          creatingLink = false
          revokingLink = nil
          links.invalidate()
        }
      }
      .onDisappear {
        // A child form can cover this sheet on compact layouts. It has no active
        // operation until Create; account invalidation still closes both views.
        if !creatingLink { links.invalidate() }
      }
    }
  }

  private var actionsUnavailable: Bool {
    !available || loading || links.busy || links.needsRefresh || failure != nil
  }

  private var linkServices: PublicLinkServices {
    store.publicLinkServices(context: context, refresh: { await load() })
  }

  @ViewBuilder
  private func publicLinkStatus(_ inspection: ItemSharingInspection) -> some View {
    Section {
      if let notice = links.notice {
        Text(notice).fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("sharing.link-status")
      }
      if links.busy {
        ProgressView("Checking the public link…")
        Button("Cancel operation", role: .cancel) { links.cancel() }
      }
      if links.needsRefresh {
        Button("Refresh sharing") { retryCount += 1 }.disabled(loading || links.busy)
      }
      if inspection.capabilities.sharingEnabled && inspection.capabilities.publicLinksEnabled
        && inspection.capabilities.publicLinkPasswordSupported
      {
        Button {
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
    Text(value).font(.caption).foregroundStyle(RaiunTheme.mutedText)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func load() async -> ItemSharingInspection? {
    guard !Task.isCancelled else { return nil }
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
      return result
    } catch is CancellationError {
    } catch {
      guard !Task.isCancelled, available, requestID == ticket else { return nil }
      if let known = error as? AccountSharingError {
        failure = known.localizedDescription
      } else if let known = error as? ItemSharingError {
        failure = known.localizedDescription
      } else if let known = error as? CloudError {
        failure = known.localizedDescription
      } else if let known = error as? OAuthSessionError {
        failure = known.localizedDescription
      } else if error is SearchHydrationError {
        failure = "This item changed. Refresh its folder and try again."
      } else {
        failure = "Sharing could not be checked. Check your connection and sign-in, then try again."
      }
    }
    return nil
  }
}

private struct ShareMetadataView: View {
  let row: ItemShareRow
  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title).font(.headline)
      Text(kind).font(.subheadline).foregroundStyle(RaiunTheme.mutedText)
      if let additional = row.additionalInfo { Text(additional).font(.body) }
      Text(permissionDescription).font(.body)
      if let expiration = row.expiration { Text("Expires: \(expiration)").font(.caption) }
      if row.association == .otherResource {
        Text("Reported for a different item.").font(.caption).foregroundStyle(RaiunTheme.mutedText)
      } else if row.association == .unspecified {
        Text("The server did not identify the associated item.").font(.caption)
          .foregroundStyle(RaiunTheme.mutedText)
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
