import SwiftUI

struct InternalSharePermissionSection: View {
  let folder: Bool
  let enabled: Bool
  let prefix: String
  @Binding var permissions: Int

  var body: some View {
    Section {
      Text("Can view and download")
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("\(prefix).permissions")
      permission("Can edit", bit: 2, identifier: "edit")
      if folder {
        permission("Can add files", bit: 4, identifier: "add")
        permission("Can delete", bit: 8, identifier: "delete")
      }
      permission("Can share", bit: 16, identifier: "share")
    } header: {
      Text("Permissions")
    } footer: {
      Text("Other shares and Space membership can provide additional access.")
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private func permission(_ title: LocalizedStringKey, bit: Int, identifier: String) -> some View {
    Toggle(
      title,
      isOn: Binding(
        get: { permissions & bit != 0 },
        set: { selected in
          guard enabled else { return }
          permissions = selected ? permissions | bit : permissions & ~bit
        })
    )
    .disabled(!enabled)
    .accessibilityIdentifier("\(prefix).permission.\(identifier)")
  }
}
