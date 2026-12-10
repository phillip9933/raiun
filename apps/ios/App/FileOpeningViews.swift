import RaiunCore
import SwiftUI

enum FileOpeningPreferenceKey {
  static let text = "file-opening.text.ask-before-sharing"
  static let pdf = "file-opening.pdf.ask-before-sharing"
  static let image = "file-opening.image.ask-before-sharing"
}

struct FileOpeningChoiceTarget: Identifiable {
  let target: FileActionsTarget
  var id: UUID { target.id }
}

struct PendingFileOpeningChoice {
  enum Choice {
    case preview
    case shareCopy
  }

  let target: FileActionsTarget
  let choice: Choice
}

struct FileOpeningSettingsView: View {
  @AppStorage(FileOpeningPreferenceKey.text) private var askBeforeSharingText = false
  @AppStorage(FileOpeningPreferenceKey.pdf) private var askBeforeSharingPDF = false
  @AppStorage(FileOpeningPreferenceKey.image) private var askBeforeSharingImages = false

  var body: some View {
    Form {
      Section {
        preference("Text files", kind: "text", selection: $askBeforeSharingText)
        preference("PDF documents", kind: "pdf", selection: $askBeforeSharingPDF)
        preference("Images", kind: "images", selection: $askBeforeSharingImages)
      }
      Section {
        Text(
          "Choose whether taps preview a file or offer a shareable copy. Sharing requires App Lock to be off and a supported file."
        )
        .fixedSize(horizontal: false, vertical: true)
      }
    }
    .navigationTitle("Opening files")
    .accessibilityIdentifier("settings.opening-files")
  }

  private func preference(_ title: LocalizedStringKey, kind: String, selection: Binding<Bool>)
    -> some View
  {
    Picker(title, selection: selection) {
      Text("Preview").tag(false)
      Text("Ask before sharing").tag(true)
    }
    .pickerStyle(.menu)
    .accessibilityValue(selection.wrappedValue ? Text("Ask before sharing") : Text("Preview"))
    .accessibilityIdentifier("settings.opening-files.\(kind)")
  }
}

struct FileOpeningChoiceView: View {
  let item: CloudItem
  let onPreview: () -> Void
  let onShareCopy: () -> Void
  let onCancel: () -> Void

  var body: some View {
    Form {
      Section {
        Button("Preview", systemImage: "eye", action: onPreview)
        Button("Share a copy", systemImage: "square.and.arrow.up", action: onShareCopy)
      } footer: {
        Text(verbatim: item.name).fixedSize(horizontal: false, vertical: true)
      }
    }
    .navigationTitle("Open file")
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel", action: onCancel)
      }
    }
  }
}

#if DEBUG
  // DEV-LIMIT(IOS-025): Fixed input and memory-only receipt for the shared choice view.
  @MainActor
  struct FileOpeningChoiceUITestFixture: View {
    static var enabled: Bool {
      let arguments = ProcessInfo.processInfo.arguments
      return arguments.contains("--ui-testing")
        && arguments.contains("--ui-file-opening-choice-test")
    }

    @State private var presented = false
    @State private var selectedAction: String?
    @State private var recordedAction: String?

    var body: some View {
      VStack {
        Text("Synthetic file-opening choice")
        if let recordedAction {
          Text(verbatim: recordedAction).accessibilityIdentifier("file-opening-fixture.receipt")
        }
        Button("Open file choice") {
          recordedAction = nil
          presented = true
        }
        .accessibilityIdentifier("file-opening-fixture.open")
      }
      .sheet(isPresented: $presented, onDismiss: complete) {
        if let item = UITestFiles.items.first(where: { $0.id == "project-plan" }) {
          NavigationStack {
            FileOpeningChoiceView(
              item: item, onPreview: { choose("Preview selected") },
              onShareCopy: { choose("Share selected") }, onCancel: { presented = false })
          }
        }
      }
    }

    private func choose(_ action: String) {
      selectedAction = action
      presented = false
    }

    private func complete() {
      recordedAction = selectedAction
      selectedAction = nil
    }
  }
#endif
