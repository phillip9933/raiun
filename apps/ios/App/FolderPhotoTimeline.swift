import RaiunCore
import SwiftUI

/// An alternate folder layout. The browser still owns the listing, scope and file opening.
struct FolderPhotoTimeline<Header: View>: View {
  @EnvironmentObject private var store: AppStore
  @Environment(\.calendar) private var calendar
  @Environment(\.timeZone) private var timeZone
  @Environment(\.locale) private var locale
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.raiunSceneID) private var sceneID
  @Environment(\.raiunTheme) private var theme
  let items: [CloudItem]
  let includeVideos: Bool
  let display: BrowserFileDisplay
  let thumbnails: BrowserThumbnails
  let canInteract: @MainActor () -> Bool
  let onOpen: @MainActor (CloudItem) -> Void
  @ViewBuilder let header: () -> Header

  private var isAdmitted: Bool {
    guard scenePhase == .active,
      sceneID.map({ store.appLock.ownerSceneRevision($0) != nil }) ?? store.isUITest,
      store.contentIsReady, !store.loading, !store.recoveryRequired, !store.recoveryInProgress,
      store.selectedSpace != nil, store.folder != nil
    else { return false }
    return canInteract()
  }

  private var localCalendar: Calendar {
    var local = calendar
    local.timeZone = timeZone
    return local
  }

  private var timelineTitle: LocalizedStringKey {
    includeVideos ? "Folder photos and videos · Date modified" : "Folder photos · Date modified"
  }

  private var emptyTitle: LocalizedStringKey {
    includeVideos ? "No photos or videos match in this folder" : "No photos match in this folder"
  }

  var body: some View {
    ScrollView {
      header()
      if isAdmitted {
        let days = FolderPhotoTimelineDay.grouped(
          items, display: display, calendar: localCalendar, includeVideos: includeVideos)
        VStack(alignment: .leading, spacing: 12) {
          Text(timelineTitle)
            .font(.subheadline)
            .foregroundStyle(theme.mutedText)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("files.photo-timeline.modified")
            .raiunAdmitDockRow()
          if days.isEmpty {
            ContentUnavailableView(
              emptyTitle, systemImage: "photo.on.rectangle"
            )
            .accessibilityIdentifier("files.photo-timeline.empty")
            .raiunAdmitDockRow()
          } else {
            grid(days)
          }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
      }
    }
    .raiunDockScrollClearance()
    .background {
      if isAdmitted { RaiunWallpaperCanvas() } else { theme.canvas }
    }
    .accessibilityIdentifier("files.photo-timeline")
  }

  private func grid(_ days: [FolderPhotoTimelineDay]) -> some View {
    let columns =
      dynamicTypeSize.isAccessibilitySize
      ? [GridItem(.flexible())]
      : [GridItem(.adaptive(minimum: 104), spacing: 8, alignment: .top)]
    return LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
      ForEach(days) { day in
        Section {
          ForEach(day.photos) { photo in
            tile(photo.item)
              .raiunAdmitDockRow()
          }
        } header: {
          heading(day.date)
        }
      }
    }
  }

  private func heading(_ date: Date?) -> some View {
    Group {
      if let date {
        Text(
          date,
          format: Date.FormatStyle(
            date: .long, locale: locale, calendar: localCalendar, timeZone: timeZone))
      } else {
        Text("Unknown modification date")
      }
    }
    .font(.headline)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.top, 8)
    .accessibilityAddTraits(.isHeader)
    .accessibilityIdentifier("files.photo-timeline.day")
    .raiunAdmitDockRow()
  }

  private func tile(_ item: CloudItem) -> some View {
    let isVideo = FolderPhotoTimelineDay.isVideo(item)
    return Button {
      guard isAdmitted,
        FolderPhotoTimelineDay.includes(item, display: display, includeVideos: includeVideos),
        let session = store.searchContext(), let space = store.selectedSpace,
        let folder = store.folder,
        FileActionsTarget(session: session, space: space, folder: folder, item: item)
          .isCurrent(in: store)
      else { return }
      onOpen(item)
    } label: {
      VStack(alignment: .leading, spacing: 4) {
        media(item, isVideo: isVideo)
        Text(verbatim: display.name(for: item))
          .font(.subheadline)
          .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, 6)
          .padding(.bottom, 6)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .background { RaiunFileTileSurface() }
      .clipShape(.rect(cornerRadius: 8))
      .contentShape(.rect(cornerRadius: 8))
    }
    .buttonStyle(.plain)
    .accessibilityLabel(Text(verbatim: item.name))
    .accessibilityHint(isVideo ? Text("Play video") : Text(verbatim: ""))
    .accessibilityIdentifier("files.photo-timeline.item.\(item.id)")
  }

  private func media(_ item: CloudItem, isVideo: Bool) -> some View {
    Color.clear
      .aspectRatio(1, contentMode: .fit)
      .frame(maxHeight: 200)
      .overlay {
        GeometryReader { geometry in
          let placeholder = Image(systemName: isVideo ? "film" : "photo")
            .font(.system(size: 32))
            .foregroundStyle(theme.fileIcon)
          Group {
            if !store.isUITest && FileThumbnailClient.supports(item) {
              BrowserMediaThumbnail(
                item: item, thumbnails: thumbnails, width: geometry.size.width,
                height: geometry.size.height
              ) { placeholder }
            } else {
              placeholder
            }
          }
          .frame(width: geometry.size.width, height: geometry.size.height)
        }
      }
      .overlay(alignment: .bottomLeading) {
        if isVideo {
          Image(systemName: "play.fill")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Color.primary)
            .frame(width: 24, height: 24)
            .background(theme.surface, in: RoundedRectangle(cornerRadius: 4))
            .padding(4)
        }
      }
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
}
