import Foundation

struct WiFiRouteProxyCredential: Sendable {
  let username: String
  let password: String

  init(username: String = UUID().uuidString, password: String = UUID().uuidString) {
    self.username = username
    self.password = password
  }

  func accepts(_ header: String) -> Bool {
    let parts = header.split(separator: " ", omittingEmptySubsequences: false)
    guard parts.count == 2, parts[0].lowercased() == "basic" else { return false }
    let expected = Data("\(username):\(password)".utf8).base64EncodedString()
    let received = parts[1].utf8
    guard received.count == expected.utf8.count else { return false }
    return zip(received, expected.utf8).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
  }
}

/// Parses only the proxy handshake. No received header is sent to the server.
struct WiFiRouteConnect: Sendable {
  enum Result: Equatable {
    case incomplete, authenticate, accepted, refused
  }

  static let maximumHeaderBytes = 4_096
  private static let endOfHeaders = Data([13, 10, 13, 10])
  private var buffer = Data()
  private var finished = false

  mutating func receive(
    _ bytes: Data, authority: String, credential: WiFiRouteProxyCredential
  ) -> Result {
    guard !finished, bytes.count <= Self.maximumHeaderBytes - buffer.count else { return .refused }
    buffer.append(bytes)
    guard let end = buffer.range(of: Self.endOfHeaders) else {
      return buffer.count == Self.maximumHeaderBytes ? .refused : .incomplete
    }
    finished = true
    guard end.upperBound == buffer.endIndex,
      let header = String(data: buffer[..<end.lowerBound], encoding: .ascii)
    else { return .refused }
    return Self.parse(header, authority: authority, credential: credential)
  }

  private static func parse(
    _ header: String, authority: String, credential: WiFiRouteProxyCredential
  ) -> Result {
    var lines = header.components(separatedBy: "\r\n")[...]
    guard let first = lines.popFirst() else { return .refused }
    let request = first.split(separator: " ", omittingEmptySubsequences: false)
    guard request.count == 3, request[0] == "CONNECT",
      request[1].lowercased() == authority, request[2] == "HTTP/1.1"
    else { return .refused }
    var host: String?
    var authorization: String?
    for line in lines {
      guard let colon = line.firstIndex(of: ":"),
        !line[..<colon].isEmpty,
        line[..<colon].utf8.allSatisfy(Self.isHeaderNameByte),
        line.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) })
      else { return .refused }
      let name = line[..<colon].lowercased()
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      switch name {
      case "host":
        guard host == nil else { return .refused }
        host = value.lowercased()
      case "proxy-authorization":
        guard authorization == nil else { return .refused }
        authorization = value
      case "authorization", "cookie", "content-length", "transfer-encoding", "expect", "upgrade":
        return .refused
      default:
        break
      }
    }
    guard host == authority else { return .refused }
    guard let authorization else { return .authenticate }
    return credential.accepts(authorization) ? .accepted : .refused
  }

  private static func isHeaderNameByte(_ byte: UInt8) -> Bool {
    (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
      || "!#$%&'*+-.^_`|~".utf8.contains(byte)
  }
}
