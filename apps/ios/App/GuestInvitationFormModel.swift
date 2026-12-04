import Combine
import Foundation
import RaiunCore

@MainActor
final class GuestInvitationFormModel: ObservableObject {
  struct Review: Identifiable {
    let id = UUID()
    let draft: GuestInvitationCreateDraft
    let role: GuestRole
  }
  @Published private var revision = UUID()
  private(set) var email = ""
  private(set) var roleID = ""
  private(set) var usesExpiry = false
  private(set) var expiry = Date(
    timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.down) * 60 + 86_400)
  private(set) var review: Review?

  func setEmail(_ value: String) {
    review = nil
    email = value
    revision = UUID()
  }
  func setRole(_ value: String) {
    review = nil
    roleID = value
    revision = UUID()
  }
  func setUsesExpiry(_ value: Bool) {
    review = nil
    usesExpiry = value
    revision = UUID()
  }
  func setExpiry(_ value: Date) {
    review = nil
    expiry = value
    revision = UUID()
  }

  func draft(roles: [GuestRole], now: Date = Date()) -> GuestInvitationCreateDraft? {
    guard roles.contains(where: { $0.id.utf8.elementsEqual(roleID.utf8) }) else { return nil }
    let draft = GuestInvitationCreateDraft(
      email: email, roleID: roleID, expirationDateTime: expiryString)
    guard (try? draft.validate(now: now)) != nil else { return nil }
    return draft
  }
  func prepareReview(roles: [GuestRole], now: Date = Date()) {
    guard let draft = draft(roles: roles, now: now),
      let role = roles.first(where: { $0.id.utf8.elementsEqual(draft.roleID.utf8) })
    else { return }
    review = Review(draft: draft, role: role)
    revision = UUID()
  }
  func consume(_ id: UUID, roles: [GuestRole], now: Date = Date()) -> GuestInvitationCreateDraft? {
    guard let review, review.id == id, let current = draft(roles: roles, now: now),
      current.email.utf8.elementsEqual(review.draft.email.utf8),
      current.roleID.utf8.elementsEqual(review.draft.roleID.utf8),
      current.expirationDateTime == review.draft.expirationDateTime
    else { return nil }
    let result = review.draft
    clear()
    return result
  }
  func edit() {
    review = nil
    revision = UUID()
  }
  func clear() {
    review = nil
    email = ""
    roleID = ""
    usesExpiry = false
    expiry = Date(
      timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.down) * 60 + 86_400)
    revision = UUID()
  }
  var expiryString: String? {
    guard usesExpiry else { return nil }
    let formatter = ISO8601DateFormatter()
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter.string(
      from: Date(timeIntervalSince1970: expiry.timeIntervalSince1970.rounded(.down)))
  }
}
