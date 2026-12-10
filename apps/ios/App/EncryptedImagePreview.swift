#if RAIUN_VAULT_LINKED
  import SwiftUI

  struct EncryptedImagePreview: View {
    @Environment(\.dynamicTypeSize) private var textSize
    let image: VaultStillImage
    var label: LocalizedStringKey = "Encrypted image preview"
    var viewportHeight: CGFloat = 280
    @State private var transform = EncryptedImageZoomState()
    @State private var dragStart: EncryptedImageZoomOffset?
    @State private var zoomStart: CGFloat?
    @State private var imageBounds = EncryptedImageZoomViewport(width: 0, height: 0)

    var body: some View {
      let controls =
        textSize.isAccessibilitySize
        ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 12))
      VStack(spacing: 8) {
        controls {
          Button {
            transform.zoom(by: 1 / 1.25, within: imageBounds)
          } label: {
            Label("Zoom out", systemImage: "minus.magnifyingglass")
              .frame(minHeight: 44)
              .contentShape(Rectangle())
          }
          .disabled(transform.scale <= EncryptedImageZoomState.minimumScale)

          Text(transform.scale, format: .percent.precision(.fractionLength(0)))
            .font(.caption.monospacedDigit())

          Button {
            transform.zoom(by: 1.25, within: imageBounds)
          } label: {
            Label("Zoom in", systemImage: "plus.magnifyingglass")
              .frame(minHeight: 44)
              .contentShape(Rectangle())
          }
          .disabled(transform.scale >= EncryptedImageZoomState.maximumScale)
        }
        .buttonStyle(.borderless)

        GeometryReader { geometry in
          let fitted = fittedSize(in: geometry.size)
          let bounds = EncryptedImageZoomViewport(
            width: Double(fitted.width), height: Double(fitted.height))
          Image(image.bitmap, scale: 1, label: Text(label))
            .resizable()
            .scaledToFit()
            .frame(width: fitted.width, height: fitted.height)
            .scaleEffect(CGFloat(transform.scale))
            .offset(x: CGFloat(transform.offset.x), y: CGFloat(transform.offset.y))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
              DragGesture(minimumDistance: 8)
                .onChanged { value in
                  if dragStart == nil { dragStart = transform.offset }
                  transform.setOffset(
                    EncryptedImageZoomOffset(
                      x: (dragStart ?? .zero).x + Double(value.translation.width),
                      y: (dragStart ?? .zero).y + Double(value.translation.height)),
                    within: bounds)
                }
                .onEnded { _ in dragStart = nil },
              including: transform.scale > 1 ? .gesture : .none
            )
            .simultaneousGesture(
              MagnifyGesture()
                .onChanged { value in
                  if zoomStart == nil { zoomStart = CGFloat(transform.scale) }
                  transform.setScale(
                    Double((zoomStart ?? 1) * value.magnification), within: bounds)
                }
                .onEnded { _ in zoomStart = nil }
            )
            .accessibilityHint("Use Zoom in and Zoom out to change magnification.")
            .onAppear { imageBounds = bounds }
            .onChange(of: geometry.size) { _, _ in
              imageBounds = bounds
              transform.setOffset(transform.offset, within: bounds)
            }
        }
        .frame(height: viewportHeight)
        .clipped()
      }
      .padding(.horizontal)
      .onDisappear {
        transform.reset()
        dragStart = nil
        zoomStart = nil
        imageBounds = EncryptedImageZoomViewport(width: 0, height: 0)
      }
    }

    private func fittedSize(in container: CGSize) -> CGSize {
      let imageWidth = CGFloat(image.bitmap.width)
      let imageHeight = CGFloat(image.bitmap.height)
      guard imageWidth > 0, imageHeight > 0, container.width > 0, container.height > 0 else {
        return .zero
      }
      let fit = min(container.width / imageWidth, container.height / imageHeight)
      return CGSize(width: imageWidth * fit, height: imageHeight * fit)
    }
  }
#endif
