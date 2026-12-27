import Foundation

public enum DrawioSceneError: Error, Equatable {
  case invalidDrawing
}

/// A read-only native projection of the first page of a Draw.io file.
public enum DrawioScene {
  public static let maximumBytes = 2 * 1_024 * 1_024
  private static let maximumCells = 256
  private static let maximumWaypoints = 64
  private static let maximumTextBytes = 4_096
  private static let coordinateLimit = -100_000.0...100_000.0
  private static let dimensionLimit = 0.01...100_000.0
  private static let strokeLimit = 0.25...64.0
  private static let defaultFontSize = 12.0
  private static let supportedArrows: Set<String> = ["none", "classic", "block", "open"]
  private static let simpleStyleKeys: Set<String> = [
    "shape", "text", "rectangle", "ellipse", "rhombus", "diamond",
    "strokeColor", "fillColor", "strokeWidth", "fontColor", "fontSize", "rotation",
    "endArrow", "html", "whiteSpace", "align", "verticalAlign",
  ]

  public static func read(_ bytes: Data) throws -> ExcalidrawScene {
    let document = try DrawioXML.read(bytes)
    if document.name == "mxGraphModel" { return try render(document, omittedPages: 0) }
    guard document.name == "mxfile", document.children.allSatisfy({ $0.name == "diagram" }),
      let page = document.children.first
    else { throw DrawioSceneError.invalidDrawing }
    let body = page.text.trimmingCharacters(in: .whitespacesAndNewlines)
    let model: DrawioNode
    switch (page.children.count, body.isEmpty) {
    case (0, false): model = try DrawioXML.read(DrawioXML.inflatePage(body))
    case (1, true): model = page.children[0]
    default: throw DrawioSceneError.invalidDrawing
    }
    return try render(model, omittedPages: document.children.count - 1)
  }

  private static func render(_ model: DrawioNode, omittedPages: Int) throws -> ExcalidrawScene {
    guard model.name == "mxGraphModel", model.children.count == 1,
      let root = model.children.first, root.name == "root", root.children.count <= maximumCells
    else { throw DrawioSceneError.invalidDrawing }
    let cells = root.children.compactMap(Cell.init)
    guard Set(cells.map(\.id)).count == cells.count else { throw DrawioSceneError.invalidDrawing }
    let layers = Set(cells.filter { $0.isLayer && $0.visible }.map(\.id))
    let projection = projectVertices(
      cells.filter { !$0.isEdge && !$0.isRoot && !$0.isLayer }, layers: layers)
    var elements: [ExcalidrawElement] = []
    var omitted = omittedPages + root.children.count - cells.count + projection.omitted
    for cell in cells where cell.isEdge {
      let element = edge(cell, layers: layers, vertices: projection.byID)
      if let element { elements.append(element) }
      if element == nil || cell.hasOmissions || !isBlank(cell.label) { omitted += 1 }
    }
    elements += projection.vertices + projection.labels
    return ExcalidrawScene.fromElements(elements, omitted: omitted)
  }

  private struct VertexProjection {
    var byID: [String: ExcalidrawElement] = [:]
    var vertices: [ExcalidrawElement] = []
    var labels: [ExcalidrawElement] = []
    var omitted = 0
  }

  private static func projectVertices(_ cells: [Cell], layers: Set<String>) -> VertexProjection {
    var result = VertexProjection()
    for cell in cells {
      guard let vertex = vertex(cell, layers: layers) else {
        result.omitted += 1
        continue
      }
      result.byID[cell.id] = vertex
      result.vertices.append(vertex)
      let label = label(cell, vertex: vertex)
      if let label { result.labels.append(label) }
      if cell.hasOmissions || (!isBlank(cell.label) && label == nil) { result.omitted += 1 }
    }
    return result
  }

  private static func vertex(_ cell: Cell, layers: Set<String>) -> ExcalidrawElement? {
    guard cell.isVertex, cell.visible, layers.contains(cell.parent ?? ""),
      let geometry = cell.geometry,
      geometry.attributes["relative"] != "1", geometry.children.isEmpty,
      let kind = cell.shapeKind, let origin = point(geometry),
      let width = number(geometry.attributes["width"], fallback: 0, limit: dimensionLimit),
      let height = number(geometry.attributes["height"], fallback: 0, limit: dimensionLimit),
      let appearance = appearance(cell)
    else { return nil }
    return ExcalidrawElement(
      kind: kind, x: origin.x, y: origin.y, width: width, height: height,
      angle: appearance.rotation,
      strokeWidth: appearance.strokeWidth, fontSize: defaultFontSize,
      strokeColor: appearance.stroke, fillColor: appearance.fill, text: nil, points: [])
  }

  private struct ShapeAppearance {
    let rotation: Double
    let strokeWidth: Double
    let stroke: String
    let fill: String
  }

