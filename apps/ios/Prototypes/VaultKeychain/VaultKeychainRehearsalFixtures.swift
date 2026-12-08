import Security

@main
enum VaultKeychainRehearsalFixtures {
  static func main() throws {
    let scope = try fixture()
    precondition(scope.account.service ==
      "app.raiun.rehearsal.vault.password.v1."
      + "7092872065c4c38d5563e73c16cf28dfa4a12b74bdb506f8fad34fcbeb186c41")
    precondition(scope.handleDigest ==
      "9e6297554996483cd1c0c9fe77f6a62494dcfbfe3b25b362efcc0c35c51de92e")

    let differentAccount = try fixture(account: "synthetic-account-2")
    let differentTargets = try [
      fixture(server: "https://example.invalid/other"),
      fixture(kind: .folder),
      fixture(space: "drive-2"),
      fixture(root: "root-2"),
    ]
    precondition(differentAccount.account != scope.account)
    precondition(differentAccount.handleDigest != scope.handleDigest)
    for target in differentTargets {
      precondition(target.account == scope.account)
      precondition(target.handleDigest != scope.handleDigest)
    }

    let composed = try fixture(root: "root-\u{00E9}")
    let decomposed = try fixture(root: "root-e\u{0301}")
    precondition(composed.handleDigest != decomposed.handleDigest)
    let left = try fixture(space: "ab", root: "c")
    let right = try fixture(space: "a", root: "bc")
    precondition(left.handleDigest != right.handleDigest)

    try requireInvalid { try fixture(account: "") }
    try requireInvalid { try fixture(root: String(repeating: "x", count: 4_097)) }
    try requireInvalid { try fixture(root: "root\u{0000}1") }

    let accountDelete = VaultKeychainRehearsal.accountQuery(scope.account)
    let handleDelete = VaultKeychainRehearsal.itemQuery(scope)
    let attrs = VaultKeychainRehearsal.metadataQuery(scope)
    let read = VaultKeychainRehearsal.protectedReadQuery(scope)

    for query in [accountDelete, handleDelete, attrs, read] {
      precondition(query[kSecClass as String] as? String == kSecClassGenericPassword as String)
      precondition(query[kSecAttrService as String] as? String == scope.account.service)
      precondition(query[kSecAttrSynchronizable as String] as? Bool == false)
      precondition(query[kSecValueData as String] == nil)
    }
    precondition(accountDelete[kSecAttrAccount as String] == nil)
    for query in [handleDelete, attrs, read] {
      precondition(query[kSecAttrAccount as String] as? String == scope.handleDigest)
    }
    for query in [accountDelete, handleDelete] {
      precondition(query[kSecMatchLimit as String] == nil)
      precondition(query[kSecReturnAttributes as String] == nil)
      precondition(query[kSecReturnData as String] == nil)
    }
    for query in [attrs, read] {
      precondition(query[kSecMatchLimit as String] as? String == kSecMatchLimitOne as String)
      precondition(query[kSecReturnRef as String] == nil)
      precondition(query[kSecReturnPersistentRef as String] == nil)
    }
    precondition(attrs[kSecReturnAttributes as String] as? Bool == true)
    precondition(attrs[kSecReturnData as String] == nil)
    precondition(read[kSecReturnData as String] as? Bool == true)
    precondition(read[kSecReturnAttributes as String] == nil)
    print("Synthetic vault scope and query fixtures passed")
  }

  private static func requireInvalid(_ create: () throws -> VaultKeychainRehearsalScope) throws {
    do {
      _ = try create()
      preconditionFailure("Invalid synthetic scope was accepted")
    } catch VaultKeychainRehearsalError.invalidScope {
      return
    }
  }

  private static func fixture(
    account: String = "synthetic-account", server: String = "https://example.invalid/cloud",
    kind: VaultKeychainRehearsalScope.Kind = .space, space: String = "drive-1",
    root: String = "root-1"
  ) throws -> VaultKeychainRehearsalScope {
    try VaultKeychainRehearsalScope(
      accountID: account, savedServer: server, kind: kind, spaceID: space, rootID: root)
  }
}
