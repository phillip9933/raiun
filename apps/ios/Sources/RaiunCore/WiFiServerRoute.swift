import Foundation

/// A private network destination for one canonical HTTPS installation.
public struct WiFiServerRoute: Sendable {
  public let localAddress: String
  public let networkName: String
  let server: URL
  let authority: String
  let port: UInt16

  public init(server: URL, localAddress: String, networkName: String) throws {
    try EndpointPolicy.validate(server)
    guard let host = server.host?.lowercased(), Self.isDNSName(host),
      let port = UInt16(exactly: server.port ?? 443), port != 0,
      Self.isSupportedLocalAddress(localAddress), Self.isUsableNetworkName(networkName)
    else { throw CloudError.invalidEndpoint }
    self.server = server
    self.localAddress = localAddress
    self.networkName = networkName
    self.port = port
    authority = "\(host):\(port)"
  }

  public func matchesNetworkName(_ current: String?) -> Bool {
    guard let current, Self.isUsableNetworkName(current) else { return false }
    return networkName.utf8.elementsEqual(current.utf8)
  }

  private static func isUsableNetworkName(_ value: String) -> Bool {
    (1...32).contains(value.utf8.count) && !value.allSatisfy(\.isWhitespace)
      && value != "<unknown ssid>"
      && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
  }

  func requireCanonicalRequest(_ url: URL) throws {
    try EndpointPolicy(server: server).sameOrigin(url, allowQuery: true)
    let base = URLComponents(url: server, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
    let prefix = base.hasSuffix("/") ? String(base.dropLast()) : base
    guard let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
      path.utf8.elementsEqual(prefix.utf8) || path.utf8.starts(with: "\(prefix)/".utf8)
        || (prefix.isEmpty && path.isEmpty)
    else { throw CloudError.invalidEndpoint }
  }

  private static func isDNSName(_ host: String) -> Bool {
    let name = host.hasSuffix(".") ? String(host.dropLast()) : host
    let labels = name.utf8.split(separator: 46, omittingEmptySubsequences: false)
    guard name.utf8.count <= 253, labels.count >= 2,
      let last = labels.last, last.contains(where: { (97...122).contains($0) })
    else { return false }
    return labels.allSatisfy { label in
      guard (1...63).contains(label.count), label.first != 45, label.last != 45
      else { return false }
      return label.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }
  }

  public static func isSupportedLocalAddress(_ address: String) -> Bool {
    let parts = address.utf8.split(separator: 46, omittingEmptySubsequences: false)
    guard parts.count == 4 else { return false }
    let octets = parts.compactMap { part -> UInt8? in
      guard (1...3).contains(part.count), part.count == 1 || part.first != 48,
        part.allSatisfy({ (48...57).contains($0) })
      else { return nil }
      return UInt8(String(decoding: part, as: UTF8.self))
    }
    guard octets.count == 4 else { return false }
    return octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
      || (octets[0] == 192 && octets[1] == 168)
  }
}
