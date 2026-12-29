import RaiunCore
import SwiftUI

/// Explicit read-only checks scoped to the admitted browser folder.
struct BrowserLocalChecks: View {
  @EnvironmentObject private var store: AppStore
  @EnvironmentObject private var library: FileLibrary
  @Environment(\.raiunSceneID) private var scene
  @Environment(\.dynamicTypeSize) private var dynamicType
  var startsWithSearch = false
  let items: [CloudItem]
  let canCheckCloud: Bool
  let preferCloud: Bool
  let showHidden: Bool
  let includesFile: @Sendable (CloudItem) -> Bool
  let isCurrent: @MainActor @Sendable () -> Bool
  let close: @MainActor () -> Void
  let open: @MainActor (CloudItem) -> Void
  @State private var tab: Tab = .duplicates
  @State private var selectedSource: Source?
  @State private var includeSubfolders = false
  @State private var query = ""
  @State private var includeImages = false
  @State private var request: Check?
  @State private var report: Report?
  @State private var failed = false
  @FocusState private var editing: Bool

  private enum Tab: Hashable { case duplicates, search }
  private enum Source: Hashable { case downloaded, cloud }

  private struct Check: Identifiable {
    let id = UUID()
    let access: LocalFileChecksAccess
    let mode: LocalFileChecks.Mode
  }

  private struct Report {
    let access: LocalFileChecksAccess
    let result: LocalFileChecks.Result
  }

