#if RAIUN_VAULT_LINKED
  import Foundation
  import RaiunCore

  /// Bounds each Markdown parse without changing the source saved by the editor.
  enum VaultMarkdownPreviewPages {
    static let pageByteLimit = 16 * 1_024

    static func pages(for source: String) -> [String]? {
      guard source.utf8.count <= EncryptedOfflineFileEnvelope.maximumPlaintextBytes else {
        return nil
      }
      let bytes = Array(source.utf8)
      guard !bytes.isEmpty else { return [""] }

      var pages: [String] = []
      var start = 0
      while start < bytes.count {
        var end = min(start + pageByteLimit, bytes.count)
        if end < bytes.count {
          // Do not split a UTF-8 scalar. Prefer a line ending in the latter half
          // of the page, but allow long lines to span pages.
          while bytes[end] & 0xc0 == 0x80 { end -= 1 }
          let searchStart = start + pageByteLimit / 2
          if let newline = bytes[searchStart..<end].lastIndex(of: 0x0a) {
            end = newline + 1
          }
        }
        pages.append(String(decoding: bytes[start..<end], as: UTF8.self))
        start = end
      }
      return pages
    }
  }
#endif
