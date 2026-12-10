import RaiunCore
import SwiftUI

struct FolderSortMenu: View {
  let sort: BrowserFolderSort
  let select: (BrowserFolderSort) -> Void

  private var direction: LocalizedStringKey { sort.ascending ? "Ascending" : "Descending" }

  var body: some View {
    Menu {
      ForEach(BrowserFolderSort.Criterion.allCases, id: \.self) { criterion in
        Button {
          select(
            BrowserFolderSort(
              criterion: criterion, ascending: criterion != sort.criterion || !sort.ascending))
        } label: {
          if criterion == sort.criterion {
            Label(criterion.title, systemImage: sort.ascending ? "arrow.up" : "arrow.down")
              .accessibilityValue(Text(direction))
          } else {
            Text(criterion.title)
          }
        }
      }
    } label: {
      Label("Sort", systemImage: "arrow.up.arrow.down")
    }
    .accessibilityIdentifier("files.folder-sort")
  }
}

private extension BrowserFolderSort.Criterion {
  var title: LocalizedStringKey {
    switch self {
    case .name: "Name"
    case .dateModified: "Date modified"
    case .dateCreated: "Date created"
    case .size: "Size"
    case .fileType: "File type"
    }
  }
}
