import Foundation

public struct PublicFormLink: CustomStringConvertible, CustomDebugStringConvertible, Equatable,
  Sendable
{
  public let origin: URL
  let endpoint: URL
  public var description: String { "PublicFormLink(redacted)" }
  public var debugDescription: String { description }

  public init(pasted: String, accountServer: URL) throws {
    let prefix = "/forms-api/p/"
    guard (1...4_608).contains(pasted.utf8.count), pasted.hasPrefix("https://"),
      pasted.utf8.allSatisfy({ (33...126).contains($0) && $0 != 37 && $0 != 92 }),
      let parts = URLComponents(string: pasted), parts.string == pasted, let pastedURL = parts.url,
      parts.percentEncodedPath.hasPrefix(prefix),
      accountServer.baseURL == nil, accountServer.absoluteString.utf8.count <= 512,
      var account = URLComponents(url: accountServer, resolvingAgainstBaseURL: false),
      account.percentEncodedPath.isEmpty || account.percentEncodedPath == "/",
      let host = account.percentEncodedHost, !host.isEmpty, host.utf8.allSatisfy(Self.hostByte),
      (1...65_535).contains(parts.port ?? 443),
      (try? EndpointPolicy(server: accountServer).sameOrigin(pastedURL)) != nil
    else { throw PublicFormsError.invalidLink }

    let token = parts.percentEncodedPath.dropFirst(prefix.count)
    guard (32...4_096).contains(token.utf8.count), token.utf8.allSatisfy(Self.base64URLByte)
    else { throw PublicFormsError.invalidLink }
    account.percentEncodedPath = ""
    guard let origin = account.url else { throw PublicFormsError.invalidLink }
    account.percentEncodedPath = "/forms-api/v1/public/" + token
    guard let endpoint = account.url else { throw PublicFormsError.invalidLink }
    self.origin = origin
    self.endpoint = endpoint
  }

  static func base64URLByte(_ byte: UInt8) -> Bool {
    (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
      || byte == 45 || byte == 95
  }

  private static func hostByte(_ byte: UInt8) -> Bool {
    (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
      || byte == 45 || byte == 46 || byte == 58 || byte == 91 || byte == 93
  }
}
