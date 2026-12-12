import RaiunCore
import SwiftUI

enum BrowserHomeDestination: String {
  case personal, offline, spaces, transfers, recents, favorites, backups

  var title: LocalizedStringKey {
    if let destination = CompactTabDestination(rawValue: rawValue) { return destination.title }
    return "Backups"
  }

  var icon: String {
    CompactTabDestination(rawValue: rawValue)?.systemImage ?? "externaldrive"
  }
}

extension BrowserHomeSection {
  var title: LocalizedStringKey {
    switch self {
    case .quickAccess: "Quick access"
    case .recents: BrowserHomeDestination.recents.title
    case .favorites: BrowserHomeDestination.favorites.title
    case .backups: BrowserHomeDestination.backups.title
    case .storage: "Personal storage"
    }
  }
}

struct BrowserHome: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.scenePhase) private var scenePhase
  @Binding var layout: BrowserHomeLayout
  let presentationID: UUID?
  let canInteract: @MainActor () -> Bool
  let open: @MainActor (BrowserHomeDestination) -> Void
  @State private var editor: EditorScope?

  init(
    layout: Binding<BrowserHomeLayout>, presentationID: UUID?,
    canInteract: @escaping @MainActor () -> Bool,
    open: @escaping @MainActor (BrowserHomeDestination) -> Void
  ) {
    _layout = layout
    self.presentationID = presentationID
    self.canInteract = canInteract
    self.open = open
  }

  private struct EditorScope: Identifiable {
    let id = UUID()
    let presentation: UUID
    let account: SavedAccount?
    let generation: UUID
  }

  private var isAvailable: Bool {
    presentationID != nil && scenePhase == .active && store.contentIsReady
      && !store.recoveryRequired && !store.recoveryInProgress
  }

  private var showsEditor: Binding<Bool> {
    Binding(
      get: { editor != nil },
      set: { if !$0 { editor = nil } })
  }

  var body: some View {
    BrowserHomeContent(
      sections: layout.sections, isAvailable: isAvailable, recents: store.recents,
      favorites: store.favorites,
      open: { destination in
        guard isAvailable, canInteract() else { return }
        open(destination)
      }
    )
    .navigationTitle("Home")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button("Customize Home", systemImage: "slider.horizontal.3", action: customize)
          .disabled(!isAvailable)
          .accessibilityIdentifier("home.customize")
      }
    }
    .navigationDestination(isPresented: showsEditor) {
      if let scope = editor {
        BrowserHomeLayoutEditor(layout: layout) { draft in
          guard editor?.id == scope.id, presentationID == scope.presentation,
            store.selectedAccount == scope.account, store.contextGeneration == scope.generation,
            isAvailable, canInteract()
          else { return }
          layout = draft
        }
        .id(scope.id)
      }
    }
    .onChange(of: presentationID) { _, _ in editor = nil }
    .onChange(of: store.selectedAccount) { _, _ in editor = nil }
    .onChange(of: store.contextGeneration) { _, _ in editor = nil }
    .onChange(of: scenePhase) { _, phase in if phase != .active { editor = nil } }
    .onChange(of: isAvailable) { _, available in if !available { editor = nil } }
  }

  private func customize() {
    guard isAvailable, canInteract(), let presentationID else { return }
    editor = EditorScope(
      presentation: presentationID, account: store.selectedAccount,
      generation: store.contextGeneration)
  }
}