  private static func appearance(_ cell: Cell) -> ShapeAppearance? {
    let textOnly = cell.style["text"] != nil || cell.style["shape"] == "text"
    guard let rotation = number(cell.style["rotation"], fallback: 0, limit: -360...360),
      let strokeWidth = number(cell.style["strokeWidth"], fallback: 1, limit: strokeLimit),
      let stroke = color(cell.style["strokeColor"], fallback: textOnly ? "transparent" : "#000000"),
      let fill = color(cell.style["fillColor"], fallback: textOnly ? "transparent" : "#ffffff")
    else { return nil }
    return ShapeAppearance(
      rotation: rotation * .pi / 180, strokeWidth: strokeWidth, stroke: stroke, fill: fill)
  }

  private static func label(_ cell: Cell, vertex: ExcalidrawElement) -> ExcalidrawElement? {
    let text = cell.label
    guard !isBlank(text), !text.contains("<"), text.utf8.count <= maximumTextBytes,
      let fontSize = number(cell.style["fontSize"], fallback: defaultFontSize, limit: 1...256),
      let fontColor = color(cell.style["fontColor"], fallback: "#000000")
    else { return nil }
    return ExcalidrawElement(
      kind: .text, x: vertex.x, y: vertex.y, width: vertex.width, height: vertex.height,
      angle: vertex.angle, strokeWidth: vertex.strokeWidth, fontSize: fontSize,
      strokeColor: fontColor, fillColor: "transparent", text: text, points: [])
  }

  private static func edge(
    _ cell: Cell, layers: Set<String>, vertices: [String: ExcalidrawElement]
  ) -> ExcalidrawElement? {
    guard !cell.isVertex, cell.visible, layers.contains(cell.parent ?? ""),
      let geometry = cell.geometry,
      let points = edgePoints(cell, geometry: geometry, vertices: vertices),
      let origin = points.first,
      let strokeWidth = number(cell.style["strokeWidth"], fallback: 1, limit: strokeLimit),
      let stroke = color(cell.style["strokeColor"], fallback: "#000000")
    else { return nil }
    return ExcalidrawElement(
      kind: cell.style["endArrow"] == "none" ? .line : .arrow,
      x: origin.x, y: origin.y, width: 0, height: 0, angle: 0, strokeWidth: strokeWidth,
      fontSize: defaultFontSize, strokeColor: stroke, fillColor: "transparent", text: nil,
      points: points.map { ExcalidrawPoint(x: $0.x - origin.x, y: $0.y - origin.y) })
  }

  private static func edgePoints(
    _ cell: Cell, geometry: DrawioNode, vertices: [String: ExcalidrawElement]
  ) -> [ExcalidrawPoint]? {
    let arrays = geometry.children.filter { $0.name == "Array" && $0.attributes["as"] == "points" }
    let stops = arrays.first?.children ?? []
    guard arrays.count <= 1, stops.count <= maximumWaypoints,
      let source = endpoint(cell, geometry: geometry, side: "source", vertices: vertices),
      let target = endpoint(cell, geometry: geometry, side: "target", vertices: vertices)
    else { return nil }
    let waypoints = stops.filter { $0.name == "mxPoint" }.compactMap(point)
    guard waypoints.count == stops.count else { return nil }
    let path = distinctPoints([source.point] + waypoints + [target.point])
    guard path.count >= 2 else { return nil }
    return usesSimpleRoute(cell, hasWaypoints: !waypoints.isEmpty)
      ? clipPath(path, source: source, target: target) : path
  }

  private static func usesSimpleRoute(_ cell: Cell, hasWaypoints: Bool) -> Bool {
    let route = cell.style["edgeStyle"]
    let curve = cell.style["curved"]
    let straight = route == nil || route == "none" || cell.style["noEdgeStyle"] == "1"
    let straightSegments = curve == nil || curve == "0"
    return straightSegments && (straight || hasWaypoints)
  }

  private static func distinctPoints(_ path: [ExcalidrawPoint]) -> [ExcalidrawPoint] {
    var result: [ExcalidrawPoint] = []
    for point in path where result.last != point {
      result.append(point)
    }
    return result
  }

  private static func clipPath(
    _ path: [ExcalidrawPoint], source: EdgeEndpoint, target: EdgeEndpoint
  ) -> [ExcalidrawPoint] {
    let start = boundaryPoint(source, toward: path[1])
    let end = boundaryPoint(target, toward: path[path.count - 2])
    // Overlapping bounds can reverse a straight connector after clipping.
    let direction =
      (end.x - start.x) * (target.point.x - source.point.x)
      + (end.y - start.y) * (target.point.y - source.point.y)
    guard path.count != 2 || direction > 0 else { return path }
    let clipped = distinctPoints([start] + path.dropFirst().dropLast() + [end])
    return clipped.count >= 2 ? clipped : path
  }

