import Combine
import Foundation
import RaiunCore

@MainActor
final class GuestPermissionEditModel: ObservableObject {
  enum ExpiryMode: String, CaseIterable {
    case keep = "Keep current expiry"
    case remove = "Remove expiry"
    case set = "Set expiry"
  }
  struct Review: Identifiable {
    let id = UUID()
    let draft: GuestPermissionUpdateDraft
    let role: GuestRole
  }
  @Published private var revision = UUID()
  private(set) var roleID = ""
  private(set) var expiryMode = ExpiryMode.keep
  private(set) var date = Date(
    timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.down) * 60 + 86_400)
  private(set) var review: Review?
  func setRole(_ value: String) {
    review = nil
    roleID = value
    revision = UUID()
  }
  func setMode(_ value: ExpiryMode) {
    review = nil
    expiryMode = value
    revision = UUID()
  }
  func setDate(_ value: Date) {
    review = nil
    date = value
    revision = UUID()
  }
  func draft(_ context: GuestPermissionManagementContext, now: Date = Date())
    -> GuestPermissionUpdateDraft?
  {
    guard context.roles.contains(where: { $0.id.utf8.elementsEqual(roleID.utf8) }) else {
      return nil
    }
    let expiry: String?
    switch expiryMode {
    case .keep: expiry = context.expected.expirationDateTime
    case .remove: expiry = nil
    case .set:
      let formatter = ISO8601DateFormatter()
      formatter.timeZone = TimeZone(secondsFromGMT: 0)
      expiry = formatter.string(
        from: Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)))
    }
    let draft = GuestPermissionUpdateDraft(roleID: roleID, expirationDateTime: expiry)
    guard (try? draft.validate(now: now)) != nil else { return nil }
    return draft
  }
  func prepare(_ context: GuestPermissionManagementContext, now: Date = Date()) {
    guard let draft = draft(context, now: now),
      let role = context.roles.first(where: { $0.id.utf8.elementsEqual(draft.roleID.utf8) })
    else { return }
    review = Review(draft: draft, role: role)
    revision = UUID()
  }
  func consume(_ id: UUID, context: GuestPermissionManagementContext, now: Date = Date())
    -> GuestPermissionUpdateDraft?
  {
    guard let review, review.id == id, let draft = draft(context, now: now),
      draft.roleID.utf8.elementsEqual(review.draft.roleID.utf8),
      draft.expirationDateTime.map({ Data($0.utf8) })
        == review.draft.expirationDateTime.map({ Data($0.utf8) })
    else { return nil }
    let value = review.draft
    clear()
    return value
  }
  func edit() {
    review = nil
    revision = UUID()
  }
  func clear() {
    review = nil
    roleID = ""
    expiryMode = .keep
    revision = UUID()
  }
}
