import Foundation
import RaiunCore
import SwiftUI

/// Draws only the admitted standalone geometry from the portable scene parser.
struct NativeDrawingCanvas: View {
  let scene: ExcalidrawScene
  let name: String

  var body: some View {
    Canvas { context, size in
      let bounds = drawingBounds
      let side = min(size.width, size.height) * 0.92
      let scale = side / max(bounds.width, bounds.height, 1)
      guard scale > 0 else { return }
      context.translateBy(x: size.width / 2, y: size.height / 2)
      context.scaleBy(x: scale, y: scale)
      context.translateBy(x: -bounds.midX, y: -bounds.midY)
      for element in scene.elements {
        draw(element, in: context)
      }
    }
    .aspectRatio(1, contentMode: .fit)
    .background(.white)
    .clipped()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Text(verbatim: name))
    .accessibilityAddTraits(.isImage)
  }

  private var drawingBounds: CGRect {
    var bounds = CGRect(x: scene.minX, y: scene.minY, width: scene.width, height: scene.height)
    for arrow in scene.elements where arrow.kind == .arrow {
      guard let head = arrowhead(for: arrow) else { continue }
      let halfWidth = CGFloat(arrow.width / 2)
      let halfHeight = CGFloat(arrow.height / 2)
      let transform = CGAffineTransform(
        translationX: CGFloat(arrow.x) + halfWidth, y: CGFloat(arrow.y) + halfHeight
      ).rotated(by: CGFloat(arrow.angle)).translatedBy(x: -halfWidth, y: -halfHeight)
      let tipBounds = head.applying(transform).boundingRect
      let radius = CGFloat(arrow.strokeWidth / 2)
      bounds = bounds.union(tipBounds.insetBy(dx: -radius, dy: -radius))
    }
    return bounds
  }

  private func draw(_ element: ExcalidrawElement, in context: GraphicsContext) {
    let width = CGFloat(element.width)
    let height = CGFloat(element.height)
    let frame = CGRect(x: 0, y: 0, width: width, height: height)
    let stroke = color(element.strokeColor)
    var local = context
    local.translateBy(x: CGFloat(element.x) + width / 2, y: CGFloat(element.y) + height / 2)
    local.rotate(by: .radians(element.angle))
    local.translateBy(x: -width / 2, y: -height / 2)
    if let text = element.text, element.kind == .text {
      local.clip(to: Path(frame))
      let label = Text(verbatim: text)
        .font(.system(size: CGFloat(element.fontSize)))
        .foregroundColor(stroke)
      if name.lowercased().hasSuffix(".drawio") {
        local.draw(label, at: CGPoint(x: frame.midX, y: frame.midY), anchor: .center)
      } else {
        local.draw(label, in: frame)
      }
      return
    }
    let path: Path
    switch element.kind {
    case .rectangle:
      path = Path(frame)
    case .ellipse:
      path = Path(ellipseIn: frame)
    case .diamond:
      path = Path {
        $0.move(to: CGPoint(x: width / 2, y: 0))
        $0.addLine(to: CGPoint(x: width, y: height / 2))
        $0.addLine(to: CGPoint(x: width / 2, y: height))
        $0.addLine(to: CGPoint(x: 0, y: height / 2))
        $0.closeSubpath()
      }
    case .line, .arrow, .freedraw:
      path = Path { trace in
        trace.addLines(element.points.map(point))
        if let head = arrowhead(for: element) { trace.addPath(head) }
      }
    case .text: return
    }
    if element.points.isEmpty && element.fillColor != "transparent" {
      local.fill(path, with: .color(color(element.fillColor)))
    }
    local.stroke(
      path, with: .color(stroke),
      style: StrokeStyle(lineWidth: CGFloat(element.strokeWidth), lineCap: .round, lineJoin: .round)
    )
  }

  private func arrowhead(for element: ExcalidrawElement) -> Path? {
    guard element.kind == .arrow, let end = element.points.last,
      let before = element.points.dropLast().last(where: { $0 != end })
    else { return nil }
    let dx = end.x - before.x
    let dy = end.y - before.y
    let magnitude = hypot(dx, dy)
    guard magnitude > 0 else { return nil }
    let length = min(magnitude, max(6, element.strokeWidth * 3))
    let x = dx / magnitude * length
    let y = dy / magnitude * length
    return Path {
      $0.move(to: CGPoint(x: end.x - x + y * 0.4, y: end.y - y - x * 0.4))
      $0.addLine(to: point(end))
      $0.addLine(to: CGPoint(x: end.x - x - y * 0.4, y: end.y - y + x * 0.4))
    }
  }

  private func point(_ point: ExcalidrawPoint) -> CGPoint {
    CGPoint(x: point.x, y: point.y)
  }

  private func color(_ value: String) -> Color {
    guard let rgb = UInt32(value.dropFirst(), radix: 16) else { return .clear }
    return Color(
      red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255,
      blue: Double(rgb & 255) / 255)
  }
}
