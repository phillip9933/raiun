#if RAIUN_VAULT_LINKED
  import Foundation

  struct EncryptedImageZoomOffset: Equatable {
    let x: Double
    let y: Double

    static let zero = Self(x: 0, y: 0)
  }

  struct EncryptedImageZoomViewport {
    let width: Double
    let height: Double
  }

  /// Presentation-only transform for the already bounded encrypted-image bitmap.
  struct EncryptedImageZoomState: Equatable {
    private(set) var scale: Double = 1
    private(set) var offset = EncryptedImageZoomOffset.zero

    static let minimumScale: Double = 1
    static let maximumScale: Double = 5

    mutating func zoom(by factor: Double, within viewport: EncryptedImageZoomViewport) {
      guard factor.isFinite, factor > 0 else { return }
      setScale(min(Self.maximumScale, scale * factor), within: viewport)
    }

    mutating func setScale(_ proposed: Double, within viewport: EncryptedImageZoomViewport) {
      guard proposed.isFinite else { return }
      scale = min(Self.maximumScale, max(Self.minimumScale, proposed))
      clampOffset(within: viewport)
    }

    mutating func setOffset(
      _ proposed: EncryptedImageZoomOffset, within viewport: EncryptedImageZoomViewport
    ) {
      guard proposed.x.isFinite, proposed.y.isFinite else { return }
      offset = proposed
      clampOffset(within: viewport)
    }

    mutating func reset() {
      scale = Self.minimumScale
      offset = .zero
    }

    private mutating func clampOffset(within viewport: EncryptedImageZoomViewport) {
      let maxX = max(0, viewport.width * (scale - 1) / 2)
      let maxY = max(0, viewport.height * (scale - 1) / 2)
      offset = EncryptedImageZoomOffset(
        x: min(maxX, max(-maxX, offset.x)),
        y: min(maxY, max(-maxY, offset.y)))
    }
  }
#endif
