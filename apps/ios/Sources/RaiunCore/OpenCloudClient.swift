import Foundation

public enum UploadCondition: Sendable {
    case createOnly
    case replace(expectedETag: String)
}

/// Ordinary files only. Vault operations use a separate authenticated encryption boundary.
public struct OpenCloudClient: Sendable {
    public let account: CloudAccount
    private let transport: any HTTPTransport

    public init(account: CloudAccount, transport: any HTTPTransport = URLSessionTransport()) {
        self.account = account
        self.transport = transport
    }

    public func listSpaces(credential: AccessCredential) async throws -> [CloudSpace] {
        let policy = try EndpointPolicy(server: account.server)
        var next: URL? = policy.graphEndpoint()
        var visited = Set<URL>()
        var ids = Set<String>()
        var spaces: [CloudSpace] = []
        while let url = next {
            try Task.checkCancellation()
            try policy.graphPage(url)
            guard visited.insert(url).inserted, visited.count <= 1_000 else { throw CloudError.invalidResponse }
            let response = try await execute(request(url, method: "GET", credential: credential), expected: [200])
            let page: DrivePage
            do { page = try JSONDecoder().decode(DrivePage.self, from: response.body) }
            catch { throw CloudError.invalidResponse }
            for drive in page.value {
                guard !drive.id.isEmpty, ids.insert(drive.id).inserted, ids.count <= 100_000 else {
                    throw CloudError.invalidResponse
                }
                if drive.contentType == "application/vnd.opencloud.vault" { continue }
                guard let root = drive.root, !drive.name.isEmpty, !root.id.isEmpty else {
                    throw CloudError.invalidResponse
                }
                if root.deleted?.state == "trashed" { continue }
                try policy.davRoot(root.webDavUrl)
                spaces.append(CloudSpace(id: drive.id, name: drive.name, davRoot: root.webDavUrl, rootItemID: root.id))
            }
            if let link = page.nextLink {
                guard !link.isEmpty, let resolved = URL(string: link, relativeTo: url)?.absoluteURL else {
                    throw CloudError.invalidResponse
                }
                try policy.graphPage(resolved)
                next = resolved
            } else { next = nil }
        }
        return spaces
    }

    public func children(in space: CloudSpace, folder: URL? = nil,
                         credential: AccessCredential) async throws -> [CloudItem] {
        let url = folder ?? space.davRoot
        return try await listing(url, space: space, children: true,
                                 expectedID: url.cloudPathSegments == space.davRoot.cloudPathSegments ? space.rootItemID : nil,
                                 credential: credential)
    }

    public func childURL(name: String, parent: URL, in space: CloudSpace) throws -> URL {
        try EndpointPolicy(server: account.server).child(name: name, parent: parent, root: space.davRoot)
    }

    public func createFolder(name: String, in space: CloudSpace, parent: URL? = nil,
                             credential: AccessCredential) async throws {
        let parentURL = parent ?? space.davRoot
        let destination = try childURL(name: name, parent: parentURL, in: space)
        try await requireFolder(parentURL, space: space, credential: credential)
        _ = try await execute(request(destination, method: "MKCOL", credential: credential), expected: [201])
    }

    public func rename(item: CloudItem, name: String, in space: CloudSpace,
                       credential: AccessCredential) async throws {
        let destination = try childURL(name: name, parent: item.url.deletingLastPathComponent(), in: space)
        try await move(item: item, to: destination, in: space, credential: credential)
    }

    /// MOVE never overwrites a destination and requires the observed source version.
    public func move(item: CloudItem, to destination: URL, in space: CloudSpace,
                     credential: AccessCredential) async throws {
        let policy = try EndpointPolicy(server: account.server)
        try policy.resource(destination, in: space.davRoot, allowRoot: false)
        try await requireCurrent(item, space: space, credential: credential)
        guard destination.cloudPathSegments != item.url.cloudPathSegments,
              !(item.isFolder && destination.cloudPathSegments.starts(with: item.url.cloudPathSegments)) else {
            throw CloudError.invalidEndpoint
        }
        try await requireFolder(destination.deletingLastPathComponent(), space: space, credential: credential)
        var mutation = try request(item.url, method: "MOVE", credential: credential)
        mutation.setValue(try Self.strongETag(item.etag), forHTTPHeaderField: "If-Match")
        mutation.setValue("F", forHTTPHeaderField: "Overwrite")
        mutation.setValue(destination.absoluteString, forHTTPHeaderField: "Destination")
        _ = try await execute(mutation, expected: [201, 204])
    }

    public func delete(item: CloudItem, in space: CloudSpace, credential: AccessCredential) async throws {
        try await requireCurrent(item, space: space, credential: credential)
        var mutation = try request(item.url, method: "DELETE", credential: credential)
        mutation.setValue(try Self.strongETag(item.etag), forHTTPHeaderField: "If-Match")
        _ = try await execute(mutation, expected: [200, 204])
    }

    /// Callers stream into account-owned private staging and verify the expected size/version.
    public func downloadRequest(for item: CloudItem, in space: CloudSpace,
                                credential: AccessCredential) throws -> URLRequest {
        try validateItem(item, space: space)
        guard !item.isFolder, let size = item.size, size >= 0 else { throw CloudError.invalidResponse }
        var download = try request(item.url, method: "GET", credential: credential)
        download.setValue(try Self.strongETag(item.etag), forHTTPHeaderField: "If-Match")
        download.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return download
    }

