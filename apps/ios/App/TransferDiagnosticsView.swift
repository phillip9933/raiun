import Foundation
import SwiftUI

/// A short, read-only projection of the existing newest-first transfer list.
/// Neither identifiers nor file metadata leave the projection.
struct TransferDiagnostic: Equatable {
  let startedAt: Date
  let direction: TransferEntry.Direction
  let status: TransferEntry.Status
  let nameConflict: Bool

  static func recent(_ history: [TransferEntry], for account: String) -> [Self] {
    guard !account.isEmpty else { return [] }
    return history.lazy.filter { $0.accountID.utf8.elementsEqual(account.utf8) }
      .prefix(100).map {
        Self(
          startedAt: $0.startedAt, direction: $0.transferDirection, status: $0.status,
          nameConflict: $0.status == .failed && $0.isConfirmedUploadConflict)
      }
  }

  var label: LocalizedStringKey {
    switch status {
    case .preparing, .downloading, .uploading: "Active & queued"
    case .completed: "Completed"
    case .alreadyPresent: "Already present"
    case .cancelled: "Cancelled"
    case .interrupted: "Interrupted"
    case .failed: nameConflict ? "Name conflict" : "Failed"
    }
  }
}

struct TransferDiagnosticsView: View {
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @Environment(\.scenePhase) private var phase
  @State private var accountID: String

  init(accountID: String) {
    _accountID = State(initialValue: accountID)
  }

  private var available: Bool {
    phase == .active && store.contentIsReady && !store.recoveryRequired
      && store.selectedAccount?.id.utf8.elementsEqual(accountID.utf8) == true
      && library.isAccountAdmitted(accountID)
  }

  var body: some View {
    List {
      if available {
        let rows = TransferDiagnostic.recent(library.transfers, for: accountID)
        Section {
          if rows.isEmpty { Text("No transfers").raiunSettingsRowSurface() }
          ForEach(rows.indices, id: \.self) { index in
            let row = rows[index]
            VStack(alignment: .leading, spacing: 4) {
              ViewThatFits(in: .horizontal) {
                HStack {
                  direction(row)
                  Spacer()
                  Text(row.label)
                }
                VStack(alignment: .leading) {
                  direction(row)
                  Text(row.label)
                }
              }
              Text(row.startedAt, format: .dateTime.year().month().day().hour().minute())
                .font(.footnote).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .raiunSettingsRowSurface()
          }
        } header: {
          Text("Recent transfers")
        } footer: {
          Text(
            "Shows the start time, direction and status of up to 100 transfers for this account. Clear finished items in Transfers to remove them here too."
          )
        }
      } else {
        Text("Transfer details are unavailable.").raiunSettingsRowSurface()
      }
    }
    .navigationTitle("Transfer diagnostics")
    .navigationBarTitleDisplayMode(.inline)
    .scrollContentBackground(.hidden)
    .background { RaiunSettingsBackground() }
    .privacySensitive()
    .accessibilityIdentifier("screen.transfer-diagnostics")
  }

  @ViewBuilder private func direction(_ row: TransferDiagnostic) -> some View {
    switch row.direction {
    case .upload: Label("Upload", systemImage: "arrow.up.circle")
    case .download: Label("Download", systemImage: "arrow.down.circle")
    }
  }
}
