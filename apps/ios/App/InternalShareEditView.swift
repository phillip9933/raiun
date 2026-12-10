import RaiunCore
import SwiftUI

struct InternalShareEditView: View {
  @Environment(\.raiunTheme) private var theme
  let context: ItemSharingContext
  let share: ItemShareRow
  let current: () -> Bool
  let onSave: (Int) -> Void
  let onCancel: () -> Void
  private let initialPermissions: Int
  @State private var permissions: Int

  init(
    context: ItemSharingContext, share: ItemShareRow, permissions: Int,
    current: @escaping () -> Bool, onSave: @escaping (Int) -> Void, onCancel: @escaping () -> Void
  ) {
    self.context = context
    self.share = share
    self.current = current
    self.onSave = onSave
    self.onCancel = onCancel
    initialPermissions = permissions
    _permissions = State(initialValue: permissions)
  }

  private var canSave: Bool {
    current() && permissions != initialPermissions
      && InternalSharesClient.allowsCreatePermissions(permissions, forFolder: context.item.isFolder)
  }

  var body: some View {
    NavigationStack {
      Form {
        if current() {
          Section {
            Text(verbatim: context.item.name).font(.headline)
            Text(verbatim: context.session.account.displayName)
            Text(verbatim: context.session.account.server.host ?? "")
              .foregroundStyle(theme.mutedText)
            if let name = share.displayName, name != share.recipientID { Text(verbatim: name) }
            if let recipientID = share.recipientID { Text("Recipient ID: \(recipientID)") }
          }
          .fixedSize(horizontal: false, vertical: true)
          InternalSharePermissionSection(
            folder: context.item.isFolder, enabled: true, prefix: "internal-share-edit",
            permissions: $permissions)
        } else {
          Text("Sharing details changed. Refresh before changing access.")
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .privacySensitive()
      .opaqueNavigationBarOnModernIOS()
      .navigationTitle("Edit share permissions")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onCancel) }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") { if canSave { onSave(permissions) } }
            .disabled(!canSave)
            .accessibilityIdentifier("internal-share-edit.save")
        }
      }
    }
  }
}
