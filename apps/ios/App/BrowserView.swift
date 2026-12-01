import RaiunCore
import SwiftUI

struct BrowserView: View {
  @EnvironmentObject private var store: AppStore
  @State private var search = ""
  @State private var newFolder = false
  @State private var folderName = ""
  @State private var pendingDelete: CloudItem?
  @State private var pendingRename: RenameTarget?
  @State private var uploadDestination: UploadDestination?
  @State private var relocation: RelocationTarget?
  @State private var accountSearch: AccountSearchContext?
  @State private var accountFavorites: AccountSearchContext?
  @State private var accountRecents: AccountSearchContext?
  @State private var itemSharing: ItemSharingContext?
  @State private var fileVersions: FileVersionsContext?
  @State private var detail: CloudItem?
  @State private var addAccount = false
  @State private var grid = false
  @FocusState private var searchFocused: Bool

  private var visibleItems: [CloudItem] {
    store.items.filter { search.isEmpty || $0.name.localizedStandardContains(search) }
      .sorted { lhs, rhs in
        lhs.isFolder != rhs.isFolder
          ? lhs.isFolder : lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
      }
  }

  var body: some View {
    VStack(spacing: 0) {
      if store.selectedSpace != nil && grid { folderSearch }
      if store.loading { ProgressView().padding(8).accessibilityLabel("Loading files") }
      OnlinePreviewStatusView(model: store.onlinePreview, accountID: store.selectedAccount?.id) {
        store.cancelOnlinePreview()
      }
      content.scrollDismissesKeyboard(.interactively)
    }
    .navigationTitle(store.breadcrumbs.last?.name ?? "Files")
    .toolbar {
      ToolbarItemGroup(placement: .keyboard) {
        Spacer()
        Button("Done") { searchFocused = false }
          .accessibilityLabel("Dismiss search keyboard")
      }
      ToolbarItem(placement: .topBarLeading) {
        if store.selectedSpace != nil {
          Button {
            search = ""
            Task { await store.goBack() }
          } label: {
            Label("Back", systemImage: "chevron.left")
          }
        } else {
          accountMenu
        }
      }
      ToolbarItemGroup(placement: .topBarTrailing) {
        Menu("View and history", systemImage: "ellipsis.circle") {
          Button("Recents", systemImage: "clock") {
            accountRecents = store.recentContext()
          }
          .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
          .accessibilityIdentifier("files.recents")
          FavoritesToolbarButton(model: store.favorites) {
            accountFavorites = store.searchContext()
          }
          if store.selectedSpace != nil {
            Button(
              grid ? "List view" : "Grid view",
              systemImage: grid ? "list.bullet" : "square.grid.2x2"
            ) { grid.toggle() }
            .accessibilityIdentifier("files.view-toggle")
          }
        }
        .accessibilityIdentifier("files.view-history")
        Button("Search account", systemImage: "magnifyingglass") {
          accountSearch = store.searchContext()
        }
        .disabled(store.loading || store.recoveryRequired || store.recoveryInProgress)
        .accessibilityIdentifier("files.search-account")
        if store.selectedSpace != nil {
          Menu("Add", systemImage: "plus") {
            Button("New folder", systemImage: "folder.badge.plus") { newFolder = true }
              .disabled(store.isUITest)
            Button("Upload file", systemImage: "arrow.up.doc") {
              guard let account = store.selectedAccount, let space = store.selectedSpace else {
                return
              }
              uploadDestination = UploadDestination(
                account: account, space: space, folder: store.folder)
            }
          }
          .disabled(
            (store.isUITest && !UploadPickerUITestMode.enabled) || store.loading
              || store.recoveryRequired
          )
          .accessibilityIdentifier("files.add")
        }
      }
    }
    .refreshable {
      if store.selectedSpace == nil {
        await store.refreshSpaces()
      } else {
        await store.refreshFolder()
      }
    }
    .sheet(isPresented: $addAccount) { LoginView() }
    .sheet(item: $detail) { ItemDetailsView(item: $0) }
    .sheet(item: $pendingRename) { target in
      RenameItemView(target: target) { search = "" }
    }
    .sheet(item: $uploadDestination) { UploadItemView(destination: $0) }
    .sheet(item: $relocation) { RelocateItemView(target: $0) }
    .sheet(item: $accountSearch) { context in
      SearchView(context: context) { search = "" }
    }
    .sheet(item: $accountFavorites) { context in
      FavoritesView(context: context) { search = "" }
    }
    .sheet(item: $accountRecents) { context in
      RecentsView(context: context) { search = "" }
    }
    .sheet(item: $itemSharing) { context in
      ItemSharingView(context: context)
    }
    .sheet(item: $fileVersions) { context in
      FileVersionsView(context: context)
    }
    .alert("New folder", isPresented: $newFolder) {
      TextField("Folder name", text: $folderName)
      Button("Cancel", role: .cancel) { folderName = "" }
      Button("Create") {
        let name = folderName
        folderName = ""
        Task { await store.createFolder(name: name) }
      }
    }
    .confirmationDialog(
      "Delete item?",
      isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
    ) {
      Button("Delete", role: .destructive) {
        if let item = pendingDelete {
          pendingDelete = nil
          Task { await store.remove(item) }
        }
      }
    } message: {
      Text("Delete “\(pendingDelete?.name ?? "")” from the server?")
    }
  }

