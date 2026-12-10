import RaiunCore
import SwiftUI

struct FolderSortOptions: View {
  let sort: BrowserFolderSort
  let select: @MainActor (BrowserFolderSort) -> Void

  private var direction: LocalizedStringKey { sort.ascending ? "Ascending" : "Descending" }

  var body: some View {
    ForEach(BrowserFolderSort.Criterion.allCases, id: \.self) { criterion in
      Button {
        select(
          BrowserFolderSort(
            criterion: criterion, ascending: criterion != sort.criterion || !sort.ascending))
      } label: {
        HStack {
          Text(criterion.title).fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 8)
          if criterion == sort.criterion {
            Image(systemName: sort.ascending ? "arrow.up" : "arrow.down")
              .accessibilityHidden(true)
          }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityAddTraits(criterion == sort.criterion ? .isSelected : [])
      .accessibilityValue(Text(criterion == sort.criterion ? direction : ""))
      .accessibilityIdentifier("files.folder-sort.\(criterion.rawValue)")
    }
  }
}

extension BrowserFolderSort.Criterion {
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
