#if RAIUN_VAULT_LINKED
  import Foundation
  import RaiunCore

  /// Store decrypted labels only for the lifetime of the active private view.
  struct VaultSnapshotListing {
    struct Row: Identifiable {
      let id = UUID()
      let folders: [String]
      let name: String
      let entry: EncryptedFolderSnapshot.Entry
    }

    let generation: UUID
    let rows: [Row]

    @MainActor
    init(
      snapshot: EncryptedFolderSnapshot,
      requireAccess: @MainActor () throws -> Void,
      decode: @MainActor (String) async throws -> String
    ) async throws {
      var rows: [Row] = []
      var labels: [String: String] = [:]
      for entry in snapshot.entries {
        var parts: [String] = []
        for encoded in entry.encodedPath {
          try Task.checkCancellation()
          try requireAccess()
          if let cached = labels[encoded] {
            parts.append(cached)
          } else {
            let name = try await decode(encoded)
            try requireAccess()
            labels[encoded] = name
            parts.append(name)
          }
        }
        guard let name = parts.popLast() else { throw EncryptedFolderSnapshot.Failure.invalid }
        rows.append(Row(folders: parts, name: name, entry: entry))
      }
      try requireAccess()
      self.generation = snapshot.generation
      self.rows = rows.sorted {
        if $0.folders != $1.folders { return $0.folders.lexicographicallyPrecedes($1.folders) }
        if $0.name != $1.name {
          return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        return $0.entry.encodedPath.lexicographicallyPrecedes($1.entry.encodedPath)
      }
    }
  }
#endif
