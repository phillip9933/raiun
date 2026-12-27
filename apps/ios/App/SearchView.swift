import RaiunCore
import SwiftUI

private struct SavedCopySearchScope {
  let accountID: Data
  let server: Data
  let scene: AppLockSceneState.ID
  let sceneRevision: UUID
  let admission: AppLockController.Admission
}

struct SearchView: View {
  @Environment(\.raiunTheme) private var theme
  let context: AccountSearchContext
  let onLocated: () -> Void
  private let notice: LocalizedStringKey?
  private let includesSavedCopies: Bool
  private let inline: Bool
  private let returnToFolder: (@MainActor (String) -> Void)?
  private let openDownloadedTextSearch: (@MainActor () -> Void)?
  private let isPresentationCurrent: @MainActor () -> Bool
  private let canReturnAfterLocating: @MainActor () -> Bool
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @State private var pattern = ""
  @State private var page: SearchPage?
  @State private var searching = false
  @State private var locating = false
  @State private var failure: String?
  @State private var selectionTask: Task<Void, Never>?
  @State private var queryID = UUID()
  @State private var retryCount = 0
  @State private var filters = SearchResultFilters()
  @State private var savedCopyScope: SavedCopySearchScope?
  @State private var savedCopyFailure: LocalizedStringKey?
  @State private var savedCopyHost = LocalPreviewPresentationHost()
  @State private var savedCopyPreview: LocalPreviewLifetime?
  @FocusState private var focused: Bool
  @ScaledMetric(relativeTo: .body) private var queryLineMinimum = 30

  init(
    context: AccountSearchContext, initialPattern: String = "", notice: LocalizedStringKey? = nil,
    includesSavedCopies: Bool = false, inline: Bool = false,
    isPresentationCurrent: @escaping @MainActor () -> Bool = { true },
    canReturnAfterLocating: @escaping @MainActor () -> Bool = { true },
    returnToFolder: (@MainActor (String) -> Void)? = nil,
    openDownloadedTextSearch: (@MainActor () -> Void)? = nil,
    onLocated: @escaping () -> Void
  ) {
    self.context = context
    self.notice = notice
    self.includesSavedCopies = includesSavedCopies
    self.inline = inline
    self.returnToFolder = returnToFolder
    self.openDownloadedTextSearch = openDownloadedTextSearch
    self.isPresentationCurrent = isPresentationCurrent
    self.canReturnAfterLocating = canReturnAfterLocating
    self.onLocated = onLocated
    _pattern = State(initialValue: initialPattern)
  }

  private var available: Bool {
    store.searchContextIsCurrent(context) && isPresentationCurrent()
  }
  private var query: String { pattern.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    if inline {
      searchList
    } else {
      NavigationStack {
        searchList.navigationTitle("Search").opaqueNavigationBarOnModernIOS()
      }
    }
  }

