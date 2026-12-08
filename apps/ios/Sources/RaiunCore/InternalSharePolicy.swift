import Foundation

enum InternalSharePolicy {
  static func permissions(_ value: Int, folder: Bool) -> Bool {
    folder ? (1...31).contains(value) && value & 1 == 1 : [1, 3, 17, 19].contains(value)
  }

  static func recipient(
    _ recipient: ShareRecipient, context: RecipientSearchContext, account: CloudAccount,
    item: CloudItem, space: CloudSpace
  ) throws {
    let captured = recipient.context
    guard captured.id == context.id,
      equal(captured.query, context.query), equal(captured.accountID, context.accountID),
      equal(captured.server.absoluteString, context.server.absoluteString),
      sameSpace(captured.space, context.space),
      equal(captured.resourceID, context.resourceID),
      equal(captured.itemURL.absoluteString, context.itemURL.absoluteString),
      captured.isFolder == context.isFolder, text(recipient.id),
      equal(context.accountID, account.id),
      equal(context.server.absoluteString, account.server.absoluteString),
      sameSpace(context.space, space), equal(context.resourceID, item.id),
      equal(context.itemURL.absoluteString, item.url.absoluteString),
      context.isFolder == item.isFolder
    else { throw InternalShareError.invalidRecipient }
  }

  static func managed(_ row: ItemShareRow, item: CloudItem) throws {
    _ = try encodedID(row.id)
    guard row.kind == .user || row.kind == .group,
      row.association == .inspectedResource, row.isFolder == item.isFolder,
      let resource = row.resourceID, equal(resource, item.id),
      let recipient = row.recipientID, text(recipient),
      case .recognizedBits(let bits) = row.permissions, permissions(bits, folder: item.isFolder)
    else { throw InternalShareError.unverifiedShare }
  }

  static func sameGrant(_ left: ItemShareRow, _ right: ItemShareRow) -> Bool {
    sameGrantIdentity(left, right) && left.permissions == right.permissions
  }

  static func sameGrantIdentity(_ left: ItemShareRow, _ right: ItemShareRow) -> Bool {
    guard let leftRecipient = left.recipientID, let rightRecipient = right.recipientID,
      let leftResource = left.resourceID, let rightResource = right.resourceID
    else { return false }
    return equal(left.id, right.id) && left.kind == right.kind
      && equal(leftRecipient, rightRecipient) && equal(leftResource, rightResource)
      && left.isFolder == right.isFolder && left.association == right.association
  }

  static func equal(_ left: String, _ right: String) -> Bool {
    left.utf8.elementsEqual(right.utf8)
  }

  static func sameSpace(_ left: CloudSpace, _ right: CloudSpace) -> Bool {
    equal(left.id, right.id) && equal(left.rootItemID, right.rootItemID)
      && equal(left.davRoot.absoluteString, right.davRoot.absoluteString)
  }

  static func text(_ value: String) -> Bool {
    !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= 4_096
      && !value.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.union(.newlines).contains($0)
      })
  }

  static func encodedID(_ value: String) throws -> String {
    let characters = CharacterSet(
      charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~!$")
    guard text(value), !value.contains("\\"),
      !value.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
        $0.isEmpty || $0 == "." || $0 == ".."
      }), let encoded = value.addingPercentEncoding(withAllowedCharacters: characters)
    else { throw InternalShareError.unverifiedShare }
    return encoded
  }
}