  private static func boundaryPoint(
    _ endpoint: EdgeEndpoint, toward neighbor: ExcalidrawPoint
  ) -> ExcalidrawPoint {
    guard let vertex = endpoint.vertex else { return endpoint.point }
    let dx = neighbor.x - endpoint.point.x
    let dy = neighbor.y - endpoint.point.y
    let x = abs(dx) / (vertex.width / 2)
    let y = abs(dy) / (vertex.height / 2)
    let extent: Double
    switch vertex.kind {
    case .rectangle: extent = max(x, y)
    case .diamond: extent = x + y
    case .ellipse: extent = hypot(x, y)
    default: extent = 0
    }
    guard extent >= 1 else { return endpoint.point }
    return ExcalidrawPoint(x: endpoint.point.x + dx / extent, y: endpoint.point.y + dy / extent)
  }

  private struct EdgeEndpoint {
    let point: ExcalidrawPoint
    let vertex: ExcalidrawElement?
  }

  private static func endpoint(
    _ cell: Cell, geometry: DrawioNode, side: String, vertices: [String: ExcalidrawElement]
  ) -> EdgeEndpoint? {
    let positions = geometry.children.filter {
      $0.name == "mxPoint" && $0.attributes["as"] == side + "Point"
    }
    if let id = cell.node.attributes[side] {
      guard let vertex = vertices[id] else { return nil }
      let center = ExcalidrawPoint(x: vertex.x + vertex.width / 2, y: vertex.y + vertex.height / 2)
      let clip = positions.isEmpty && vertex.angle == 0 && !hasAnchor(cell, side: side)
      return EdgeEndpoint(point: center, vertex: clip ? vertex : nil)
    }
    guard positions.count == 1, let position = positions.first, let coordinates = point(position)
    else { return nil }
    return EdgeEndpoint(point: coordinates, vertex: nil)
  }

  private static func hasAnchor(_ cell: Cell, side: String) -> Bool {
    let prefix = side == "source" ? "exit" : "entry"
    return cell.style.keys.contains { $0.hasPrefix(prefix) || $0 == side + "Port" }
  }

  private static func point(_ node: DrawioNode) -> ExcalidrawPoint? {
    guard let x = number(node.attributes["x"], fallback: 0, limit: coordinateLimit),
      let y = number(node.attributes["y"], fallback: 0, limit: coordinateLimit)
    else { return nil }
    return ExcalidrawPoint(x: x, y: y)
  }

  private static func color(_ value: String?, fallback: String) -> String? {
    guard let value, value != "default" else { return fallback }
    if value == "none" || value == "transparent" { return "transparent" }
    let bytes = value.utf8
    guard bytes.count == 7, bytes.first == 35,
      bytes.dropFirst().allSatisfy({
        (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
      })
    else { return nil }
    return value
  }

  private static func isBlank(_ text: String) -> Bool {
    text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private static func number(
    _ value: String?, fallback: Double, limit: ClosedRange<Double>
  ) -> Double? {
    let parsed =
      value.map { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? fallback
    guard let parsed, parsed.isFinite, limit.contains(parsed) else { return nil }
    return parsed
  }

  private struct Cell {
    let id: String
    let node: DrawioNode
    let label: String
    let style: [String: String]
    let shapeKind: ExcalidrawKind?
    let hasOmissions: Bool

    var parent: String? { node.attributes["parent"] }
    var isEdge: Bool { node.attributes["edge"] == "1" }
    var isVertex: Bool { node.attributes["vertex"] == "1" }
    private var isStructure: Bool { !isEdge && !isVertex && node.children.isEmpty }
    var isRoot: Bool { isStructure && id == "0" && parent == nil }
    var isLayer: Bool { isStructure && parent == "0" }
    var visible: Bool { node.attributes["visible"] != "0" }
    var geometry: DrawioNode? {
      guard node.children.count == 1, let child = node.children.first, child.name == "mxGeometry"
      else { return nil }
      return child
    }

    init?(_ candidate: DrawioNode) {
      let wrapper = candidate.name == "object" || candidate.name == "UserObject" ? candidate : nil
      let cell = (wrapper?.children.count == 1 ? wrapper?.children.first : nil) ?? candidate
      guard cell.name == "mxCell", let id = wrapper?.attributes["id"] ?? cell.attributes["id"],
        !isBlank(id)
      else { return nil }
      self.id = id
      self.node = cell
      self.label = wrapper?.attributes["label"] ?? cell.attributes["value"] ?? ""
      let tokens = (cell.attributes["style"] ?? "").split(separator: ";")
      var style: [String: String] = [:]
      for token in tokens {
        let parts = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        style[String(parts[0])] = parts.count == 2 ? String(parts[1]) : ""
      }
      self.style = style
      switch style["shape"] ?? tokens.first(where: { !$0.contains("=") }).map(String.init) ?? "" {
      case "", "rectangle", "text": self.shapeKind = .rectangle
      case "ellipse": self.shapeKind = .ellipse
      case "rhombus", "diamond": self.shapeKind = .diamond
      default: self.shapeKind = nil
      }
      self.hasOmissions =
        style.keys.contains { !simpleStyleKeys.contains($0) }
        || (style["endArrow"].map { !supportedArrows.contains($0) } ?? false)
        || cell.attributes["link"] != nil || wrapper?.attributes["link"] != nil
    }
  }
}