private struct BrowserHomeContent: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.raiunTheme) private var theme
  private var displayPreferences = BrowserFileDisplayPreferences()
  let sections: [BrowserHomeSection]
  let isAvailable: Bool
  @ObservedObject var recents: RecentsModel
  @ObservedObject var favorites: FavoritesModel
  let open: @MainActor (BrowserHomeDestination) -> Void

  init(
    sections: [BrowserHomeSection], isAvailable: Bool, recents: RecentsModel,
    favorites: FavoritesModel, open: @escaping @MainActor (BrowserHomeDestination) -> Void
  ) {
    self.sections = sections
    self.isAvailable = isAvailable
    _recents = ObservedObject(wrappedValue: recents)
    _favorites = ObservedObject(wrappedValue: favorites)
    self.open = open
  }

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 12) {
        ForEach(sections, id: \.self) { section in
          card(section)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("home.section.\(section.rawValue)")
        }
      }
      .frame(maxWidth: 660)
      .padding(.horizontal, 16)
      .padding(.vertical, 12)
      .frame(maxWidth: .infinity)
    }
    .accessibilityIdentifier("home.page")
    .background {
      if isAvailable { RaiunWallpaperCanvas() } else { theme.canvas }
    }
  }

  private func card(_ section: BrowserHomeSection) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      switch section {
      case .quickAccess:
        heading(section)
        quickAccess
      case .recents:
        destinationLink(.recents)
        files(recentPreviews())
      case .favorites:
        destinationLink(.favorites)
        files(favoritePreviews())
      case .backups:
        destinationLink(.backups)
        Text("Set up and manage backups")
          .font(.subheadline)
          .foregroundStyle(theme.mutedText)
          .fixedSize(horizontal: false, vertical: true)
      case .storage:
        heading(section)
        storage
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
    .background { RaiunFileTileSurface().clipShape(.rect(cornerRadius: 16)) }
  }

  private func heading(_ section: BrowserHomeSection) -> some View {
    Text(section.title)
      .font(.headline)
      .accessibilityAddTraits(.isHeader)
      .fixedSize(horizontal: false, vertical: true)
  }

  private var quickAccess: some View {
    let columns =
      dynamicTypeSize.isAccessibilitySize
      ? [GridItem(.flexible())]
      : [GridItem(.adaptive(minimum: 120), spacing: 8)]
    let shortcuts: [BrowserHomeDestination] = [.personal, .offline, .spaces, .transfers]
    return LazyVGrid(columns: columns, spacing: 8) {
      ForEach(shortcuts, id: \.self) { destination in
        Button {
          open(destination)
        } label: {
          destinationLabel(destination)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(theme.selectedTile, in: RoundedRectangle(cornerRadius: 10))
        .foregroundStyle(theme.onSelectedTile)
        .disabled(!isAvailable)
        .accessibilityIdentifier("home.quick.\(destination.rawValue)")
      }
    }
    .padding(.top, 6)
  }

  private func destinationLink(_ destination: BrowserHomeDestination) -> some View {
    Button {
      open(destination)
    } label: {
      HStack(spacing: 8) {
        destinationLabel(destination)
          .symbolRenderingMode(.monochrome)
        Spacer(minLength: 0)
        Image(systemName: "chevron.forward")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(theme.mutedText)
          .accessibilityHidden(true)
      }
      .frame(minHeight: 44)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!isAvailable)
    .accessibilityAddTraits(.isHeader)
    .accessibilityIdentifier("home.open.\(destination.rawValue)")
  }

  private func destinationLabel(_ destination: BrowserHomeDestination) -> some View {
    Label {
      Text(destination.title).font(.subheadline.weight(.semibold))
        .fixedSize(horizontal: false, vertical: true)
    } icon: {
      Image(systemName: destination.icon).accessibilityHidden(true)
    }
  }

  private func files(_ rows: [BrowserHomePreview]) -> some View {
    ForEach(rows) { row in
      Label {
        Text(verbatim: row.name)
          .font(.subheadline)
          .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
          .fixedSize(horizontal: false, vertical: true)
      } icon: {
        Image(systemName: row.isFolder ? "folder" : "doc")
          .foregroundStyle(row.isFolder ? theme.folder : theme.fileIcon)
          .accessibilityHidden(true)
      }
      .frame(minHeight: 36)
    }
  }

  private var scopedAccount: SavedAccount? {
    guard isAvailable else { return nil }
    return store.searchContext()?.account
  }

  @ViewBuilder private var storage: some View {
    let personal = scopedAccount == nil ? [] : store.spaces.filter { $0.isPersonal == true }
    if personal.count == 1, let details = personal.first?.presentation,
      details.usedBytes != nil || details.remainingBytes != nil
    {
      SpaceStorageSummary(details: details)
    } else {
      Text("Usage unavailable").font(.subheadline).foregroundStyle(theme.mutedText)
    }
  }

  private func recentPreviews() -> [BrowserHomePreview] {
    guard let account = scopedAccount, let owner = recents.account, recents.loaded,
      store.recentsAccountMatchesSelected(owner)
    else { return [] }
    let candidates = recents.entries.lazy.filter {
      $0.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8)
    }.map(BrowserHomePreview.Candidate.init(recent:))
    return previews(candidates, account: account)
  }

  private func favoritePreviews() -> [BrowserHomePreview] {
    guard let account = scopedAccount, let owner = favorites.context,
      store.searchContextIsCurrent(owner),
      owner.account.server.absoluteString.utf8.elementsEqual(account.server.absoluteString.utf8),
      let listing = favorites.listing
    else { return [] }
    return previews(
      listing.rows.lazy.map(BrowserHomePreview.Candidate.init(favorite:)), account: account)
  }

  private func previews(
    _ candidates: some Sequence<BrowserHomePreview.Candidate>, account: SavedAccount
  ) -> [BrowserHomePreview] {
    BrowserHomePreview.admitted(
      candidates,
      account: CloudAccount(
        id: account.id, server: account.server, displayName: account.displayName),
      spaces: store.spaces, display: displayPreferences.options)
  }
}