  private var folderSearch: some View {
    VStack(spacing: 0) {
      Text("Search this folder")
        .font(.caption).foregroundStyle(RaiunTheme.mutedText)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal).padding(.bottom, 4)
      HStack {
        Image(systemName: "magnifyingglass")
          .foregroundStyle(RaiunTheme.mutedText).accessibilityHidden(true)
        TextField(
          "Search this folder", text: $search,
          prompt: Text("Name").foregroundStyle(RaiunTheme.mutedText)
        )
        .font(.body)
        .focused($searchFocused)
        .submitLabel(.search)
        .onSubmit { searchFocused = false }
        .accessibilityIdentifier("files.search")
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        if !search.isEmpty {
          Button {
            search = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
          }
          .accessibilityLabel("Clear search")
          .buttonStyle(.borderless)
        }
      }
      .padding(12).frame(minHeight: 48).background(
        Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12)
      )
      .overlay(RoundedRectangle(cornerRadius: 12).stroke(RaiunTheme.mutedText, lineWidth: 1))
      .padding(.horizontal).padding(.bottom, 8)
    }
  }

  @ViewBuilder private var content: some View {
    if store.selectedSpace == nil {
      List {
        if let account = store.selectedAccount {
          Section {
            Label {
              VStack(alignment: .leading) {
                Text(account.displayName).fontWeight(.semibold)
                Text(account.server.host ?? "").font(.caption).foregroundStyle(.secondary)
              }
            } icon: {
              Image(systemName: "person.crop.circle").foregroundStyle(RaiunTheme.accent)
            }
          }
        }
        Section("Locations") {
          ForEach(store.spaces) { space in
            Button {
              Task { await store.selectSpace(space) }
            } label: {
              Label(space.name, systemImage: "externaldrive.badge.icloud").foregroundStyle(.primary)
            }
          }
        }
      }
      .overlay {
        if store.spaces.isEmpty && !store.loading {
          ContentUnavailableView("No Spaces available", systemImage: "externaldrive")
        }
      }
    } else if grid && visibleItems.isEmpty && !store.loading {
      ContentUnavailableView(
        search.isEmpty ? "This folder is empty" : "No matching files", systemImage: "folder")
    } else if grid {
      ScrollView {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 16) {
          ForEach(visibleItems) { item in
            VStack(spacing: 0) {
              Button {
                activate(item)
              } label: {
                VStack(spacing: 10) {
                  Image(systemName: item.isFolder ? "folder.fill" : "doc.fill")
                    .font(.system(size: 40)).foregroundStyle(
                      item.isFolder ? RaiunTheme.folder : RaiunTheme.accent)
                  Text(item.name).font(.callout).foregroundStyle(.primary).lineLimit(3)
                }.frame(maxWidth: .infinity, minHeight: 140)
                  .background(.background, in: RoundedRectangle(cornerRadius: 14))
              }
              .buttonStyle(.plain)
              .accessibilityIdentifier("files.item.\(item.id)")
              .contextMenu { itemActions(item) }
              itemActionsMenu(item)
            }
          }
        }.padding()
      }.background(Color(.systemGroupedBackground))
        .accessibilityIdentifier("files.grid")
    } else {
      List {
        folderSearch
          .listRowInsets(EdgeInsets())
          .listRowSeparator(.hidden)
        // Keep the query row mounted when filtering removes the last match.
        if visibleItems.isEmpty && !store.loading {
          ContentUnavailableView(
            search.isEmpty ? "This folder is empty" : "No matching files", systemImage: "folder"
          )
          .listRowSeparator(.hidden)
        }
        ForEach(visibleItems) { item in
          HStack(spacing: 8) {
            Button {
              activate(item)
            } label: {
              FileRow(item: item)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("files.item.\(item.id)")
            itemActionsMenu(item)
          }
          .contextMenu { itemActions(item) }
        }
      }.listStyle(.plain)
        .accessibilityIdentifier("files.list")
    }
  }

  private func itemActionsMenu(_ item: CloudItem) -> some View {
    Menu {
      itemActions(item)
    } label: {
      Label("Actions", systemImage: "ellipsis.circle")
        .labelStyle(.iconOnly)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .accessibilityLabel(Text("Actions for \(item.name)"))
    .accessibilityIdentifier("files.actions.\(item.id)")
    #if DEBUG
      .background {
        if FileVersionsHitOwnerProbe.admitted(store: store, item: item) {
          FileVersionsHitOwnerProbe(layout: grid ? .grid : .list) {
            FileVersionsHitOwnerProbe.admitted(store: store, item: item)
          }
          .accessibilityHidden(true).allowsHitTesting(false)
        }
      }
    #endif
  }

  @ViewBuilder private func itemActions(_ item: CloudItem) -> some View {
    Button("Sharing", systemImage: "person.2") {
      itemSharing = store.sharingContext(for: item)
    }
    .disabled(
      store.loading || store.recoveryRequired || store.recoveryInProgress
        || item.isEncryptedBoundary)
    if !item.isFolder {
      Button("Preview", systemImage: "eye") { store.preview(item) }
        .disabled(
          store.loading || store.recoveryRequired || store.recoveryInProgress
            || item.isEncryptedBoundary
        )
        .accessibilityIdentifier("files.preview")
    }
    FavoritesFileActions(item: item, model: store.favorites)
    if FileVersionsContext.ordinaryVersion(item) {
      Button("Version history", systemImage: "clock.arrow.circlepath") {
        fileVersions = store.fileVersionsContext(for: item)
      }
      .disabled(store.fileVersionsContext(for: item) == nil)
      .accessibilityIdentifier("files.version-history")
    }
    Button {
      detail = item
    } label: {
      Label("Details", systemImage: "info.circle")
    }
    Button {
      guard let account = store.selectedAccount, let space = store.selectedSpace else { return }
      pendingRename = RenameTarget(
        item: item, account: account, space: space, folder: store.folder)
    } label: {
      Label("Rename", systemImage: "pencil")
    }
    .disabled(store.loading || store.recoveryRequired || item.isEncryptedBoundary)
    Button("Copy", systemImage: "doc.on.doc") {
      relocation = store.relocationTarget(item: item, operation: .copy)
    }
    .disabled(store.loading || store.recoveryRequired || item.isEncryptedBoundary)
    Button("Move", systemImage: "folder") {
      relocation = store.relocationTarget(item: item, operation: .move)
    }
    .disabled(store.loading || store.recoveryRequired || item.isEncryptedBoundary)
    if !store.isUITest {
      if !item.isFolder {
        Button("Save offline", systemImage: "arrow.down.circle") {
          Task { await store.download(item) }
        }
      }
      Button(role: .destructive) {
        pendingDelete = item
      } label: {
        Label("Delete", systemImage: "trash")
      }
    }
  }

  private var accountMenu: some View {
    Menu {
      ForEach(store.accounts) { account in
        Button(account.displayName) { Task { await store.selectAccount(account) } }
      }
      Button("Add account", systemImage: "person.badge.plus") { addAccount = true }
    } label: {
      Image(systemName: "person.crop.circle").accessibilityLabel("Accounts")
    }
  }

  private func activate(_ item: CloudItem) {
    if item.isFolder {
      search = ""
      Task { await store.openFolder(item) }
    } else {
      store.preview(item)
    }
  }
}

