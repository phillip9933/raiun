import Foundation

/// A browser extension, independent of MIME-specific server document providers.
public enum OpenCloudWebApp: String, CaseIterable, Sendable {
  case workflow = "document-workflow"
  case notes, archive, forms
  case duplicates = "oc-duplicates"
  case excalidraw
  case drawIO = "draw-io"

  public var extensions: [String] {
    switch self {
    case .workflow, .notes, .duplicates: []
    case .archive: ["zip", "tar", "tgz", "gz"]
    case .forms: ["ocform"]
    case .excalidraw: ["excalidraw"]
    case .drawIO: ["drawio", "vsdx"]
    }
  }

  public static func forFile(_ name: String) -> Self? {
    guard let dot = name.lastIndex(of: ".") else { return nil }
    let suffix = name[name.index(after: dot)...].lowercased()
    return allCases.first { $0.extensions.contains(suffix) }
  }
}

public enum WebAppDestination: String, Sendable {
  case inbox = "document-workflow/inbox"
  case documents = "document-workflow/documents"
  case activity = "document-workflow/activity"
  case notes
  case duplicates = "oc-duplicates/duplicates"

  var app: OpenCloudWebApp {
    switch self {
    case .inbox, .documents, .activity: .workflow
    case .notes: .notes
    case .duplicates: .duplicates
    }
  }
}

public struct OpenCloudWebApps: Sendable {
  public let apps: [OpenCloudWebApp]

  private struct Configuration: Decodable {
    let advertised: [Advertisement]?
    enum CodingKeys: String, CodingKey { case advertised = "external_apps" }
  }

  private struct Advertisement: Decodable {
    let id: String
    let path: String
    let disabled: Bool?

    var app: OpenCloudWebApp? {
      guard disabled != true, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return nil
      }
      // The server uses the installation directory, including an optional dist/ root.
      var key = id
      if key.hasSuffix("/dist") { key.removeLast("/dist".count) }
      if key.hasPrefix("web-app-") { key.removeFirst("web-app-".count) }
      return OpenCloudWebApp(rawValue: key)
    }
  }

  public init(configuration: Data) throws {
    guard let config = try? JSONDecoder().decode(Configuration.self, from: configuration) else {
      throw CloudError.invalidResponse
    }
    let supported = Set((config.advertised ?? []).compactMap(\.app))
    apps = OpenCloudWebApp.allCases.filter { supported.contains($0) }
  }

  /// Do not use the supplied JavaScript entrypoint or app configuration as a destination.
  public func destination(_ target: WebAppDestination, on server: URL) throws -> URL {
    guard apps.contains(target.app) else { throw CloudError.invalidResponse }
    let policy = try EndpointPolicy(server: server)
    let url = server.appendingPathComponent(target.rawValue, isDirectory: false)
    try policy.sameOrigin(url)
    return url
  }
}
