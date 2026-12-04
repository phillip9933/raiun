import Foundation
import RaiunCore
import SwiftUI

/// A revision key alone provides no content authority; Preview performs fresh admission.
struct FileVersionsView: View {
  let context: FileVersionsContext
  var onPreview: ((FileVersionPreviewSelection) throws -> Void)? = nil
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @StateObject private var controller = FileVersionsController()
  @State private var openingFailure: String?

  private var available: Bool {
    scenePhase == .active && controller.phase != .unavailable
      && store.fileVersionsContextIsCurrent(context)
  }

  var body: some View {
    NavigationStack {
      List {
        if available {
          Section {
            Text(verbatim: context.item.name).font(.headline)
              .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: context.session.account.displayName).font(.body)
              .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: context.session.account.server.host ?? "")
              .font(.caption).foregroundStyle(RaiunTheme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityLabel("Server: \(context.session.account.server.host ?? "")")
            Text(verbatim: "Space: \(controller.listing?.space.name ?? context.space.name)")
              .font(.body).fixedSize(horizontal: false, vertical: true)
          }
          Section {
            Text(
              store.isUITest
                ? "Server metadata from the last check. Restore and download are unavailable here."
                : "Server metadata from the last check. Preview opens a temporary copy. Restore is unavailable."
            )
              .font(.body).fixedSize(horizontal: false, vertical: true)
          }
          if controller.phase == .loading {
            Section {
              ProgressView("Checking version history…")
              Button("Cancel check") { controller.cancel() }
                .accessibilityIdentifier("file-versions.cancel")
            }
          } else if let failure = openingFailure ?? controller.failure {
            Text(verbatim: failure).fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("file-versions.error")
          } else if controller.phase == .cancelled {
            Text("Check cancelled. Use Refresh to check again.")
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("file-versions.cancelled")
          } else if let listing = controller.listing {
            if listing.versions.isEmpty {
              Text("No accessible version records were reported when this file was checked.")
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("file-versions.empty")
            } else {
              ForEach(records(listing)) { record in
                VStack(alignment: .leading, spacing: 4) {
                  Text("Version record \(record.number)").font(.body)
                  if let date = record.version.modifiedAt {
                    Text(date, format: .dateTime.year().month().day().hour().minute())
                      .font(.body)
                  } else {
                    Text("Date unknown").font(.body)
                  }
                  Text(verbatim: size(record.version)).font(.body)
                  if !store.isUITest, onPreview != nil,
                    FileVersionPreviewSelection.eligible(record.version, item: context.item)
                  {
                    Button("Preview", systemImage: "eye") {
                      preview(record.version, from: listing)
                    }
                    .frame(minHeight: 44)
                    .accessibilityLabel("Preview version record \(record.number)")
                    .accessibilityIdentifier("file-versions.preview.\(record.number)")
                  }
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("file-versions.record.\(record.number)")
              }
            }
          }
        } else {
          Text(AccountFileVersionsError.unavailable.localizedDescription)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("file-versions.unavailable")
        }
      }
      .accessibilityIdentifier("file-versions.list")
      .safeAreaInset(edge: .bottom) {
        Button(action: close) {
          Text("Close").font(.body).fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.borderedProminent).tint(Color(uiColor: .label))
        .accessibilityIdentifier("file-versions.close")
        .padding().background(.bar)
      }
      .navigationTitle("Version history")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .primaryAction) {
          Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
            .disabled(!available || controller.phase == .loading)
            .accessibilityIdentifier("file-versions.refresh")
        }
      }
    }
    .task(id: scenePhase) {
      guard store.fileVersionsContextIsCurrent(context) else {
        invalidateAndDismiss()
        return
      }
      // Initial inactive rendering must not consume the one idle load opportunity.
      if available && controller.phase == .idle && openingFailure == nil { refresh() }
    }
    .onChange(of: store.fileVersionsContextIsCurrent(context)) { _, current in
      if !current { invalidateAndDismiss() }
    }
    .onChange(of: controller.phase) { _, phase in
      if phase == .unavailable { invalidateAndDismiss() }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active { invalidateAndDismiss() }
    }
    .onDisappear { controller.invalidate() }
  }

  private func refresh() {
    guard available, controller.phase != .loading else { return }
    openingFailure = nil
    do {
      let services: FileVersionsServices
      #if DEBUG
        if let fixture = try FileVersionsUITestFixture.services(store: store, context: context) {
          services = fixture
        } else {
          services = try store.fileVersionsServices(context: context)
        }
      #else
        services = try store.fileVersionsServices(context: context)
      #endif
      controller.load(using: services)
    } catch {
      guard available else {
        invalidateAndDismiss()
        return
      }
      openingFailure =
        (error as? AccountFileVersionsError)?.localizedDescription
        ?? "Version history could not be checked. Close it and try again."
    }
  }

  private func preview(_ version: RemoteFileVersion, from listing: FileVersionListing) {
    guard available, let onPreview else { return }
    do {
      let selection = try FileVersionPreviewSelection(
        context: context, listing: listing, version: version)
      try onPreview(selection)
      close()
    } catch {
      openingFailure = "This version could not be previewed. Refresh Version history and try again."
    }
  }

  private func close() {
    controller.invalidate()
    openingFailure = nil
    dismiss()
  }

  private func invalidateAndDismiss() { close() }

  private struct Record: Identifiable {
    let number: Int
    let version: RemoteFileVersion
    var id: Data { Data(version.id.utf8) }
  }

  private func records(_ listing: FileVersionListing) -> [Record] {
    listing.versions.enumerated().map {
      Record(number: $0.offset + 1, version: $0.element)
    }
  }

  private func size(_ version: RemoteFileVersion) -> String {
    guard let size = version.size else { return "Size unknown" }
    return size == 0 ? "0 bytes" : ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
  }
}
