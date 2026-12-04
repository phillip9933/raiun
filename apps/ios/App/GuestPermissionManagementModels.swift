import CryptoKit
import Foundation
import RaiunCore

struct GuestPermissionManagementContext: Identifiable {
  let id = UUID()
  let source: GuestPermissionsContext
  let readID: UUID
  let boundary: UUID
  let expected: GuestPermission
  let roles: [GuestRole]
  let revoking: Bool
}

/// No guest email or display metadata remains in an unsettled receipt.
struct GuestPermissionDesiredState {
  let id: Data
  let email: Data
  let role: Data?
  let expiry: Data?
  init(expected: GuestPermission, draft: GuestPermissionUpdateDraft?) {
    id = expected.key
    email = Data(SHA256.hash(data: Data(expected.email.utf8)))
    role = draft.map { Data($0.roleID.utf8) }
    expiry = (draft?.expirationDateTime).map { Data($0.utf8) }
  }
  func matches(_ listing: GuestPermissionsListing) -> Bool {
    let rows = listing.guests.filter { $0.key == id }
    guard let role else { return rows.isEmpty }
    guard rows.count == 1, let row = rows.first, row.roles.count == 1 else { return false }
    return Data(SHA256.hash(data: Data(row.email.utf8))) == email
      && Data(row.roles[0].utf8) == role
      && row.expirationDateTime.map { Data($0.utf8) } == expiry
  }
}

extension GuestPermissionsContext {
  func accepts(
    _ receipt: GuestPermissionMutationReceipt, expected: GuestPermission,
    draft: GuestPermissionUpdateDraft?
  ) -> Bool {
    guard Self.equal(receipt.accountID, sharing.session.account.id),
      Self.sameURL(receipt.server, sharing.session.account.server),
      Self.sameSpace(receipt.space, sharing.space), Self.equal(receipt.item.id, sharing.item.id),
      Self.sameURL(receipt.item.url, sharing.item.url),
      receipt.item.isFolder == sharing.item.isFolder,
      !receipt.item.isEncryptedBoundary,
      Self.sameGuest(receipt.previous, expected)
    else { return false }
    if let draft {
      guard case .update = receipt.action, let updated = receipt.updated else { return false }
      return updated.key == expected.key && Self.equal(updated.email, expected.email)
        && updated.roles.count == 1 && Self.equal(updated.roles[0], draft.roleID)
        && updated.expirationDateTime.map { Data($0.utf8) }
          == draft.expirationDateTime.map { Data($0.utf8) }
    }
    guard case .revoke = receipt.action else { return false }
    return receipt.updated == nil
  }
  static func sameGuest(_ a: GuestPermission, _ b: GuestPermission) -> Bool {
    a.key == b.key && equal(a.email, b.email)
      && a.roles.map { Data($0.utf8) } == b.roles.map { Data($0.utf8) }
      && a.expirationDateTime.map { Data($0.utf8) } == b.expirationDateTime.map { Data($0.utf8) }
  }
}
