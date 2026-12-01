import RaiunCore
import SwiftUI

#if DEBUG
  import UIKit
#endif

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
      List {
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
            prompt: queryPrompt.foregroundStyle(RaiunTheme.mutedText)
          )
          .font(.body)
          .settingsProbeGeometry("Search query raw")
          .fixedSize(horizontal: false, vertical: !comparesSyntheticQueryFixedSize)
          .textFieldStyle(.plain)
          .settingsProbeGeometry("Search query fixed")
          .frame(minHeight: queryLineMinimum)
          .settingsProbeGeometry("Search query line frame")
          .padding(12)
          .settingsProbeGeometry("Search query padded")
          // Keep the outer border around the scaled line and both 12-point insets.
          .frame(minHeight: max(48, queryLineMinimum + 24))
          .background(
            Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12)
          )
          .overlay(RoundedRectangle(cornerRadius: 12).stroke(RaiunTheme.mutedText, lineWidth: 1))
          .settingsProbeGeometry("Search query background")
          .textInputAutocapitalization(.never).autocorrectionDisabled()
          .submitLabel(.search).focused($focused)
          .onSubmit { focused = false }
          .disabled(!available || locating)
          .accessibilityIdentifier("search.account.query")
          .searchNativeFieldProbe(enabled: recordsSyntheticNativeField)
        }.padding().settingsProbeGeometry("Search header")
          .listRowInsets(EdgeInsets())
          .listRowSeparator(.hidden)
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
              HStack(alignment: .top, spacing: 14) {
                // Match the ordinary file row: decorative icons must not take
                // width away from filenames as Dynamic Type increases.
                Image(systemName: locator.isFolder ? "folder" : "doc")
                  .font(.system(size: 26)).foregroundStyle(RaiunTheme.accent)
                  .frame(width: 34).accessibilityHidden(true)
                  .settingsProbeGeometry("Search result icon")
                VStack(alignment: .leading, spacing: 4) {
                  Text(locator.name).font(.body).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .settingsProbeGeometry("Search result title")
                  Text(locator.space.name).font(.caption)
                    .foregroundStyle(RaiunTheme.mutedText)
                    .fixedSize(horizontal: false, vertical: true)
                    .settingsProbeGeometry("Search result space")
                  Text("Show in folder").font(.caption)
                    .foregroundStyle(RaiunTheme.mutedText)
                    .fixedSize(horizontal: false, vertical: true)
                    .settingsProbeGeometry("Search result action")
                }.frame(maxWidth: .infinity, alignment: .leading)
                  .settingsProbeGeometry("Search result column")
              }
            }.disabled(locating).settingsProbeGeometry("Search result row")
          }
        } else {
          Text("Search ordinary files and folders across this account’s Spaces.")
            .foregroundStyle(RaiunTheme.mutedText)
        }
        if locating { ProgressView("Checking the file’s location…") }
      }
      .listStyle(.plain)
      .scrollDismissesKeyboard(.interactively)
      .settingsProbeGeometry("Search results list")
      .searchFullProbeGeometry(
        enabled: recordsSyntheticGeometry, queryLineMinimum: queryLineMinimum
      )
      .navigationTitle("Search")
      .safeAreaInset(edge: .bottom) {
        Button {
          selectionTask?.cancel()
          focused = false
          dismiss()
        } label: {
          Text("Close").font(.body)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color(uiColor: .label))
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

  private var recordsSyntheticGeometry: Bool {
    #if DEBUG
      store.isUITest && SearchUITestFixture.enabled
        && ProcessInfo.processInfo.arguments.contains("--ui-search-geometry-probe")
        && store.accounts == [UITestFiles.account] && context.account == UITestFiles.account
    #else
      false
    #endif
  }

  private var recordsSyntheticNativeField: Bool {
    #if DEBUG
      store.isUITest && SearchUITestFixture.enabled
        && ProcessInfo.processInfo.arguments.contains("--ui-search-native-field-probe")
        && store.accounts == [UITestFiles.account] && context.account == UITestFiles.account
    #else
      false
    #endif
  }

  private var comparesSyntheticQueryFixedSize: Bool {
    #if DEBUG
      // DEV-LIMIT(IOS-005): One sizing variable on the admitted phone fixture only.
      recordsSyntheticNativeField && UIDevice.current.userInterfaceIdiom == .phone
        && ProcessInfo.processInfo.arguments.contains("--ui-search-query-fixed-size-comparison")
        && !ProcessInfo.processInfo.arguments.contains("--ui-search-query-short-prompt-comparison")
    #else
      false
    #endif
  }

  private var queryPrompt: Text {
    #if DEBUG
      // DEV-LIMIT(IOS-005): The paired phone control changes only displayed prompt text.
      if recordsSyntheticNativeField && UIDevice.current.userInterfaceIdiom == .phone
        && ProcessInfo.processInfo.arguments.contains("--ui-search-query-short-prompt-comparison")
        && !ProcessInfo.processInfo.arguments.contains("--ui-search-query-fixed-size-comparison")
      {
        return Text("Search")
      }
    #endif
    return Text("Search this account")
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