  private var searchList: some View {
    List {
      VStack(alignment: .leading, spacing: 8) {
        if let returnToFolder {
          BrowserSearchScope(account: true) {
            guard available, !locating, scenePhase == .active else { return }
            focused = false
            returnToFolder(pattern)
          }.disabled(!available || locating)
        }
        if !inline {
          Text(context.account.displayName).font(.headline)
            .fixedSize(horizontal: false, vertical: true)
          Text(context.account.server.host ?? "").font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(theme.mutedText)
            .accessibilityLabel("Server: \(context.account.server.host ?? "")")
        }
        HStack(spacing: 4) {
          // A vertical TextField would insert a newline on Return.
          TextField(
            "Search this account", text: $pattern,
            prompt: Text("Search").foregroundStyle(theme.mutedText)
          )
          .font(.body)
          .settingsProbeGeometry("Search query raw")
          .textFieldStyle(.plain)
          .fixedSize(horizontal: false, vertical: true)
          .settingsProbeGeometry("Search query fixed")
          .frame(minHeight: queryLineMinimum)
          .settingsProbeGeometry("Search query line frame")
          .textInputAutocapitalization(.never).autocorrectionDisabled()
          .submitLabel(.search).focused($focused)
          .onSubmit { focused = false }
          .accessibilityLabel("Search this account")
          .accessibilityIdentifier("search.account.query")
          if !pattern.isEmpty {
            Button {
              pattern = ""
              focused = true
            } label: {
              Image(systemName: "xmark.circle.fill")
                .foregroundStyle(theme.mutedText)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Clear search")
            .accessibilityIdentifier("search.account.clear")
          }
        }
        .padding(.leading, 12)
        .padding(.trailing, pattern.isEmpty ? 12 : 4)
        .padding(.vertical, 4)
        .settingsProbeGeometry("Search query padded")
        .frame(minHeight: max(48, queryLineMinimum + 24))
        .background(
          Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12)
        )
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(theme.mutedText, lineWidth: 1))
        .settingsProbeGeometry("Search query background")
        .disabled(!available || locating)
        .accessibilityElement(children: .contain)
      }.padding().settingsProbeGeometry("Search header")
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
      if let notice {
        Text(notice).font(.callout).foregroundStyle(theme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("search.account.candidate-notice")
      }
      if available && !query.isEmpty {
        SearchResultFilterControls(filters: $filters) { focused = false }
          .disabled(locating)
      }
      if let openDownloadedTextSearch, available {
        Button("Search text in downloaded files", systemImage: "doc.text.magnifyingglass") {
          guard available, scenePhase == .active, !locating else { return }
          focused = false
          openDownloadedTextSearch()
        }
        .accessibilityIdentifier("search.account.downloaded-text")
      }
      savedCopyResults
      if !available {
        Text(AccountSearchError.unavailable.localizedDescription)
      } else if let failure {
        Label(failure, systemImage: "exclamationmark.triangle")
          .accessibilityIdentifier("search.account.error")
        Button("Retry search") { retryCount += 1 }
          .disabled(locating)
      } else if searching {
        ProgressView("Searching the server…")
      } else if let page, page.pattern == query {
        serverResults(page)
      } else {
        Text("Search ordinary files and folders across this account’s Spaces.")
          .foregroundStyle(theme.mutedText)
      }
      if locating { ProgressView("Checking the file’s location…") }
    }
    .listStyle(.plain)
    .accessibilityLabel("Search results")
    .background {
      if includesSavedCopies {
        LocalPreviewAnchor(host: savedCopyHost)
          .frame(width: 0, height: 0)
          .accessibilityHidden(true)
          .allowsHitTesting(false)
      }
    }
    .scrollDismissesKeyboard(.interactively)
    .searchFullProbeGeometry(
      enabled: recordsSyntheticGeometry, queryLineMinimum: queryLineMinimum
    )
    .safeAreaInset(edge: .bottom) {
      if !inline {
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
    }
    .task(id: "\(retryCount):\(query)") { await runSearch() }
    .onChange(of: available) { _, current in
      if current {
        captureSavedCopyScope()
      } else {
        selectionTask?.cancel()
        focused = false
        page = nil
        failure = nil
        filters = SearchResultFilters()
        revokeSavedCopyScope()
      }
    }
    .onChange(of: sceneID) { _, _ in
      revokeSavedCopyScope()
      captureSavedCopyScope()
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        captureSavedCopyScope()
      } else {
        revokeSavedCopyScope()
      }
    }
    .onChange(of: query) { _, current in
      savedCopyFailure = nil
      if current.isEmpty { filters = SearchResultFilters() }
    }
    .onReceive(store.appLock.objectWillChange) { _ in
      // Other windows can change without revoking this scene. Keep a
      // current preview, but never transfer it to a new admission.
      guard !savedCopyScopeIsCurrent else { return }
      revokeSavedCopyScope()
      captureSavedCopyScope()
    }
    .onAppear {
      captureSavedCopyScope()
      if inline && available { focused = true }
    }
    .onDisappear {
      selectionTask?.cancel()
      focused = false
      pattern = ""
      page = nil
      filters = SearchResultFilters()
      revokeSavedCopyScope()
    }
  }

  private func serverResults(_ page: SearchPage) -> some View {
    let locators = filters.apply(to: page.locators, now: .now)
    let parents = SearchResultPaths.distinguishingParents(
      locators.map { locator in
        SearchResultPaths.Location(
          name: locator.name, space: locator.space.name,
          parent: SearchResultPaths.relativeParent(of: locator.url, root: locator.space.davRoot)
            ?? [])
      })
    return Section {
      // A pinned section header gets a compact system height on iOS 18.
      // Give this heading a self-sizing row so it can wrap at large sizes.
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text("Server results")
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("search.account.server.section")
          .accessibilityAddTraits(.isHeader)
          .accessibilityValue(Text(locators.count, format: .number))
        Spacer(minLength: 0)
        Text(locators.count, format: .number)
          .monospacedDigit().fixedSize()
          .accessibilityHidden(true)
      }
      .font(.subheadline)
      .foregroundStyle(.primary)
      .padding(.vertical, 6)
      .accessibilityElement(children: .contain)
      .listRowBackground(Color(.secondarySystemBackground))
      if page.isCapped && !locators.isEmpty {
        Text("Showing up to 50 matches. Refine your search to find more.")
          .foregroundStyle(theme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("search.account.server.cap")
      }
      if locators.isEmpty {
        if !page.locators.isEmpty {
          Text(
            page.isCapped
              ? LocalizedStringKey("No matches in the first 50 results.")
              : "No server results match these filters."
          )
          .accessibilityIdentifier("search.account.server.filtered-empty")
        } else {
          Text(
            page.isCapped
              ? "No ordinary files in these results." : "No matching ordinary files.")
        }
      }
      ForEach(Array(locators.enumerated()), id: \.element) { index, locator in
        serverResultRow(locator, parent: parents[index])
      }
    }
  }