    /// Request construction does not send bytes or claim server-side conditional PUT support.
    /// Create-only callers must HEAD first and require 404, as Android does. A racing create
    /// still depends on the server enforcing If-None-Match. No unconditional overwrite exists.
    public func uploadRequest(to destination: URL, in space: CloudSpace, length: Int64,
                              contentType: String, condition: UploadCondition,
                              credential: AccessCredential) throws -> URLRequest {
        try EndpointPolicy(server: account.server).resource(destination, in: space.davRoot, allowRoot: false)
        guard length >= 0, !contentType.isEmpty,
              !contentType.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { throw CloudError.invalidResponse }
        var upload = try request(destination, method: "PUT", credential: credential)
        upload.setValue(String(length), forHTTPHeaderField: "Content-Length")
        upload.setValue(contentType, forHTTPHeaderField: "Content-Type")
        switch condition {
        case .createOnly: upload.setValue("*", forHTTPHeaderField: "If-None-Match")
        case .replace(let etag): upload.setValue(try Self.strongETag(etag), forHTTPHeaderField: "If-Match")
        }
        return upload
    }

    private func requireCurrent(_ item: CloudItem, space: CloudSpace, credential: AccessCredential) async throws {
        try validateItem(item, space: space)
        let version = try Self.strongETag(item.etag)
        let current = try await listing(item.url, space: space, children: false, expectedID: item.id, credential: credential)
        guard current.count == 1, current[0].etag == version, current[0].isFolder == item.isFolder else {
            throw CloudError.preconditionRequired
        }
    }

    private func requireFolder(_ url: URL, space: CloudSpace, credential: AccessCredential) async throws {
        let items = try await listing(url, space: space, children: false,
                                      expectedID: url.cloudPathSegments == space.davRoot.cloudPathSegments ? space.rootItemID : nil,
                                      credential: credential)
        guard items.count == 1, items[0].isFolder else { throw CloudError.invalidResponse }
    }

    private func validateItem(_ item: CloudItem, space: CloudSpace) throws {
        guard !item.isEncryptedBoundary else { throw CloudError.vaultUnsupported }
        try EndpointPolicy(server: account.server).resource(item.url, in: space.davRoot, allowRoot: false)
    }

    private func listing(_ url: URL, space: CloudSpace, children: Bool, expectedID: String?,
                         credential: AccessCredential) async throws -> [CloudItem] {
        let policy = try EndpointPolicy(server: account.server)
        try policy.resource(url, in: space.davRoot)
        var propfind = try request(url, method: "PROPFIND", credential: credential)
        propfind.setValue(children ? "1" : "0", forHTTPHeaderField: "Depth")
        propfind.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        propfind.httpBody = Data(Self.properties.utf8)
        let response = try await execute(propfind, expected: [207])
        return try DavMultistatus.parse(response.body, requested: url, root: space.davRoot, policy: policy,
                                        children: children, expectedID: expectedID)
    }

    private func request(_ url: URL, method: String, credential: AccessCredential) throws -> URLRequest {
        try EndpointPolicy(server: account.server).sameOrigin(url, allowQuery: method == "GET")
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(try credential.header(), forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
        return request
    }

    private func execute(_ request: URLRequest, expected: Set<Int>) async throws -> HTTPResponse {
        try Task.checkCancellation()
        let response: HTTPResponse
        do { response = try await transport.send(request, maximumResponseBytes: DavMultistatus.maximumBytes) }
        catch is CancellationError { throw CancellationError() }
        catch let error as CloudError { throw error }
        catch { throw CloudError.network }
        guard response.body.count <= DavMultistatus.maximumBytes else { throw CloudError.responseTooLarge }
        try Task.checkCancellation()
        guard expected.contains(response.status) else { throw CloudError.http(response.status) }
        return response
    }

    static func strongETag(_ value: String?) throws -> String {
        guard let value, value.utf8.count >= 2, value.first == "\"", value.last == "\"",
              value.dropFirst().dropLast().unicodeScalars.allSatisfy({ scalar in
                  scalar.value == 0x21 || (0x23...0x7e).contains(scalar.value) || (0x80...0xff).contains(scalar.value)
              }) else { throw CloudError.preconditionRequired }
        return value
    }

    private static let properties = """
    <?xml version="1.0" encoding="utf-8"?>
    <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:v="ocrclone"><d:prop>
    <d:resourcetype/><d:getcontentlength/><d:getcontenttype/><d:getetag/><d:getlastmodified/>
    <oc:fileid/><oc:id/><oc:name/><oc:size/><oc:permissions/><v:integrity-id/>
    </d:prop></d:propfind>
    """
}

private struct DrivePage: Decodable {
    let value: [Drive]
    let nextLink: String?
    enum CodingKeys: String, CodingKey { case value; case nextLink = "@odata.nextLink" }
}

private struct Drive: Decodable {
    let id: String
    let name: String
    let contentType: String?
    let root: DriveRoot?
    enum CodingKeys: String, CodingKey { case id, name, root; case contentType = "@libre.graph.contentType" }
}

private struct DriveRoot: Decodable {
    let id: String
    let webDavUrl: URL
    let deleted: DeletedState?
}

private struct DeletedState: Decodable { let state: String? }
