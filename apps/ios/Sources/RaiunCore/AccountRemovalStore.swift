import Foundation

public enum AccountRemovalError: Error, Equatable {
  case invalidState
  case removalPending
}

/// A metadata transaction journal. Credentials stay in the platform credential store.
/// Callers must serialize access to the backing store and use atomic, protected writes.
public struct AccountRemovalStore<Account: Codable & Identifiable> where Account.ID == String {
  private struct Snapshot: Codable {
    var version: Int
    var accounts: [Account]
    var pendingRemovalIDs: [String]
    var preferredAccountID: String? = nil
  }

  private let load: () throws -> Data?
  private let save: (Data) throws -> Void
  private let deleteCredential: (String) throws -> Void

  public init(
    load: @escaping () throws -> Data?, save: @escaping (Data) throws -> Void,
    deleteCredential: @escaping (String) throws -> Void
  ) {
    self.load = load
    self.save = save
    self.deleteCredential = deleteCredential
  }

  /// Completes any durable removals before returning the remaining metadata.
  public func read() throws -> [Account] {
    try readSelection().accounts
  }

  public func readSelection() throws -> (accounts: [Account], preferredAccountID: String?) {
    let snapshot = try recover(loadedSnapshot())
    let selection = snapshot.preferredAccountID.flatMap { id in
      snapshot.accounts.contains { $0.id == id } ? id : nil
    }
    return (snapshot.accounts, selection)
  }

  public func write(_ accounts: [Account], preferring accountID: String? = nil) throws {
    let original = try loadedSnapshot()
    guard !accounts.contains(where: { original.pendingRemovalIDs.contains($0.id) }) else {
      throw AccountRemovalError.removalPending
    }
    if let accountID, !accounts.contains(where: { $0.id == accountID }) {
      throw AccountRemovalError.invalidState
    }
    var snapshot = try recover(original)
    snapshot.accounts = accounts
    let selection = accountID ?? snapshot.preferredAccountID
    snapshot.preferredAccountID = selection.flatMap { id in
      accounts.contains { $0.id == id } ? id : nil
    }
    try persist(snapshot)
  }

  public func preferAccount(_ accountID: String) throws {
    let original = try loadedSnapshot()
    guard original.accounts.contains(where: { $0.id == accountID }) else {
      throw AccountRemovalError.invalidState
    }
    var snapshot = try recover(original)
    guard snapshot.preferredAccountID != accountID else { return }
    snapshot.preferredAccountID = accountID
    try persist(snapshot)
  }

  /// The intent must be durable before a credential is removed. Retrying is safe
  /// even if the process stopped after deletion but before the final metadata write.
  public func remove(accountID: String) throws -> [Account] {
    guard !accountID.isEmpty else { throw AccountRemovalError.invalidState }
    var snapshot = try loadedSnapshot()
    if !snapshot.pendingRemovalIDs.contains(accountID) {
      snapshot.accounts.removeAll { $0.id == accountID }
      if snapshot.preferredAccountID == accountID { snapshot.preferredAccountID = nil }
      snapshot.pendingRemovalIDs.append(accountID)
      try persist(snapshot)
    }
    return try recover(snapshot).accounts
  }

  /// An orphaned or tombstoned credential must never become a working session.
  public func permitsCredentialAccess(accountID: String) throws -> Bool {
    let snapshot = try loadedSnapshot()
    return snapshot.accounts.contains { $0.id == accountID }
      && !snapshot.pendingRemovalIDs.contains(accountID)
  }

  public func permitsCredentialSave(accountID: String) throws -> Bool {
    guard !accountID.isEmpty else { return false }
    let snapshot = try loadedSnapshot()
    return !snapshot.pendingRemovalIDs.contains(accountID)
  }

  private func loadedSnapshot() throws -> Snapshot {
    guard let data = try load() else {
      return Snapshot(version: 1, accounts: [], pendingRemovalIDs: [])
    }
    let decoder = JSONDecoder()
    let snapshot: Snapshot
    if let legacy = try? decoder.decode([Account].self, from: data) {
      snapshot = Snapshot(version: 1, accounts: legacy, pendingRemovalIDs: [])
    } else {
      snapshot = try decoder.decode(Snapshot.self, from: data)
    }
    try validate(snapshot)
    return snapshot
  }

  private func recover(_ original: Snapshot) throws -> Snapshot {
    var snapshot = original
    while let accountID = snapshot.pendingRemovalIDs.first {
      // The platform implementation treats a missing credential as success.
      try deleteCredential(accountID)
      snapshot.pendingRemovalIDs.removeFirst()
      try persist(snapshot)
    }
    return snapshot
  }

  private func persist(_ snapshot: Snapshot) throws {
    try validate(snapshot)
    try save(JSONEncoder().encode(snapshot))
  }

  private func validate(_ snapshot: Snapshot) throws {
    let accountIDs = snapshot.accounts.map(\.id)
    let pendingIDs = snapshot.pendingRemovalIDs
    guard snapshot.version == 1,
      !accountIDs.contains(where: \.isEmpty), !pendingIDs.contains(where: \.isEmpty),
      Set(accountIDs).count == accountIDs.count,
      Set(pendingIDs).count == pendingIDs.count,
      Set(accountIDs).isDisjoint(with: pendingIDs)
    else {
      throw AccountRemovalError.invalidState
    }
  }
}
