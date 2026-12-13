import Foundation

/// One interrupted ordinary note per window. A checkpoint holds no editor or access permit.
struct CloudNoteRecovery {
  struct Key: Equatable {
    let scene: AppLockSceneState.ID
    let generation: UUID
    let lockEpoch: UUID
    let resource: [Data]
    let url: Data
    let version: Data
    let source: Data
    let draftRevision: UUID?
  }

  private var pending: [AppLockSceneState.ID: (key: Key, bytes: Data)] = [:]

  func restored(for key: Key) -> Data? {
    guard let entry = pending[key.scene], entry.key == key else { return nil }
    return entry.bytes
  }

  mutating func record(_ bytes: Data, for key: Key, savedBytes: Data) {
    guard (try? OCNoteImport.validateBytes(bytes)) != nil else { return }
    if bytes == savedBytes {
      discard(key)
    } else {
      pending[key.scene] = (key, bytes)
    }
  }

  mutating func discard(_ key: Key) {
    if pending[key.scene]?.key == key { clear(scene: key.scene) }
  }

  mutating func clear(scene: AppLockSceneState.ID) {
    pending[scene] = nil
  }

  mutating func clearAll() {
    pending.removeAll()
  }
}
