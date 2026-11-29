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
        } else if loading {
          ProgressView("Checking sharing…")
        } else if let failure {
          Section {
            Label(failure, systemImage: "exclamationmark.triangle")
              .accessibilityIdentifier("sharing.error")
            Button("Try again") { retryCount += 1 }
          }
        } else if let inspection {
          Section {
            if inspection.rows.isEmpty {
              Text("No shares reported for this item.")
                .accessibilityIdentifier("sharing.empty")
            }
            ForEach(inspection.rows, id: \.key) { row in
              ShareMetadataView(row: row)
            }
          } header: {
            Text("Reported shares")
          } footer: {
            Text(
              "These shares describe server records. Access can also depend on Space membership and other server rules."
            )
          }
        }
      }
      .navigationTitle("Sharing")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button {
            dismiss()
          } label: {
            Text("Close").font(.body).fixedSize()
          }.accessibilityIdentifier("sharing.close")
        }
      }
      .task(id: "\(retryCount):\(available)") { await load() }
      .refreshable { if available && !loading { await load() } }
    }
  }

  private func load() async {
    guard !Task.isCancelled else { return }
    let ticket = UUID()
    requestID = ticket
    inspection = nil
    failure = nil
    guard available else {
      loading = false
      return
    }
    loading = true
    defer { if requestID == ticket { loading = false } }
    do {
      let result = try await store.inspectSharing(context: context)
      try Task.checkCancellation()
      guard available, requestID == ticket else { return }
      inspection = result
    } catch is CancellationError {
    } catch {
      guard !Task.isCancelled, available, requestID == ticket else { return }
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