private struct RenameTarget: Identifiable {
  let id = UUID()
  let item: CloudItem
  let account: SavedAccount
  let space: CloudSpace
  let folder: URL?
}

private struct RenameItemView: View {
  let target: RenameTarget
  let onRenamed: () -> Void
  @EnvironmentObject private var store: AppStore
  @Environment(\.dismiss) private var dismiss
  @State private var name: String
  @State private var errorMessage: String?
  @State private var saving = false
  @State private var operation: Task<Void, Never>?
  @FocusState private var nameFocused: Bool

  init(target: RenameTarget, onRenamed: @escaping () -> Void) {
    self.target = target
    self.onRenamed = onRenamed
    _name = State(initialValue: target.item.name)
  }

  private var contextAvailable: Bool {
    !store.recoveryRequired && !store.recoveryInProgress && store.selectedAccount == target.account
      && store.selectedSpace == target.space && store.folder == target.folder
      && store.items.contains(target.item)
  }

  private var validationMessage: String? {
    guard contextAvailable else { return "This folder changed. Cancel and reopen Rename." }
    do {
      _ = try store.makeClient(target.account).childURL(
        name: name, parent: target.item.url.deletingLastPathComponent(), in: target.space)
      return nil
    } catch let error as CloudError { return error.localizedDescription } catch {
      return "Enter a valid file or folder name."
    }
  }

