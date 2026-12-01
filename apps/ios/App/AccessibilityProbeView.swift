#if DEBUG
  import Combine
  import Foundation
  import RaiunCore
  import SwiftUI
  import UIKit

  // DEV-LIMIT(IOS-005): Opt-in synthetic references; absent from Release.
  struct AccessibilityProbeView: View {
    enum Mode: String {
      case plain, navigation, tabs, list, rows, search, browserStandalone, browserShell
      case rowsOneDynamic, rowsOneNotes, rowsFivePlain, rowsFiveIdentified
      case settingsAccounts, settingsAppearance, settingsAbout, menuSheet

      var isSettingsSection: Bool {
        self == .settingsAccounts || self == .settingsAppearance || self == .settingsAbout
      }

      static var requested: Mode? {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--ui-testing"),
          let index = arguments.firstIndex(of: "--ui-accessibility-probe"),
          arguments.indices.contains(index + 1)
        else { return nil }
        return Mode(rawValue: arguments[index + 1])
      }
    }

    let mode: Mode
    @EnvironmentObject private var store: AppStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var trace: AccessibilityProbeTrace
    @State private var settingsGeometry: SettingsProbeGeometryTrace?
    @State private var search = ""
    @FocusState private var searchFocused: Bool

    init(mode: Mode) {
      self.mode = mode
      _trace = State(initialValue: AccessibilityProbeTrace(mode: mode))
      _settingsGeometry = State(
        initialValue: mode.isSettingsSection
          ? SettingsProbeGeometryTrace(mode: mode.rawValue) : nil)
    }

    var body: some View {
      reference
        .environment(\.settingsProbeGeometryEnabled, mode.isSettingsSection)
        .onPreferenceChange(SettingsProbeFrames.self) {
          [settingsGeometry, dynamicTypeSize] frames in
          Task { @MainActor in settingsGeometry?.update(frames, dynamicTypeSize: dynamicTypeSize) }
        }
        .task {
          if mode == .browserStandalone || mode == .browserShell {
            // This view is Debug-only; the paired probe flags admit only the
            // ordinary in-memory fixture branch of restore, never saved accounts.
            guard Mode.requested == mode else { return }
            await store.restore()
          }
          trace.record(reason: "appeared", dynamicTypeSize: dynamicTypeSize)
          settingsGeometry?.record(reason: "appeared", dynamicTypeSize: dynamicTypeSize)
        }
        .onChange(of: dynamicTypeSize) { _, value in
          trace.record(reason: "swiftui-category-changed", dynamicTypeSize: value)
          settingsGeometry?.record(reason: "swiftui-category-changed", dynamicTypeSize: value)
        }
        .onReceive(
          NotificationCenter.default.publisher(for: UIContentSizeCategory.didChangeNotification)
        ) { _ in
          trace.record(reason: "uikit-category-notification", dynamicTypeSize: dynamicTypeSize)
          settingsGeometry?.record(
            reason: "uikit-category-notification", dynamicTypeSize: dynamicTypeSize)
        }
        .onReceive(
          NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
        ) { _ in
          trace.record(reason: "became-active", dynamicTypeSize: dynamicTypeSize)
          settingsGeometry?.record(reason: "became-active", dynamicTypeSize: dynamicTypeSize)
        }
    }

    @ViewBuilder private var reference: some View {
      switch mode {
      case .plain:
        content
      case .navigation:
        NavigationStack { content.navigationTitle("Reference") }
      case .tabs:
        AppNavigation {
          content.navigationTitle("Reference")
        } offline: {
          Text("Offline reference").font(.body)
        } transfers: {
          Text("Transfers reference").font(.body)
        } settings: {
          Text("Settings reference").font(.body)
        }
      case .list:
        NavigationStack {
          List {
            Text("Accessibility reference body")
              .font(.body).accessibilityIdentifier("accessibility.probe.body")
            Text("Accessibility reference caption")
              .font(.caption).accessibilityIdentifier("accessibility.probe.caption")
          }
          .listStyle(.plain)
          .navigationTitle("Reference")
        }
      case .rows:
        NavigationStack {
          List {
            Button {
            } label: {
              FileRow(item: referenceFolder)
            }
            .contextMenu {
              Button("Details", systemImage: "info.circle") {}
              Button("Rename", systemImage: "pencil") {}
            }
          }
          .listStyle(.plain)
          .navigationTitle("Reference")
        }
      case .rowsOneDynamic:
        NavigationStack {
          List([referenceFolder]) { item in
            Button {
            } label: {
              FileRow(item: item)
            }
            .contextMenu {
              Button("Details", systemImage: "info.circle") {}
              Button("Rename", systemImage: "pencil") {}
            }
          }
          .listStyle(.plain)
          .navigationTitle("Reference")
        }
      case .rowsOneNotes:
        NavigationStack {
          List(UITestFiles.items.filter { $0.id == "notes" }) { item in
            Button {
            } label: {
              FileRow(item: item)
            }
            .contextMenu {
              Button("Details", systemImage: "info.circle") {}
              Button("Rename", systemImage: "pencil") {}
            }
          }
          .listStyle(.plain)
          .navigationTitle("Reference")
        }
      case .search:
        NavigationStack { searchContent.navigationTitle("Reference") }
      case .rowsFivePlain:
        fiveRowsReference(identified: false)
      case .rowsFiveIdentified:
        fiveRowsReference(identified: true)
      case .browserStandalone:
        NavigationStack { BrowserView() }
      case .browserShell:
        AppNavigation {
          BrowserView()
        } offline: {
          Text("Offline reference").font(.body)
        } transfers: {
          Text("Transfers reference").font(.body)
        } settings: {
          Text("Settings reference").font(.body)
        }
      case .menuSheet:
        MenuSheetProbeView()
      case .settingsAccounts, .settingsAppearance, .settingsAbout:
        SettingsSectionProbe(mode: mode)
      }
    }

    /// This pair changes identifiers only. Keep data, sorting, row layout,
    /// navigation and the two inert context-menu actions identical in both modes.
    private func fiveRowsReference(identified: Bool) -> some View {
      NavigationStack {
        if identified {
          fiveRowList(identified: true)
            .accessibilityIdentifier("files.list")
            .navigationTitle("Reference")
        } else {
          fiveRowList(identified: false)
            .navigationTitle("Reference")
        }
      }
    }

    private func fiveRowList(identified: Bool) -> some View {
      let items = UITestFiles.items.sorted { lhs, rhs in
        lhs.isFolder != rhs.isFolder
          ? lhs.isFolder : lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
      }
      return List(items) { item in
        if identified {
          Button {
          } label: {
            FileRow(item: item)
          }
          .accessibilityIdentifier("files.item.\(item.id)")
          .contextMenu { referenceRowActions }
        } else {
          Button {
          } label: {
            FileRow(item: item)
          }
          .contextMenu { referenceRowActions }
        }
      }
      .listStyle(.plain)
    }

    @ViewBuilder private var referenceRowActions: some View {
      Button("Details", systemImage: "info.circle") {}
      Button("Rename", systemImage: "pencil") {}
    }

    private var referenceFolder: CloudItem {
      CloudItem(
        id: "reference-folder", name: "Synthetic folder",
        url: URL(string: "https://cloud.example.invalid/dav/spaces/reference/folder")!,
        isFolder: true, size: nil, modifiedAt: nil, etag: nil)
    }

    /// Keep the search/control boundary separate from List and compound file rows.
    private var searchContent: some View {
      VStack(spacing: 0) {
        Text("Search this folder")
          .font(.caption).foregroundStyle(RaiunTheme.mutedText)
          .accessibilityIdentifier("accessibility.probe.caption")
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal).padding(.bottom, 4)
        HStack {
          Image(systemName: "magnifyingglass")
            .foregroundStyle(RaiunTheme.mutedText).accessibilityHidden(true)
          TextField(
            "Search this folder", text: $search,
            prompt: Text("Name").foregroundStyle(RaiunTheme.mutedText)
          )
          .font(.body).focused($searchFocused).submitLabel(.search)
          .onSubmit { searchFocused = false }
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
        .padding(12).frame(minHeight: 48)
        .background(
          Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12)
        )
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(RaiunTheme.mutedText, lineWidth: 1))
        .padding(.horizontal).padding(.bottom, 8)
        Text("Accessibility reference body")
          .font(.body).accessibilityIdentifier("accessibility.probe.body")
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding()
      }
      .toolbar {
        ToolbarItemGroup(placement: .keyboard) {
          Spacer()
          Button("Done") { searchFocused = false }.accessibilityLabel("Dismiss search keyboard")
        }
        ToolbarItem(placement: .topBarLeading) {
          Button {
          } label: {
            Label("Back", systemImage: "chevron.left")
          }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
          Button {
          } label: {
            Label("Grid view", systemImage: "square.grid.2x2")
          }
          Menu {
            Button("New folder", systemImage: "folder.badge.plus") {}
              .disabled(true)
          } label: {
            Label("Add", systemImage: "plus")
          }
          .disabled(true)
        }
      }
    }

    private var content: some View {
      VStack(alignment: .leading, spacing: 16) {
        Text("Accessibility reference body")
          .font(.body).accessibilityIdentifier("accessibility.probe.body")
        Text("Accessibility reference caption")
          .font(.caption).accessibilityIdentifier("accessibility.probe.caption")
      }
      .padding()
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background(Color(.systemBackground))
    }
  }

  /// Keep metrics outside the accessibility tree so diagnostics do not change
  /// the text or accessibility properties of the controls under test.
  @MainActor
  private final class AccessibilityProbeTrace {
    private struct Event: Encodable {
      let sequence: Int
      let reason: String
      let swiftUIDynamicType: String
      let sceneContentSizeCategory: String
      let activeSceneCount: Int
      let bodyPoints: Double
      let captionPoints: Double
      let largeTitlePoints: Double
    }

    private struct Snapshot: Encodable {
      let schema = 1
      let synthetic = true
      let mode: String
      let maximumEvents: Int
      let atEventLimit: Bool
      let events: [Event]
    }

    private let mode: AccessibilityProbeView.Mode
    private let maximumEvents = 32
    private var events: [Event] = []

    init(mode: AccessibilityProbeView.Mode) { self.mode = mode }

    func record(reason: String, dynamicTypeSize: DynamicTypeSize) {
      guard events.count < maximumEvents else { return }
      let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      let activeScenes = scenes.filter { $0.activationState == .foregroundActive }
      let traits = (activeScenes.first ?? scenes.first)?.traitCollection
      let event = Event(
        sequence: events.count, reason: reason,
        swiftUIDynamicType: String(describing: dynamicTypeSize),
        sceneContentSizeCategory: traits?.preferredContentSizeCategory.rawValue ?? "unavailable",
        activeSceneCount: activeScenes.count,
        bodyPoints: Double(
          UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).pointSize),
        captionPoints: Double(
          UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits).pointSize),
        largeTitlePoints: Double(
          UIFont.preferredFont(forTextStyle: .largeTitle, compatibleWith: traits).pointSize))
      events.append(event)
      do {
        let snapshot = Snapshot(
          mode: mode.rawValue, maximumEvents: maximumEvents,
          atEventLimit: events.count == maximumEvents, events: events)
        let encoded = try JSONEncoder().encode(snapshot)
        guard encoded.count <= 64 * 1_024,
          let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else {
          print("RaiunAccessibilityProbe: trace-storage-unavailable")
          return
        }
        let directory = caches.appendingPathComponent("AccessibilityProbes", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoded.write(
          to: directory.appendingPathComponent(mode.rawValue + ".json"), options: .atomic)
        // Contains only controlled category names, font sizes and sequence metadata.
        let line = try JSONEncoder().encode(event)
        print("RaiunAccessibilityProbe \(mode.rawValue): \(String(decoding: line, as: UTF8.self))")
      } catch {
        print("RaiunAccessibilityProbe: trace-write-failed")
      }
    }
  }
#endif
