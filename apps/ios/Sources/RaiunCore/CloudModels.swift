import Foundation

public struct CloudAccount: Identifiable, Codable, Hashable, Sendable {
  public let id: String
  public let server: URL
  public let displayName: String

  public init(id: String, server: URL, displayName: String) {
    self.id = id
    self.server = server
    self.displayName = displayName
  }
}

public struct CloudSpace: Identifiable, Codable, Hashable, Sendable {
  public let id: String
  public let name: String
  public let davRoot: URL
  public let rootItemID: String
  /// Discovery hint for read-only entry visibility, never permission to access a Space.
  /// Older decoded Spaces and unknown Graph types retain nil.
  public let isProject: Bool?
  /// Explicit server discovery hint. Unknown and older decoded types retain nil.
  public let isPersonal: Bool?
  public private(set) var presentation: CloudSpacePresentation? = nil

  enum CodingKeys: String, CodingKey {
    case id, name, davRoot, rootItemID, isProject, isPersonal
  }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.id == rhs.id && lhs.name == rhs.name && lhs.davRoot == rhs.davRoot
      && lhs.rootItemID == rhs.rootItemID && lhs.isProject == rhs.isProject
      && lhs.isPersonal == rhs.isPersonal
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(id)
    hasher.combine(name)
    hasher.combine(davRoot)
    hasher.combine(rootItemID)
    hasher.combine(isProject)
    hasher.combine(isPersonal)
  }

  public init(
    id: String, name: String, davRoot: URL, rootItemID: String, isProject: Bool? = nil,
    isPersonal: Bool? = nil, presentation: CloudSpacePresentation? = nil
  ) {
    self.id = id
    self.name = name
    self.davRoot = davRoot
    self.rootItemID = rootItemID
    self.isProject = isProject
    self.isPersonal = isPersonal
    self.presentation = presentation
  }
}

public struct CloudItem: Identifiable, Codable, Hashable, Sendable {
  public enum ListedFileType: CaseIterable, Hashable, Sendable {
    case image, video, audio, pdf

    init?(mediaType: String) {
      switch mediaType {
      case _ where mediaType.hasPrefix("image/"): self = .image
      case _ where mediaType.hasPrefix("video/"): self = .video
      case _ where mediaType.hasPrefix("audio/"): self = .audio
      case "application/pdf": self = .pdf
      default: return nil
      }
    }
  }

  public let id: String
  public let name: String
  public let url: URL
  public let isFolder: Bool
  public let size: Int64?
  public let modifiedAt: Date?
  public let etag: String?
  public let permissions: String?
  public let isEncryptedBoundary: Bool
  /// Listing hints used only for presentation. They do not enter admission or persisted records.
  public private(set) var listedContentType: String? = nil
  public private(set) var listedCreationDate: Date? = nil
  public var listedFileType: ListedFileType? {
    listedContentType.flatMap(ListedFileType.init(mediaType:))
  }

  public init(
    id: String, name: String, url: URL, isFolder: Bool, size: Int64?,
    modifiedAt: Date?, etag: String?, permissions: String? = nil, isEncryptedBoundary: Bool = false,
    listedContentType: String? = nil, listedCreationDate: Date? = nil
  ) {
    self.id = id
    self.name = name
    self.url = url
    self.isFolder = isFolder
    self.size = size
    self.modifiedAt = modifiedAt
    self.etag = etag
    self.permissions = permissions
    self.isEncryptedBoundary = isEncryptedBoundary
    self.listedContentType = listedContentType
    self.listedCreationDate = listedCreationDate
  }

  private enum CodingKeys: String, CodingKey {
    case id, name, url, isFolder, size, modifiedAt, etag, permissions, isEncryptedBoundary
  }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.id == rhs.id && lhs.name == rhs.name && lhs.url == rhs.url && lhs.isFolder == rhs.isFolder
      && lhs.size == rhs.size && lhs.modifiedAt == rhs.modifiedAt && lhs.etag == rhs.etag
      && lhs.permissions == rhs.permissions && lhs.isEncryptedBoundary == rhs.isEncryptedBoundary
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(id)
    hasher.combine(name)
    hasher.combine(url)
    hasher.combine(isFolder)
    hasher.combine(size)
    hasher.combine(modifiedAt)
    hasher.combine(etag)
    hasher.combine(permissions)
    hasher.combine(isEncryptedBoundary)
  }
}

/// Credentials belong to the caller's account session. The client never persists them.
public enum AccessCredential: Sendable {
  case bearer(String)
  case basic(username: String, password: String)

  func header() throws -> String {
    switch self {
    case .bearer(let token):
      guard !token.isEmpty, token.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else {
        throw CloudError.invalidCredential
      }
      return "Bearer \(token)"
    case .basic(let username, let password):
      guard !username.isEmpty, !username.contains(":"),
        !(username + password).unicodeScalars.contains(where: {
          CharacterSet.controlCharacters.contains($0)
        })
      else { throw CloudError.invalidCredential }
      return "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
    }
  }
}

public enum CloudError: Error, Equatable, Sendable, LocalizedError {
  case invalidEndpoint, invalidResponse, invalidName, invalidCredential
  case network
  case http(Int)
  case responseTooLarge, preconditionRequired, vaultUnsupported

  public var errorDescription: String? {
    switch self {
    case .invalidEndpoint: "This server or file address is not permitted."
    case .invalidResponse: "The server returned an invalid response."
    case .invalidName: "Enter a valid file or folder name."
    case .invalidCredential: "Sign in again to continue."
    case .network: "The server could not be reached. Check your connection."
    case .http(401): "Sign in again to continue."
    case .http(403): "You do not have permission for this action."
    case .http(404): "This item is no longer available."
    case .http(409), .http(412):
      "This item changed or the destination already exists. Refresh and try again."
    case .http: "The server could not complete this action."
    case .responseTooLarge: "The server response exceeds the supported size."
    case .preconditionRequired: "Refresh this item before changing it."
    case .vaultUnsupported: "Encrypted vaults require a vault client."
    }
  }
}
