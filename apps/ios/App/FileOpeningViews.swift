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
  @Environment(\.raiunTheme) private var theme
  @AppStorage(FileOpeningPreferenceKey.text) private var askBeforeSharingText = false
  @AppStorage(FileOpeningPreferenceKey.pdf) private var askBeforeSharingPDF = false
  @AppStorage(FileOpeningPreferenceKey.image) private var askBeforeSharingImages = false
  @State private var expandedKind: String?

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
    let selected: LocalizedStringKey = selection.wrappedValue ? "Ask before sharing" : "Preview"
    return VStack(alignment: .leading, spacing: 0) {
      Button {
        expandedKind = expandedKind == kind ? nil : kind
      } label: {
        HStack {
          Text(title).fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 8)
          Text(selected)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(theme.mutedText)
          Image(systemName: expandedKind == kind ? "chevron.up" : "chevron.down")
            .accessibilityHidden(true)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(Text(title))
      .accessibilityValue(Text(selected))
      .accessibilityIdentifier("settings.opening-files.\(kind)")
      if expandedKind == kind {
        openingOption("Preview", id: "preview", enabled: false, selection: selection)
        openingOption("Ask before sharing", id: "ask", enabled: true, selection: selection)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  private func openingOption(
    _ title: LocalizedStringKey, id: String, enabled: Bool, selection: Binding<Bool>
  ) -> some View {
    Button {
      selection.wrappedValue = enabled
      expandedKind = nil
    } label: {
      HStack {
        Text(title).fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 8)
        if selection.wrappedValue == enabled {
          Image(systemName: "checkmark").accessibilityHidden(true)
        }
      }
      .foregroundStyle(theme.accent)
      .frame(minHeight: 44)
      .padding(.leading, 12)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selection.wrappedValue == enabled ? .isSelected : [])
    .accessibilityIdentifier("settings.opening-files.option.\(id)")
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
