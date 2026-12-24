import Foundation
import RaiunCore

/// Android stores its HTTPS endpoint without a trailing slash or default port.
/// Derive this value only for the wire binding. Keep the account URL unchanged.
enum DraftHandoffBinding {
  static func server(_ url: URL) throws -> String {
    guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
      parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
    else { throw DraftHandoffError.invalidBinding }
    parts.scheme = "https"
    parts.host = host.lowercased()
    if parts.port == 443 { parts.port = nil }
    if parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
    guard let value = parts.url?.absoluteString else { throw DraftHandoffError.invalidBinding }
    return value
  }
}

struct DraftHandoffCode: CustomStringConvertible, CustomDebugStringConvertible {
  let filename: String
  let code: String
  var description: String { "DraftHandoffCode" }
  var debugDescription: String { description }
}

struct DraftHandoffSelection: Identifiable, Sendable {
  let id = UUID()
  let access: NewTextDraftAccess
  let target: FileActionsTarget
  let destination: OrdinaryFolderDestination
  let scene: AppLockSceneState.ID

  static func accepts(_ item: CloudItem, in space: CloudSpace, folder: URL) -> Bool {
    guard space.isPersonal == true, space.isProject != true,
      FileVersionsContext.sameURL(folder, space.davRoot),
      item.name.lowercased().hasSuffix(".raiundraft"),
      let size = item.size, size > 0, size <= Int64(DraftHandoffCodec.maxBytes),
      FileVersionsContext.ordinaryVersion(item),
      (try? OrdinaryFileCopyReader.validateSource(item)) != nil
    else { return false }
    return FileVersionsContext.sameURL(space.davRoot.appendingPathComponent(item.name), item.url)
  }

  @MainActor
  init?(item: CloudItem, scene: AppLockSceneState.ID?, store: AppStore) {
    guard let scene, let access = try? store.openLocalTextDrafts(ownerScene: scene),
      let destination = store.folderDestination(),
      Self.accepts(item, in: destination.space, folder: destination.folder)
    else { return nil }
    self.access = access
    self.scene = scene
    self.destination = destination
    target = FileActionsTarget(
      session: destination.session, space: destination.space, folder: destination.folder, item: item
    )
    guard isCurrent(in: store) else { return nil }
  }

  @MainActor
  func isCurrent(in store: AppStore) -> Bool {
    store.isLocalTextDraftAccessCurrent(access) && store.folderDestinationIsCurrent(destination)
      && store.handoffPersonalIsCurrent(target.space) && target.isCurrent(in: store)
  }
}

struct ReceivedDraftName {
  let kind: NewTextDraftKind
  let base: String

  init(_ original: String) throws {
    guard let dot = original.lastIndex(of: ".") else { throw CloudError.invalidName }
    switch original[original.index(after: dot)...].lowercased() {
    case "txt": kind = .plainText
    case "md", "markdown": kind = .markdown
    case "ocnote": kind = .openCloudNote
    default: throw CloudError.invalidName
    }
    // The local editor's basename rules are narrower than Android's. Never
    // interpret an imported name as a path, or reuse the original as a target.
    let stem = String(original[..<dot])
    let marked = String(localized: "\(stem) (draft)")
    if !stem.isEmpty, marked.utf8.count <= 248,
      marked.rangeOfCharacter(
        from: CharacterSet(charactersIn: ".%:?#/\\").union(.controlCharacters)) == nil,
      (try? OrdinaryFileCopyReader.validateName(marked)) != nil
    {
      base = marked
    } else {
      base = "Raiun-" + UUID().uuidString.lowercased()
    }
  }
}

extension AppStore {
  var draftHandoffPersonal: CloudSpace? {
    let personal = spaces.filter { $0.isPersonal == true }
    guard personal.count == 1, let space = personal.first, space.isProject != true else {
      return nil
    }
    return space
  }

  func handoffPersonalIsCurrent(_ space: CloudSpace) -> Bool {
    guard let current = draftHandoffPersonal else { return false }
    return space == current && FileVersionsContext.sameSpace(space, current)
  }

