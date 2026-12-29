#if RAIUN_VAULT_LINKED
  import RaiunCore

  extension EncryptedStillImageFormat {
    func admitsSource(width: Int, height: Int) -> Bool {
      // A current 24 MP iPhone photo is 5,712 × 4,284. Retain the more
      // conservative raster budget for the PNG and WebP decoders.
      let cameraFormat = self == .jpeg || self == .heic
      let edgeLimit = cameraFormat ? 6_144 : 4_096
      let pixelLimit = cameraFormat ? 25_000_000 : 8_388_608
      return (1...edgeLimit).contains(width) && (1...edgeLimit).contains(height)
        && width * height <= pixelLimit
    }

    func matchesStillImageContainer(_ content: borrowing VaultContentBytes) -> Bool {
      guard (4...VaultCodecOwner.maximumMediaBytes).contains(content.count), !Task.isCancelled
      else { return false }
      switch self {
      case .jpeg:
        let end = content.count - 2
        return content[0] == 0xff && content[1] == 0xd8
          && content[end] == 0xff && content[end + 1] == 0xd9
      case .png:
        return Self.isSingleFramePNG(content)
      case .heic:
        return Self.isStillHEIC(content)
      case .webP:
        return Self.isSingleFrameWebP(content)
      }
    }

    private static func isSingleFramePNG(_ content: borrowing VaultContentBytes) -> Bool {
      let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
      guard content.count >= signature.count else { return false }
      for index in signature.indices where content[index] != signature[index] { return false }
      var offset = signature.count
      while !Task.isCancelled, content.count - offset >= 12 {
        let size = Int(bigEndianWord(content, at: offset))
        guard size <= content.count - offset - 12 else { return false }
        switch bigEndianWord(content, at: offset + 4) {
        // Reject APNG even if the native decoder reports only its fallback image.
        case 0x6163_544c, 0x6663_544c, 0x6664_4154:  // acTL, fcTL, fdAT
          return false
        case 0x4945_4e44:  // IEND
          return size == 0 && offset + 12 == content.count
        default:
          offset += size + 12
        }
      }
      return false
    }

    private static func isStillHEIC(_ content: borrowing VaultContentBytes) -> Bool {
      guard content.count >= 16, bigEndianWord(content, at: 4) == 0x6674_7970  // ftyp
      else { return false }
      let brandBoxSize = Int(bigEndianWord(content, at: 0))
      guard (16...content.count).contains(brandBoxSize), brandBoxSize.isMultiple(of: 4)
      else { return false }
      var hasStillBrand = false
      for offset in stride(from: 8, to: brandBoxSize, by: 4) where offset != 12 {
        guard !Task.isCancelled else { return false }
        switch bigEndianWord(content, at: offset) {
        case 0x6865_6963, 0x6865_6978:  // heic, heix
          hasStillBrand = true
        case 0x6d73_6631, 0x6865_7663, 0x6865_7678, 0x6865_766d, 0x6865_7673:  // msf1, hevc/x/m/s
          return false
        default:
          break
        }
      }
      guard hasStillBrand else { return false }

      // Inspect the top-level framing before asking ImageIO to parse the
      // image. Auxiliary image items can live inside the single meta box.
      var offset = brandBoxSize
      var hasMetadata = false
      while !Task.isCancelled, content.count - offset >= 8 {
        let remaining = content.count - offset
        let shortSize = Int(bigEndianWord(content, at: offset))
        let size: Int
        if shortSize == 1 {
          guard remaining >= 16, bigEndianWord(content, at: offset + 8) == 0 else { return false }
          size = Int(bigEndianWord(content, at: offset + 12))
          guard (16...remaining).contains(size) else { return false }
        } else {
          guard (8...remaining).contains(shortSize) else { return false }
          size = shortSize
        }
        switch bigEndianWord(content, at: offset + 4) {
        case 0x6674_7970, 0x6d6f_6f76, 0x6d6f_6f66:  // ftyp, moov, moof
          return false
        case 0x6d65_7461:  // meta
          guard !hasMetadata, size >= (shortSize == 1 ? 20 : 12) else { return false }
          hasMetadata = true
        default:
          break
        }
        offset += size
      }
      return !Task.isCancelled && hasMetadata && offset == content.count
    }

    private static func isSingleFrameWebP(_ content: borrowing VaultContentBytes) -> Bool {
      guard content.count >= 20,
        bigEndianWord(content, at: 0) == 0x5249_4646,  // RIFF
        Int(bigEndianWord(content, at: 4).byteSwapped) == content.count - 8,
        bigEndianWord(content, at: 8) == 0x5745_4250  // WEBP
      else { return false }
      var offset = 12
      var hasImage = false
      while !Task.isCancelled, content.count - offset >= 8 {
        let size = Int(bigEndianWord(content, at: offset + 4).byteSwapped)
        let padding = size % 2
        guard size + padding <= content.count - offset - 8,
          padding == 0 || content[offset + 8 + size] == 0
        else { return false }
        switch bigEndianWord(content, at: offset) {
        case 0x5650_3858:  // VP8X
          guard offset == 12, size == 10, content[offset + 8] & 0xc3 == 0,
            EncryptedStillImageFormat.webP.admitsSource(
              width: littleEndianDimension(content, at: offset + 12),
              height: littleEndianDimension(content, at: offset + 15))
          else { return false }
        case 0x5650_3820, 0x5650_384c:  // VP8 , VP8L
          guard size > 0, !hasImage else { return false }
          hasImage = true
        case 0x414e_494d, 0x414e_4d46:  // ANIM, ANMF
          return false
        default:
          break
        }
        offset += 8 + size + padding
      }
      return !Task.isCancelled && hasImage && offset == content.count
    }

    private static func bigEndianWord(
      _ content: borrowing VaultContentBytes, at offset: Int
    ) -> UInt32 {
      (UInt32(content[offset]) << 24) | (UInt32(content[offset + 1]) << 16)
        | (UInt32(content[offset + 2]) << 8) | UInt32(content[offset + 3])
    }

    private static func littleEndianDimension(
      _ content: borrowing VaultContentBytes, at offset: Int
    ) -> Int {
      1 + Int(content[offset]) + (Int(content[offset + 1]) << 8) + (Int(content[offset + 2]) << 16)
    }
  }
#endif
