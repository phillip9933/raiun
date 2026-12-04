#if RAIUN_VAULT_LINKED
  import Darwin

  @MainActor
  final class VaultPasswordBuffer {
    private var bytes: [UInt8]

    init(_ input: String) { bytes = Array(input.utf8) }

    func take() -> [UInt8] {
      var result: [UInt8] = []
      swap(&result, &bytes)
      return result
    }

    func wipe() {
      bytes.withUnsafeMutableBytes { buffer in
        if let address = buffer.baseAddress {
          _ = memset_s(address, buffer.count, 0, buffer.count)
        }
      }
      bytes.removeAll(keepingCapacity: false)
    }
  }
#endif
