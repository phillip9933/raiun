import RaiunCore
import SwiftUI

struct SearchView: View {
  let context: AccountSearchContext
  let onLocated: () -> Void
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @State private var pattern = ""
  @State private var page: SearchPage?
  @State private var searching = false
  @State private var locating = false
  @State private var failure: String?
  @State private var selectionTask: Task<Void, Never>?
  @State private var queryID = UUID()
  @State private var retryCount = 0
  @FocusState private var focused: Bool
  @ScaledMetric(relativeTo: .body) private var queryLineMinimum = 24

  private var available: Bool { store.searchContextIsCurrent(context) }
  private var query: String { pattern.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        VStack(alignment: .leading, spacing: 8) {
          Text(context.account.displayName).font(.headline)
            .fixedSize(horizontal: false, vertical: true)
          Text(context.account.server.host ?? "").font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(RaiunTheme.mutedText)
            .accessibilityLabel("Server: \(context.account.server.host ?? "")")
          // A query is one line; a vertical TextField inserts a newline on Return.
          TextField(
            "Search this account", text: $pattern,
            prompt: Text("Search this account").foregroundStyle(RaiunTheme.mutedText)
          )
          .font(.body)
          .fixedSize(horizontal: false, vertical: true)
          .textFieldStyle(.plain)
          .frame(minHeight: queryLineMinimum)
          .padding(12)
          .frame(minHeight: 48)
          .background(
            Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12)
          )
          .overlay(RoundedRectangle(cornerRadius: 12).stroke(RaiunTheme.mutedText, lineWidth: 1))
          .textInputAutocapitalization(.never).autocorrectionDisabled()
          .submitLabel(.search).focused($focused)
          .onSubmit { focused = false }
          .disabled(!available || locating)
          .accessibilityIdentifier("search.account.query")
        }.padding()
        List {
          if !available {
            Text(AccountSearchError.unavailable.localizedDescription)
          } else if let failure {
            Label(failure, systemImage: "exclamationmark.triangle")
              .accessibilityIdentifier("search.account.error")
            Button("Retry search") { retryCount += 1 }
              .disabled(locating)
          } else if searching {
            ProgressView("Searching…")
          } else if let page {
            if page.isCapped {
              Text("Showing up to 50 matches. Refine your search to find more.")
                .foregroundStyle(RaiunTheme.mutedText)
            }
            if page.locators.isEmpty {
              Text(
                page.isCapped
                  ? "No ordinary files in these results." : "No matching ordinary files.")
            }
            ForEach(page.locators, id: \.self) { locator in
              Button {
                locate(locator)
              } label: {
                Label {
                  VStack(alignment: .leading, spacing: 4) {
                    Text(locator.name).font(.body).foregroundStyle(.primary)
                      .fixedSize(horizontal: false, vertical: true)
                    Text(locator.space.name).font(.caption)
                      .foregroundStyle(RaiunTheme.mutedText)
                      .fixedSize(horizontal: false, vertical: true)
                    Text("Show in folder").font(.caption)
                      .foregroundStyle(RaiunTheme.mutedText)
                      .fixedSize(horizontal: false, vertical: true)
                  }
                } icon: {
                  Image(systemName: locator.isFolder ? "folder" : "doc")
                    .foregroundStyle(RaiunTheme.accent)
                }
              }.disabled(locating)
            }
          } else {
            Text("Search ordinary files and folders across this account’s Spaces.")
              .foregroundStyle(RaiunTheme.mutedText)
          }
          if locating { ProgressView("Checking the file’s location…") }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.interactively)
      }
      .navigationTitle("Search account")
      .safeAreaInset(edge: .bottom) {
        Button {
          selectionTask?.cancel()
          focused = false
          dismiss()
        } label: {
          Text("Close").font(.body)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.bordered)
        .tint(.primary)
        .accessibilityIdentifier("search.account.close")
        .padding()
        .background(.bar)
      }
      .task(id: "\(retryCount):\(query)") { await runSearch() }
      .onChange(of: available) { _, current in
        if !current {
          selectionTask?.cancel()
          page = nil
          failure = nil
        }
      }
      .onDisappear { selectionTask?.cancel() }
    }
  }

  private func runSearch() async {
    guard !Task.isCancelled else { return }
    let requestID = UUID()
    queryID = requestID
    page = nil
    failure = nil
    guard !query.isEmpty, available else {
      searching = false
      return
    }
    let requested = query
    searching = true
    defer { if requestID == queryID { searching = false } }
    do {
      try await Task.sleep(for: .milliseconds(350))
      let result = try await store.search(requested, context: context)
      try Task.checkCancellation()
      guard requestID == queryID, requested == query, available else { return }
      page = result
    } catch is CancellationError {
      // Superseded query or dismissed screen; do not publish a stale error.
    } catch {
      guard !Task.isCancelled, requestID == queryID, requested == query, available else { return }
      failure = errorMessage(error)
    }
  }

  private func locate(_ locator: SearchLocator) {
    guard available, !locating else { return }
    focused = false
    locating = true
    failure = nil
    selectionTask = Task {
      defer { locating = false }
      do {
        try await store.showSearchResult(locator, context: context)
        try Task.checkCancellation()
        onLocated()
        dismiss()
      } catch is CancellationError {
      } catch {
        if !Task.isCancelled, available { failure = errorMessage(error) }
      }
    }
  }

  private func errorMessage(_ error: Error) -> String {
    if let error = error as? SearchError { return error.localizedDescription }
    if let error = error as? SearchHydrationError { return error.localizedDescription }
    if let error = error as? CloudError { return error.localizedDescription }
    if let error = error as? AccountSearchError { return error.localizedDescription }
    if let error = error as? OAuthSessionError { return error.localizedDescription }
    return "Search could not finish. Check your connection and sign-in, then try again."
  }
}