  private var canSubmit: Bool {
    !saving && !store.loading && !store.isUITest && validationMessage == nil
      && !name.utf8.elementsEqual(target.item.name.utf8)
  }

  var body: some View {
    NavigationStack {
      Form {
        Section("Item") {
          Text(target.item.name)
          LabeledContent("Account", value: target.account.displayName)
          LabeledContent(
            "Server", value: target.account.server.host ?? target.account.server.absoluteString)
          LabeledContent("Space", value: target.space.name)
        }
        Section {
          TextField("New name", text: $name)
            .accessibilityIdentifier("rename.name")
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .focused($nameFocused).submitLabel(.done)
            .disabled(saving || store.loading)
            .onSubmit { if canSubmit { submit() } }
        } header: {
          Text("New name")
        } footer: {
          Text("Choose a new name in the same folder.")
        }
        if let message = errorMessage ?? validationMessage {
          Section {
            Label(message, systemImage: "exclamationmark.triangle")
              .accessibilityIdentifier("rename.error")
          }
        }
        if saving {
          Section { ProgressView("Renaming…") }
        }
      }
      .navigationTitle("Rename")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", role: .cancel) {
            operation?.cancel()
            dismiss()
          }
          .accessibilityIdentifier("rename.cancel")
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Rename") { submit() }
            .accessibilityIdentifier("rename.submit")
            .disabled(!canSubmit)
        }
      }
      .interactiveDismissDisabled(saving)
      .task { nameFocused = true }
      .onChange(of: name) { _, _ in errorMessage = nil }
      .onDisappear { operation?.cancel() }
    }
  }

  private func submit() {
    guard canSubmit, contextAvailable else { return }
    saving = true
    errorMessage = nil
    let requestedName = name
    operation = Task {
      do {
        guard contextAvailable else { throw CancellationError() }
        try await store.rename(target.item, name: requestedName)
        try Task.checkCancellation()
        onRenamed()
        dismiss()
      } catch is CancellationError {
        if !Task.isCancelled { errorMessage = "This folder changed. Cancel and reopen Rename." }
      } catch { errorMessage = error.localizedDescription }
      saving = false
    }
  }
}

struct FileRow: View {
  let item: CloudItem
  var body: some View {
    HStack(spacing: 14) {
      Image(systemName: item.isFolder ? "folder.fill" : symbol)
        // Decorative symbols keep a compact column so large filenames retain width.
        // The text and the full-row touch target still use Dynamic Type.
        .font(.system(size: 26)).foregroundStyle(
          item.isFolder ? RaiunTheme.folder : RaiunTheme.accent
        )
        .frame(width: 34).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(item.name).font(.body).foregroundStyle(.primary)
        Text(item.isFolder ? "Folder" : sizeLabel).font(.caption).foregroundStyle(
          RaiunTheme.mutedText)
      }
      Spacer(minLength: 4)
      if item.isFolder {
        Image(systemName: "chevron.right").font(.caption).foregroundStyle(RaiunTheme.mutedText)
          .accessibilityHidden(true)
      }
    }.padding(.vertical, 6)
  }
  private var sizeLabel: String {
    item.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "File"
  }
  private var symbol: String {
    switch (item.name as NSString).pathExtension.lowercased() {
    case "pdf": "doc.richtext"
    case "jpg", "jpeg", "png", "heic": "photo"
    case "mp4", "mov": "film"
    default: "doc.text"
    }
  }
}

struct ItemDetailsView: View {
  let item: CloudItem
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var store: AppStore
  var body: some View {
    NavigationStack {
      Form {
        Section { FileRow(item: item) }
        if !item.isFolder {
          Section {
            Button("Save offline", systemImage: "arrow.down.circle") {
              Task { await store.download(item) }
              dismiss()
            }.disabled(store.isUITest)
          }
        }
        Section("Details") {
          LabeledContent("Name", value: item.name)
          if let size = item.size {
            LabeledContent(
              "Size", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
          }
          if let modified = item.modifiedAt {
            LabeledContent(
              "Modified", value: modified.formatted(date: .abbreviated, time: .shortened))
          }
        }
      }.navigationTitle("Details")
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
  }
}