  func publishDraftHandoff(
    _ sealed: SealedDraftHandoff, account: SavedAccount, source: OrdinaryFolderDestination,
    personal: CloudSpace, lease: ScanBatchAdmission, check: @escaping FileUploadStart
  ) async throws -> DraftHandoffCode {
    try check()
    let client = makeClient(account)
    let name = "Raiun-" + UUID().uuidString.lowercased() + ".raiundraft"
    let url = try client.childURL(name: name, parent: personal.davRoot, in: personal)
    let receipt = GeneratedUploadReceipt()
    guard DraftHandoffCodec.hasEnvelope(sealed.bytes),
      let transfer = library.upload(
        generated: sealed.bytes, maximumBytes: Int64(DraftHandoffCodec.maxBytes),
        contentType: "application/octet-stream", name: name, destination: url,
        space: personal, account: account, condition: .createOnly,
        checkAdmission: { try lease.require() }, receipt: receipt,
        beforeSubmit: {
          try lease.require()
          try check()
        },
        credential: {
          try lease.require()
          try check()
          let credential = try await self.credential(account)
          try lease.require()
          try check()
          if !FileVersionsContext.sameSpace(source.space, personal)
            || !FileVersionsContext.sameURL(source.folder, personal.davRoot)
          {
            try await client.verifyNewTextDraftFolder(
              source.folder, expectedID: source.folderItemID, in: source.space,
              credential: credential)
            try lease.require()
            try check()
          }
          try await client.verifyDraftHandoffRoot(personal, credential: credential)
          try lease.require()
          try check()
          return credential
        })
    else { throw TextDraftError.changed }
    let transfers = library
    await withTaskCancellationHandler {
      await transfers.waitForAccountTask(transfer)
    } onCancel: {
      lease.revoke()
      Task { @MainActor in transfers.cancel(transfer) }
    }
    try lease.require()
    try check()
    guard receipt.result == .uploaded else { throw CloudError.network }
    let authorization = try await credential(account)
    try lease.require()
    try check()
    try await client.verifyDraftHandoffCopy(
      named: name, expected: sealed.bytes, in: personal, credential: authorization
    ) {
      try lease.require()
      try await check()
    }
    try lease.require()
    try check()
    return DraftHandoffCode(filename: name, code: sealed.code)
  }

  func receiveDraftHandoff(
    _ selection: DraftHandoffSelection, code: String
  ) async throws -> NewTextDraftSession {
    guard DraftHandoffCodec.isValidCode(code) else { throw DraftHandoffError.invalidCode }
    let check: @MainActor @Sendable () throws -> Void = { [weak self] in
      try Task.checkCancellation()
      guard let self, selection.isCurrent(in: self) else { throw CancellationError() }
    }
    try check()
    let target = selection.target
    let account = target.session.account
    let client = makeClient(account)
    let credential = try await self.credential(account)
    try check()
    let copy = try await checkedSearchResult(context: target.session) {
      try await check()
      try await client.verifyDraftHandoffRoot(target.space, credential: credential)
      return try await OrdinaryFileCopyReader(account: client.account).read(
        for: target.item, in: target.space, credential: credential,
        requireCurrent: { try await check() })
    }
    try check()
    let opened = try DraftHandoffCodec.open(
      serverURL: DraftHandoffBinding.server(account.server), driveID: target.space.id,
      bytes: copy.bytes,
      code: code)
    let name = try ReceivedDraftName(opened.name)
    let session = try await prepareNewTextDraft(
      in: selection.destination, ownerScene: selection.scene, kind: name.kind)
    try check()
    let saved: SavedNewTextDraft
    if name.kind == .openCloudNote {
      saved = try saveLocalNoteDraft(
        baseName: name.base, body: Data(opened.text.utf8), in: session, revision: nil)
    } else {
      saved = try saveLocalTextDraft(
        baseName: name.base, text: opened.text, in: session, revision: nil)
    }
    return try openLocalTextDraft(saved.summary, access: selection.access)
  }
}
