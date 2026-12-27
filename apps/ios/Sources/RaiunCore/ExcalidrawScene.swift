import CoreFoundation
import Foundation

public enum ExcalidrawKind: String, Equatable, Sendable {
  case rectangle, diamond, ellipse, line, arrow, text, freedraw
}

public struct ExcalidrawPoint: Equatable, Sendable {
  public let x: Double
  public let y: Double
}

public struct ExcalidrawElement: Equatable, Sendable {
  public let kind: ExcalidrawKind
  public let x: Double
  public let y: Double
  public let width: Double
  public let height: Double
  public let angle: Double
  public let strokeWidth: Double
  public let fontSize: Double
  public let strokeColor: String
  public let fillColor: String
  public let text: String?
  public let points: [ExcalidrawPoint]
}

public enum ExcalidrawSceneError: Error, Equatable {
  case invalidDrawing
}

/// A portable preview of standalone scene geometry. Asset objects and link targets are never read.
public struct ExcalidrawScene: Equatable, Sendable {
  public let elements: [ExcalidrawElement]
  public let unsupportedCount: Int
  public let minX: Double
  public let minY: Double
  public let width: Double
  public let height: Double

  public static let maximumBytes = 2 * 1_024 * 1_024
  private static let maximumElements = 256
  private static let maximumElementPoints = 2_048
  private static let maximumTotalPoints = 8_192
  private static let maximumCoordinate = 100_000.0
  private static let maximumDepth = 24
  private static let maximumContainers = 16_384
  private static let maximumTextBytes = 4_096

  public static func read(_ bytes: Data) throws -> ExcalidrawScene {
    guard (1...maximumBytes).contains(bytes.count) else {
      throw ExcalidrawSceneError.invalidDrawing
    }
    try checkJSONShape(bytes)
    guard String(data: bytes, encoding: .utf8) != nil,
      let root = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
      root["type"] as? String == "excalidraw", number(root["version"]) == 2,
      let source = root["elements"] as? [Any], source.count <= maximumElements
    else { throw ExcalidrawSceneError.invalidDrawing }

    var elements: [ExcalidrawElement] = []
    var omitted = 0
    var pointCount = 0
    for raw in source {
      guard let item = raw as? [String: Any] else { throw ExcalidrawSceneError.invalidDrawing }
      if let flag = item["isDeleted"] {
        guard let value = flag as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else {
          throw ExcalidrawSceneError.invalidDrawing
        }
        if value.boolValue { continue }
      }
      guard let type = item["type"] as? String else { throw ExcalidrawSceneError.invalidDrawing }
      guard let kind = ExcalidrawKind(rawValue: type) else {
        omitted += 1
        continue
      }
      let element = try element(item, kind: kind)
      pointCount += element.points.count
      guard pointCount <= maximumTotalPoints else { throw ExcalidrawSceneError.invalidDrawing }
      elements.append(element)
    }
    return fromElements(elements, omitted: omitted)
  }

  static func fromElements(_ elements: [ExcalidrawElement], omitted: Int) -> ExcalidrawScene {
    let extent = elements.map(bounds)
    let envelope =
      extent.first.map { extent.dropFirst().reduce($0) { $0.union($1) } }
      ?? Bounds(left: 0, top: 0, right: 1, bottom: 1)
    return ExcalidrawScene(
      elements: elements, unsupportedCount: omitted, minX: envelope.left, minY: envelope.top,
      width: envelope.right - envelope.left, height: envelope.bottom - envelope.top)
  }

  // Validate depth before handing UTF-8 to a recursive JSON decoder. Delimiters inside strings
  // do not affect limits. The full decoder verifies the grammar after this capacity check.
  private static func checkJSONShape(_ bytes: Data) throws {
    var depth = 0
    var containers = 0
    var quoted = false
    var escaped = false
    for byte in bytes {
      if quoted {
        if escaped {
          escaped = false
        } else if byte == 92 {
          escaped = true
        } else if byte == 34 {
          quoted = false
        }
      } else {
        switch byte {
        case 34: quoted = true
        case 123, 91:
          depth += 1
          containers += 1
          guard depth <= maximumDepth, containers <= maximumContainers else {
            throw ExcalidrawSceneError.invalidDrawing
          }
        case 125, 93:
          depth -= 1
          guard depth >= 0 else { throw ExcalidrawSceneError.invalidDrawing }
        default: break
        }
      }
    }
    guard !quoted, depth == 0 else { throw ExcalidrawSceneError.invalidDrawing }
  }

