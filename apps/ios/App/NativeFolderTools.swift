import Foundation
import RaiunCore
import SwiftUI

struct NativeFolderRequest: Identifiable {
  enum Action {
    case filter(FolderFileKind)
    case newNote
    case duplicates
  }

  let id = UUID()
  let destination: OrdinaryFolderDestination
  let action: Action
}

/// Operations on the current ordinary folder remain available without Web extensions.
struct NativeFolderTools: View {
  let destination: OrdinaryFolderDestination
  let perform: @MainActor (NativeFolderRequest) -> Void

  var body: some View {
    Section("In this folder") {
      Text(verbatim: destination.space.destinationLabel(for: destination.folder))
        .fixedSize(horizontal: false, vertical: true)
      Button("New note", systemImage: "square.and.pencil") { run(.newNote) }
      Button("Find duplicates", systemImage: "doc.on.doc") { run(.duplicates) }
      Menu {
        ForEach([FolderFileKind.notes, .archives, .forms, .drawings], id: \.self) { type in
          Button(type.filterLabel) { run(.filter(type)) }
        }
      } label: {
        Label("Show files by type", systemImage: "line.3.horizontal.decrease.circle")
      }
      Text(
        "Use the file menu to preview supported archives, forms and drawings in Raiun."
      )
      .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
  }

  private func run(_ action: NativeFolderRequest.Action) {
    perform(NativeFolderRequest(destination: destination, action: action))
  }
}
