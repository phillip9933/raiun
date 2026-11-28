import RaiunCore
import SwiftUI

struct BrowserView: View {
  @EnvironmentObject private var store: AppStore
  @State private var search = ""
  @State private var newFolder = false
  @State private var folderName = ""
  @State private var pendingDelete: CloudItem?
  @State private var detail: CloudItem?
  @State private var addAccount = false
  @State private var grid = false

  private var visibleItems: [CloudItem] {
    store.items.filter { search.isEmpty || $0.name.localizedStandardContains(search) }
      .sorted { lhs, rhs in
        lhs.isFolder != rhs.isFolder
          ? lhs.isFolder : lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
      }
  }

  var body: some View {
    VStack(spacing: 0) {
      if store.selectedSpace != nil {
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
          .accessibilityIdentifier("files.search")
          .textInputAutocapitalization(.never).autocorrectionDisabled()
          if !search.isEmpty {
            Button {
              search = ""
            } label: {
              Image(systemName: "xmark.circle.fill")
            }
            .accessibilityLabel("Clear search")
          }
        }
        .padding(12).frame(minHeight: 48).background(
          Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12)
        )
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(RaiunTheme.mutedText, lineWidth: 1))
        .padding(.horizontal).padding(.bottom, 8)
      }
      if store.loading { ProgressView().padding(8).accessibilityLabel("Loading files") }
      content
    }
    .navigationTitle(store.breadcrumbs.last?.name ?? "Files")
    .toolbar {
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
        if store.selectedSpace != nil {
          Button {
            grid.toggle()
          } label: {
            Label(
              grid ? "List view" : "Grid view",
              systemImage: grid ? "list.bullet" : "square.grid.2x2")
          }
          Button {
            newFolder = true
          } label: {
            Label("New folder", systemImage: "folder.badge.plus")
          }
          .disabled(store.isUITest)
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
    } else if visibleItems.isEmpty && !store.loading {
      ContentUnavailableView(
        search.isEmpty ? "This folder is empty" : "No matching files", systemImage: "folder")
    } else if grid {
      ScrollView {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 16) {
          ForEach(visibleItems) { item in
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
            .accessibilityIdentifier("files.item.\(item.id)")
          }
        }.padding()
      }.background(Color(.systemGroupedBackground))
    } else {
      List(visibleItems) { item in
        Button {
          activate(item)
        } label: {
          FileRow(item: item)
        }
        .accessibilityIdentifier("files.item.\(item.id)")
        .contextMenu {
          Button {
            detail = item
          } label: {
            Label("Details", systemImage: "info.circle")
          }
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
      }.listStyle(.plain)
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
      detail = item
    }
  }
}

struct FileRow: View {
  let item: CloudItem
  @ScaledMetric(relativeTo: .title2) private var iconWidth = 34
  var body: some View {
    HStack(spacing: 14) {
      Image(systemName: item.isFolder ? "folder.fill" : symbol)
        .font(.title2).foregroundStyle(item.isFolder ? RaiunTheme.folder : RaiunTheme.accent)
        .frame(width: iconWidth).accessibilityHidden(true)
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