  private func serverResultRow(_ locator: SearchLocator, parent: String?) -> some View {
    Button {
      locate(locator)
    } label: {
      HStack(alignment: .top, spacing: 14) {
        // Match the ordinary file row: decorative icons must not take
        // width away from filenames as Dynamic Type increases.
        Image(systemName: locator.isFolder ? "folder" : "doc")
          .font(.system(size: 26)).foregroundStyle(theme.accent)
          .frame(width: 34).accessibilityHidden(true)
          .settingsProbeGeometry("Search result icon")
        VStack(alignment: .leading, spacing: 4) {
          Text(locator.name).font(.body).foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .settingsProbeGeometry("Search result title")
          Text(locator.space.name).font(.caption)
            .foregroundStyle(theme.mutedText)
            .fixedSize(horizontal: false, vertical: true)
            .settingsProbeGeometry("Search result space")
          if let parent, parent != locator.space.name {
            Text(verbatim: parent).font(.caption)
              .foregroundStyle(theme.mutedText)
              .fixedSize(horizontal: false, vertical: true)
          }
          if let modified = locator.modifiedAt {
            Text(modified, style: .date).font(.caption)
              .foregroundStyle(theme.mutedText)
          }
          Text("Show in folder").font(.caption)
            .foregroundStyle(theme.mutedText)
            .fixedSize(horizontal: false, vertical: true)
            .settingsProbeGeometry("Search result action")
        }.frame(maxWidth: .infinity, alignment: .leading)
          .settingsProbeGeometry("Search result column")
      }
    }.disabled(locating).settingsProbeGeometry("Search result row")
  }

  private var recordsSyntheticGeometry: Bool {
    #if DEBUG
      store.isUITest && SearchUITestFixture.enabled
        && store.accounts == [UITestFiles.account] && context.account == UITestFiles.account
    #else
      false
    #endif
  }

  @ViewBuilder private var savedCopyResults: some View {
    if let results = currentSavedCopyResults,
      !results.records.isEmpty || savedCopyFailure != nil
    {
      let locations = results.records.map(savedCopyLocation)
      let parents = SearchResultPaths.distinguishingParents(locations)
      Section {
        if results.isCapped {
          Text("Showing up to 50 saved copies. Refine your search to find more.")
            .foregroundStyle(theme.mutedText)
            .accessibilityIdentifier("search.account.saved-copy.cap")
        }
        ForEach(results.records.indices, id: \.self) { index in
          let record = results.records[index]
          Button {
            openSavedCopy(record)
          } label: {
            HStack(alignment: .top, spacing: 14) {
              Image(systemName: "doc")
                .font(.system(size: 26)).foregroundStyle(theme.accent)
                .frame(width: 34).accessibilityHidden(true)
              VStack(alignment: .leading, spacing: 4) {
                Text(record.item.name).font(.body).foregroundStyle(.primary)
                  .fixedSize(horizontal: false, vertical: true)
                if let space = locations[index].space {
                  Text(verbatim: space).font(.caption).foregroundStyle(theme.mutedText)
                }
                if let parent = parents[index], parent != locations[index].space {
                  Text(verbatim: parent).font(.caption).foregroundStyle(theme.mutedText)
                }
                if let modified = record.item.modifiedAt {
                  Text(modified, style: .date).font(.caption).foregroundStyle(theme.mutedText)
                }
                Text("Open saved copy").font(.caption)
                  .foregroundStyle(theme.mutedText)
                  .fixedSize(horizontal: false, vertical: true)
              }.frame(maxWidth: .infinity, alignment: .leading)
            }
          }
          .buttonStyle(.plain)
          .disabled(!savedCopyScopeIsCurrent)
          .accessibilityIdentifier("search.account.saved-copy.result.\(index)")
        }
        if let savedCopyFailure {
          Text(savedCopyFailure)
            .foregroundStyle(theme.mutedText)
            .accessibilityIdentifier("search.account.saved-copy.error")
        }
      } header: {
        Text("Saved on this device")
          .accessibilityIdentifier("search.account.saved-copy.section")
      }
    }
  }