  private var phrase: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text("File checks").font(.headline).accessibilityAddTraits(.isHeader)
        Spacer()
        Button("Done", action: close)
          .frame(minWidth: 44, minHeight: 44)
          .accessibilityIdentifier("files.local-checks.done")
      }
      .padding(.horizontal)
      if dynamicType.isAccessibilitySize {
        tabPicker.pickerStyle(.menu)
        if tab == .duplicates && canCheckCloud { sourcePicker.pickerStyle(.menu) }
      } else {
        tabPicker.pickerStyle(.segmented).padding(.horizontal)
        if tab == .duplicates && canCheckCloud {
          sourcePicker.pickerStyle(.segmented).padding(.horizontal)
        }
      }
      if tab == .duplicates && source == .cloud && canCheckCloud {
        BrowserCloudDuplicates(
          items: items, showHidden: showHidden, includesFile: includesFile, scene: scene,
          isCurrent: isCurrent, includeSubfolders: $includeSubfolders, close: close, open: open)
      } else {
        localResults
      }
    }
    .background { RaiunMenuBackground() }
    .onAppear {
      if startsWithSearch, isCurrent() {
        tab = .search
        editing = true
      }
    }
    .onChange(of: query) { _, value in
      if value.count > 256 { query = String(value.prefix(256)) }
      clear()
    }
    .onChange(of: tab) { clear() }
    .onChange(of: source) { clear() }
    .onChange(of: items) { clear() }
    .onChange(of: includeSubfolders) { clear() }
    .onChange(of: showHidden) { clear() }
    .onChange(of: library.offline) { _, _ in clear() }
    .onChange(of: includeImages) { _, _ in clear() }
    .onDisappear { clear() }
    .task(id: request?.id) {
      if let request { await run(request) }
    }
  }

  private var tabPicker: some View {
    Picker("File checks", selection: $tab) {
      Text("Duplicates").tag(Tab.duplicates)
      Text("Search text").tag(Tab.search)
    }
    .accessibilityIdentifier("files.local-checks.tabs")
  }

  private var source: Source {
    guard canCheckCloud else { return .downloaded }
    return selectedSource ?? (preferCloud ? .cloud : .downloaded)
  }

  private var sourcePicker: some View {
    Picker("Duplicate source", selection: Binding(get: { source }, set: { selectedSource = $0 })) {
      Text("Downloaded files").tag(Source.downloaded)
      Text("Cloud files").tag(Source.cloud)
    }
    .accessibilityIdentifier("files.local-checks.source")
  }

  private var localResults: some View {
    List {
      Section {
        Text(
          includeSubfolders
            ? LocalizedStringKey(
              "This check includes downloaded files in previously browsed subfolders.")
            : "Only downloaded files on this page are checked. Search looks inside text, Markdown and OpenCloud Notes. Duplicates have matching contents."
        )
        .fixedSize(horizontal: false, vertical: true)
        .raiunSettingsRowSurface()
        Toggle("Include subfolders", isOn: $includeSubfolders)
          .disabled(request != nil)
          .accessibilityIdentifier("files.local-checks.subfolders")
          .raiunSettingsRowSurface()
        if tab == .search {
          HStack {
            TextField("Search text", text: $query)
              .focused($editing)
              .autocorrectionDisabled()
              .textInputAutocapitalization(.never)
              .submitLabel(.search)
              .onSubmit { search() }
              .accessibilityIdentifier("files.local-checks.query")
            Button("Search text", systemImage: "magnifyingglass", action: search)
              .buttonStyle(.borderless).labelStyle(.iconOnly)
              .frame(width: 44, height: 44)
              .disabled(phrase.isEmpty || phrase.count > 256 || phrase.utf8.count > 1_024)
              .accessibilityIdentifier("files.local-checks.search")
          }
          .disabled(request != nil)
          .raiunSettingsRowSurface()
          Toggle("Read images and PDFs on device · English and Japanese", isOn: $includeImages)
            .fixedSize(horizontal: false, vertical: true)
            .disabled(request != nil)
            .accessibilityIdentifier("files.local-checks.images")
            .raiunSettingsRowSurface()
        } else {
          Button("Find duplicates", systemImage: "square.on.square") { begin(.duplicates) }
            .frame(minHeight: 44)
            .disabled(request != nil)
            .accessibilityIdentifier("files.local-checks.duplicates")
            .raiunSettingsRowSurface()
        }
      }
      if request != nil {
        HStack {
          ProgressView("Checking files…")
          Spacer()
          Button("Cancel") { request = nil }.frame(minHeight: 44)
        }
        .raiunSettingsRowSurface()
      } else if failed {
        Text("Could not check these files. Reopen the folder and try again.")
          .raiunSettingsRowSurface()
      } else if let report, isCurrent(), report.access.isCurrent(in: store) {
        results(report)
      }
    }
    .scrollContentBackground(.hidden)
    .scrollDismissesKeyboard(.interactively)
    .accessibilityIdentifier("files.local-checks.page")
  }

  @ViewBuilder private func results(_ report: Report) -> some View {
    let result = report.result
    if result.skipped > 0 || result.isLimited {
      Text("Some files could not be checked. Results may be incomplete.")
        .fixedSize(horizontal: false, vertical: true)
        .raiunSettingsRowSurface()
    } else if result.groups.isEmpty {
      Text("No matches found")
        .accessibilityIdentifier("files.local-checks.empty")
        .raiunSettingsRowSurface()
    }
    ForEach(result.groups.indices, id: \.self) { index in
      Section {
        ForEach(result.groups[index]) { item in
          VStack(alignment: .leading, spacing: 6) {
            Button {
              guard isCurrent(), report.access.isCurrent(in: store) else { return }
              if report.access.isNested(item) {
                do { try report.access.openSavedCopy(of: item, in: store) } catch { failed = true }
              } else {
                open(item)
              }
            } label: {
              VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: item.name).foregroundStyle(.primary)
                if let size = item.size {
                  Text(size, format: .byteCount(style: .file))
                    .font(.caption).foregroundStyle(.secondary)
                }
                if let folder = store.folder {
                  Text(
                    verbatim: FileCheckLocation.label(
                      item, below: folder, named: store.breadcrumbs.last?.name)
                  )
                  .font(.caption).foregroundStyle(.secondary)
                }
              }
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
              .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            if !store.isUITest {
              FileCheckFolderLink(
                item: item, scene: scene,
                isCurrent: { isCurrent() && report.access.isCurrent(in: store) },
                onLocated: close)
            }
          }
          .raiunSettingsRowSurface()
        }
      }
    }
  }

  private func clear() {
    request = nil
    report = nil
    failed = false
  }

  private func search() {
    guard !phrase.isEmpty, phrase.count <= 256, phrase.utf8.count <= 1_024 else { return }
    begin(includeImages ? .textIncludingImages(phrase) : .text(phrase))
  }

  private func begin(_ mode: LocalFileChecks.Mode) {
    guard request == nil, isCurrent() else { return }
    editing = false
    clear()
    guard
      let access = LocalFileChecksAccess(
        items: items, scene: scene, store: store, includeSubfolders: includeSubfolders,
        showHidden: showHidden, includesFile: includesFile)
    else {
      failed = true
      return
    }
    request = Check(access: access, mode: mode)
  }

  private func run(_ check: Check) async {
    defer { if request?.id == check.id { request = nil } }
    do {
      let result = try await check.access.run(check.mode, in: store)
      guard !Task.isCancelled, request?.id == check.id, isCurrent(),
        check.access.isCurrent(in: store)
      else { return }
      report = Report(access: check.access, result: result)
    } catch is CancellationError {
      return
    } catch {
      if !Task.isCancelled, request?.id == check.id, isCurrent() { failed = true }
    }
  }
}

enum FileCheckLocation {
  static func label(_ file: CloudItem, below folder: URL, named name: String?) -> String {
    let parent = file.url.deletingLastPathComponent()
    let path = parent.pathComponents.dropFirst(folder.pathComponents.count)
    return ([name ?? folder.lastPathComponent] + path).joined(separator: " / ")
  }
}
