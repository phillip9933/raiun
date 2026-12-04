import CryptoKit
import Foundation
import RaiunCore

struct GuestInventoryObservation: Sendable {
  let id: UUID
  let mutationBoundary: UUID
  let listing: GuestPermissionsListing
}

struct GuestInvitationFormContext: Identifiable {
  let id = UUID()
  let source: GuestPermissionsContext
  let readID: UUID
  let mutationBoundary: UUID
  let roles: [GuestRole]
}

/// A memory-only target digest; no recipient, filename or URL is exposed by this key.
struct GuestInvitationTarget: Equatable, Sendable {
  private let digest: Data
  init(_ source: GuestPermissionsContext) {
    let item = source.sharing
    let account = item.session.account
    let fields = [
      account.id, account.server.absoluteString, account.username,
      item.space.id, item.space.rootItemID, item.item.id, item.item.isFolder ? "folder" : "file",
    ]
    var bytes = Data()
    for field in fields {
      let value = Data(field.utf8)
      bytes.append(Data("\(value.count):".utf8))
      bytes.append(value)
    }
    digest = Data(SHA256.hash(data: bytes))
  }
}

/// Only nonsecret identifiers/digests survive a closed form, not the draft recipient.
struct GuestInvitationReceiptMatch: Sendable {
  private let id: Data
  private let recipient: Data
  private let role: Data
  private let expiry: Data?
  init?(_ receipt: GuestInvitationCreateReceipt) {
    guard receipt.permission.roles.count == 1 else { return nil }
    id = receipt.permission.key
    recipient = Data(SHA256.hash(data: Data(receipt.permission.email.lowercased().utf8)))
    role = Data(receipt.permission.roles[0].utf8)
    expiry = receipt.permission.expirationDateTime.map { Data($0.utf8) }
  }
  func matches(_ listing: GuestPermissionsListing) -> Bool {
    let rows = listing.guests.filter { $0.key == id }
    guard rows.count == 1, let row = rows.first, row.roles.count == 1 else { return false }
    return Data(SHA256.hash(data: Data(row.email.lowercased().utf8))) == recipient
      && Data(row.roles[0].utf8) == role && row.expirationDateTime.map { Data($0.utf8) } == expiry
  }
}

/// A known server acknowledgement whose source can no longer publish private result data.
struct GuestInvitationLateAcknowledgement: Error, CustomStringConvertible,
  CustomDebugStringConvertible
{
  let target: GuestInvitationTarget
  let receipt: GuestInvitationReceiptMatch
  var description: String { "GuestInvitationLateAcknowledgement(<redacted>)" }
  var debugDescription: String { description }
}

extension GuestPermissionsContext {
  func accepts(_ receipt: GuestInvitationCreateReceipt, draft: GuestInvitationCreateDraft) -> Bool {
    GuestPermissionsContext.equal(receipt.accountID, sharing.session.account.id)
      && GuestPermissionsContext.sameURL(receipt.server, sharing.session.account.server)
      && GuestPermissionsContext.sameSpace(receipt.space, sharing.space)
      && GuestPermissionsContext.equal(receipt.item.id, sharing.item.id)
      && GuestPermissionsContext.sameURL(receipt.item.url, sharing.item.url)
      && receipt.item.isFolder == sharing.item.isFolder && !receipt.item.isEncryptedBoundary
      && GuestPermissionsContext.validID(receipt.permission.id)
      && receipt.permission.roles.count == 1
      && receipt.permission.roles[0].utf8.elementsEqual(draft.roleID.utf8)
      && receipt.permission.email.utf8.elementsEqual(draft.email.lowercased().utf8)
      && (draft.expirationDateTime == nil
        || receipt.permission.expirationDateTime.map { Data($0.utf8) }
          == draft.expirationDateTime.map { Data($0.utf8) })
  }
}