  private func savedCopyLocation(_ record: OfflineRecord) -> SearchResultPaths.Location {
    let space = store.spaces.first { $0.id.utf8.elementsEqual(record.spaceID.utf8) }
    let root = record.draftHandoffOrigin?.rootURL ?? space?.davRoot
    let parent =
      root.flatMap { SearchResultPaths.relativeParent(of: record.item.url, root: $0) }
      ?? [record.item.url.deletingLastPathComponent().lastPathComponent]
    return SearchResultPaths.Location(
      name: record.item.name, space: record.draftHandoffOrigin?.spaceName ?? space?.name,
      parent: parent)
  }

  private var currentSavedCopyResults: SavedCopySearchResults? {
    guard savedCopyScopeIsCurrent else { return nil }
    return SavedCopySearchResults.matching(
      library.offline, accountID: context.account.id, query: query)
  }

  private var savedCopyScopeIsCurrent: Bool {
    guard let scope = savedCopyScope, scenePhase == .active, sceneID == scope.scene,
      store.searchContextIsCurrent(context), isPresentationCurrent(),
      let account = store.selectedAccount,
      scope.accountID == Data(context.account.id.utf8),
      scope.server == Data(context.account.server.absoluteString.utf8),
      account.id.utf8.elementsEqual(context.account.id.utf8),
      account.server.absoluteString.utf8.elementsEqual(context.account.server.absoluteString.utf8),
      store.appLock.ownerSceneRevision(scope.scene) == scope.sceneRevision,
      store.appLock.accepts(scope.admission)
    else { return false }
    return true
  }

  private func captureSavedCopyScope() {
    guard includesSavedCopies, !store.isUITest, available, scenePhase == .active, let sceneID,
      let account = store.selectedAccount,
      account.id.utf8.elementsEqual(context.account.id.utf8),
      account.server.absoluteString.utf8.elementsEqual(context.account.server.absoluteString.utf8),
      let sceneRevision = store.appLock.ownerSceneRevision(sceneID),
      let admission = try? store.appLock.captureAdmission(), store.appLock.accepts(admission)
    else {
      savedCopyScope = nil
      return
    }
    savedCopyScope = SavedCopySearchScope(
      accountID: Data(context.account.id.utf8),
      server: Data(context.account.server.absoluteString.utf8),
      scene: sceneID, sceneRevision: sceneRevision, admission: admission)
  }

  private func openSavedCopy(_ captured: OfflineRecord) {
    guard savedCopyScopeIsCurrent,
      let current = SavedCopySearchResults.currentRecord(
        captured, in: library.offline, accountID: context.account.id, query: query),
      savedCopyScopeIsCurrent
    else {
      savedCopyFailure = "This saved copy is no longer available."
      return
    }
    do {
      savedCopyPreview = try store.presentLocalPreview(current, scopedHost: savedCopyHost) {
        savedCopyScopeIsCurrent
      }
      savedCopyFailure = nil
    } catch {
      savedCopyFailure = "Couldn’t open the saved copy. Check it in Offline and try again."
    }
  }

  private func revokeSavedCopyScope() {
    savedCopyScope = nil
    savedCopyFailure = nil
    if let savedCopyPreview {
      self.savedCopyPreview = nil
      store.localPreview.dismiss(savedCopyPreview)
    }
  }

  private func runSearch() async {
    guard !Task.isCancelled else { return }
    let requestID = UUID()
    queryID = requestID
    page = nil
    failure = nil
    savedCopyFailure = nil
    guard !query.isEmpty, available else {
      searching = false
      return
    }
    let requested = query
    searching = true
    defer { if requestID == queryID { searching = false } }
    do {
      try await Task.sleep(for: .milliseconds(350))
      guard !Task.isCancelled, available else { throw CancellationError() }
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
        guard available else { throw CancellationError() }
        try await store.showSearchResult(locator, context: context)
        try Task.checkCancellation()
        // Installing a verified location changes the browser generation. Recheck the
        // owner scene/account here without requiring the departed source generation.
        guard canReturnAfterLocating() else { throw CancellationError() }
        onLocated()
        if !inline { dismiss() }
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
