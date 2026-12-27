import Foundation
import RaiunCore
import SwiftUI

struct NativePreviewContents: View {
  let preview: NativeFilePreview
  let name: String
  let saveArchiveMember: (ArchiveMemberSaveCandidate) -> Void
  @State private var search = ""

  var body: some View {
    switch preview {
    case .archive(let members):
      List {
        Section("Archive contents") {
          Text("File names and sizes are listed. You can save one file up to 8 MiB.")
          if members.isEmpty { Text("This archive is empty.") }
          ForEach(members.filter(matches), id: \.path) { member in
            archiveRow(member)
          }
        }
      }
      .searchable(text: $search, prompt: "Search archive")
    case .form(let form):
      NativeFormQuestions(form: form)
    case .drawing(let scene):
      List {
        Section("Drawing preview") {
          Text("Simplified drawing. Fonts, lines and fills may look different.")
          if name.lowercased().hasSuffix(".drawio") {
            Text("Only the first Draw.io page is shown.")
          }
          if scene.unsupportedCount > 0 { Text("Some elements could not be shown.") }
          if scene.elements.isEmpty {
            Text("No supported shapes to display.")
          } else {
            NativeDrawingCanvas(scene: scene, name: name)
          }
        }
      }
    }
  }

  @ViewBuilder
  private func archiveRow(_ member: ArchiveMember) -> some View {
    if let candidate = ArchiveMemberSaveCandidate(member) {
      Button {
        saveArchiveMember(candidate)
      } label: {
        HStack {
          archiveMemberLabel(member)
          Spacer()
          Image(systemName: "square.and.arrow.down")
            .accessibilityHidden(true)
        }
      }
      .accessibilityHint("Review saving this file to Files.")
    } else {
      archiveMemberLabel(member)
    }
  }

  private func archiveMemberLabel(_ member: ArchiveMember) -> some View {
    Label {
      VStack(alignment: .leading) {
        Text(verbatim: member.path)
        if !member.isFolder {
          Text(
            verbatim: ByteCountFormatter.string(fromByteCount: member.size, countStyle: .file)
          )
          .font(.caption)
        }
      }
    } icon: {
      Image(systemName: member.isFolder ? "folder" : "doc")
    }
    .accessibilityElement(children: .combine)
  }

  private func matches(_ member: ArchiveMember) -> Bool {
    search.isEmpty || member.path.localizedCaseInsensitiveContains(String(search.prefix(256)))
  }
}
