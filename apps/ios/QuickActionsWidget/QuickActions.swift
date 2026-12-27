import AppIntents
import SwiftUI
import WidgetKit

/// The extension knows only commands. It never has access to the account store.
enum LauncherAction: String, AppEnum {
  case quickNote, scanInbox, search, drafts, transfers, personal, offline, add, recents

  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Action"
  static let caseDisplayRepresentations: [LauncherAction: DisplayRepresentation] = [
    .quickNote: "Quick note", .scanInbox: "Scan to Inbox", .search: "Search",
    .drafts: "Drafts", .transfers: "Transfers", .personal: "Personal", .offline: "Offline",
    .add: "New", .recents: "Recents",
  ]
}

struct LauncherConfiguration: WidgetConfigurationIntent {
  static let title: LocalizedStringResource = "Quick actions"
  @Parameter(title: "First action", default: .quickNote) var first: LauncherAction
  @Parameter(title: "Second action", default: .scanInbox) var second: LauncherAction
  @Parameter(title: "Third action", default: .search) var third: LauncherAction
  @Parameter(title: "Fourth action", default: .drafts) var fourth: LauncherAction
}

struct LauncherEntry: TimelineEntry {
  let date: Date
  let actions: [LauncherAction]
}

struct LauncherProvider: AppIntentTimelineProvider {
  func placeholder(in context: Context) -> LauncherEntry {
    LauncherEntry(date: .now, actions: [.quickNote, .scanInbox, .search, .drafts])
  }

  func snapshot(for configuration: LauncherConfiguration, in context: Context) async
    -> LauncherEntry
  {
    LauncherEntry(
      date: .now,
      actions: [
        configuration.first, configuration.second, configuration.third, configuration.fourth,
      ])
  }

  func timeline(for configuration: LauncherConfiguration, in context: Context) async
    -> Timeline<LauncherEntry>
  {
    let entry = await snapshot(for: configuration, in: context)
    return Timeline(entries: [entry], policy: .never)
  }
}

private struct LauncherButtons: View {
  let entry: LauncherEntry
  @Environment(\.widgetFamily) private var family

  var body: some View {
    if family == .systemSmall {
      Grid(horizontalSpacing: 4, verticalSpacing: 4) {
        GridRow {
          action(entry.actions[0])
          action(entry.actions[1])
        }
        GridRow {
          action(entry.actions[2])
          action(entry.actions[3])
        }
      }
    } else {
      HStack(spacing: 6) {
        ForEach(entry.actions.indices, id: \.self) { action(entry.actions[$0]) }
      }
    }
  }

  @ViewBuilder private func action(_ action: LauncherAction) -> some View {
    switch action {
    case .quickNote: shortcut("Quick note", "square.and.pencil", RaiunQuickNoteIntent())
    case .scanInbox: shortcut("Scan to Inbox", "doc.viewfinder", RaiunScanInboxIntent())
    case .search: shortcut("Search", "magnifyingglass", RaiunSearchIntent())
    case .drafts: shortcut("Drafts", "doc.badge.clock", RaiunDraftsIntent())
    case .transfers: shortcut("Transfers", "arrow.up.arrow.down", RaiunTransfersIntent())
    case .personal: shortcut("Personal", "folder", RaiunHomeIntent())
    case .offline: shortcut("Offline", "arrow.down.circle", RaiunOfflineIntent())
    case .recents: shortcut("Recents", "clock", RaiunRecentsIntent())
    case .add: shortcut("New", "plus.circle", RaiunNewIntent())
    }
  }

  private func shortcut<T: AppIntent>(_ name: LocalizedStringKey, _ symbol: String, _ intent: T)
    -> some View
  {
    Button(intent: intent) {
      VStack(spacing: 4) {
        Image(systemName: symbol).font(.title3).widgetAccentable()
        Text(name).font(.caption2).lineLimit(2).minimumScaleFactor(0.8)
          .multilineTextAlignment(.center)
      }
      .frame(maxWidth: .infinity, minHeight: 44, maxHeight: .infinity)
      .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
    }
    .buttonStyle(.plain)
    .accessibilityLabel(Text(name))
  }
}

@main
struct RaiunQuickActions: Widget {
  var body: some WidgetConfiguration {
    AppIntentConfiguration(
      kind: "RaiunQuickActions", intent: LauncherConfiguration.self, provider: LauncherProvider()
    ) { entry in
      LauncherButtons(entry: entry).containerBackground(.background, for: .widget)
    }
    .configurationDisplayName("Quick actions")
    .description("Choose four actions to open in Raiun.")
    .supportedFamilies([.systemSmall, .systemMedium])
  }
}