  private static func element(
    _ item: [String: Any], kind: ExcalidrawKind
  ) throws -> ExcalidrawElement {
    let width = try bounded(item["width"], 0...maximumCoordinate)
    let height = try bounded(item["height"], 0...maximumCoordinate)
    let usesPoints = kind == .line || kind == .arrow || kind == .freedraw
    let points = usesPoints ? try points(item["points"]) : []
    guard usesPoints || (width > 0 && height > 0) else { throw ExcalidrawSceneError.invalidDrawing }

    let text = kind == .text ? item["text"] as? String : nil
    if kind == .text {
      guard let text, text.utf8.count <= maximumTextBytes else {
        throw ExcalidrawSceneError.invalidDrawing
      }
    }
    return ExcalidrawElement(
      kind: kind,
      x: try bounded(item["x"], -maximumCoordinate...maximumCoordinate),
      y: try bounded(item["y"], -maximumCoordinate...maximumCoordinate),
      width: width, height: height,
      angle: try bounded(item["angle"] ?? 0, (-2 * .pi)...(2 * .pi)),
      strokeWidth: try bounded(item["strokeWidth"] ?? 1, 0.25...64),
      fontSize: kind == .text ? try bounded(item["fontSize"], 1...256) : 20,
      strokeColor: try color(item["strokeColor"], fallback: "#1b1b1f"),
      fillColor: try color(item["backgroundColor"], fallback: "transparent"),
      text: text, points: points)
  }

  private static func points(_ value: Any?) throws -> [ExcalidrawPoint] {
    guard let array = value as? [Any], (2...maximumElementPoints).contains(array.count) else {
      throw ExcalidrawSceneError.invalidDrawing
    }
    let limit = -maximumCoordinate...maximumCoordinate
    return try array.map {
      guard let pair = $0 as? [Any], pair.count == 2 else {
        throw ExcalidrawSceneError.invalidDrawing
      }
      return ExcalidrawPoint(x: try bounded(pair[0], limit), y: try bounded(pair[1], limit))
    }
  }

  private static func color(_ raw: Any?, fallback: String) throws -> String {
    guard let raw else { return fallback }
    guard let value = raw as? String else { throw ExcalidrawSceneError.invalidDrawing }
    if value == "transparent" { return value }
    let utf8 = value.utf8
    guard utf8.count == 7, utf8.first == 35,
      utf8.dropFirst().allSatisfy({
        (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
      })
    else { throw ExcalidrawSceneError.invalidDrawing }
    return value
  }

  private static func number(_ raw: Any?) -> Double? {
    guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else {
      return nil
    }
    return value.doubleValue
  }

  private static func bounded(_ raw: Any?, _ range: ClosedRange<Double>) throws -> Double {
    guard let value = number(raw), value.isFinite, range.contains(value) else {
      throw ExcalidrawSceneError.invalidDrawing
    }
    return value
  }

  private static func bounds(_ element: ExcalidrawElement) -> Bounds {
    let halfWidth = element.width / 2
    let halfHeight = element.height / 2
    let centerX = element.x + halfWidth
    let centerY = element.y + halfHeight
    let cosine = cos(element.angle)
    let sine = sin(element.angle)
    let pad = element.strokeWidth / 2
    if element.kind == .ellipse {
      let radiusX = hypot(halfWidth * cosine, halfHeight * sine) + pad
      let radiusY = hypot(halfWidth * sine, halfHeight * cosine) + pad
      return Bounds(
        left: centerX - radiusX, top: centerY - radiusY, right: centerX + radiusX,
        bottom: centerY + radiusY)
    }
    let local: [ExcalidrawPoint]
    if !element.points.isEmpty {
      local = element.points
    } else if element.kind == .diamond {
      local = [
        .init(x: halfWidth, y: 0), .init(x: element.width, y: halfHeight),
        .init(x: halfWidth, y: element.height), .init(x: 0, y: halfHeight),
      ]
    } else {
      local = [
        .init(x: 0, y: 0), .init(x: element.width, y: 0),
        .init(x: 0, y: element.height), .init(x: element.width, y: element.height),
      ]
    }
    return local.reduce(
      into: Bounds(left: .infinity, top: .infinity, right: -.infinity, bottom: -.infinity)
    ) {
      let dx = $1.x - halfWidth
      let dy = $1.y - halfHeight
      let x = centerX + dx * cosine - dy * sine
      let y = centerY + dx * sine + dy * cosine
      $0 = $0.union(Bounds(left: x - pad, top: y - pad, right: x + pad, bottom: y + pad))
    }
  }

  private struct Bounds {
    let left: Double
    let top: Double
    let right: Double
    let bottom: Double

    func union(_ other: Bounds) -> Bounds {
      Bounds(
        left: min(left, other.left), top: min(top, other.top),
        right: max(right, other.right), bottom: max(bottom, other.bottom))
    }
  }
}
