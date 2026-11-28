import Foundation
import Combine
import RaiunCore

@MainActor
final class AppStore: ObservableObject {
    @Published private(set) var accounts: [SavedAccount] = []
    @Published private(set) var selectedAccount: SavedAccount?
    @Published private(set) var spaces: [CloudSpace] = []
    @Published private(set) var selectedSpace: CloudSpace?
    @Published private(set) var items: [CloudItem] = []
    @Published private(set) var folder: URL?
    @Published private(set) var breadcrumbs: [(name: String, url: URL)] = []
    @Published private(set) var loading = false
    @Published var message: String?
    private let storage = AccountStorage()
    private var generation = UUID()
    private var didRestore = false
    private(set) var isUITest = false

    #if DEBUG
    func adoptUITest(account: SavedAccount, space: CloudSpace, items: [CloudItem]) {
        accounts = [account]
        selectedAccount = account
        spaces = [space]
        selectedSpace = space
        folder = space.davRoot
        breadcrumbs = [(space.name, space.davRoot)]
        self.items = items
    }
    #endif

    func restore() async {
        guard !didRestore else { return }
        didRestore = true
        #if DEBUG
        // DEV-LIMIT(IOS-001): Synthetic accounts exist only in explicit Debug UI tests.
        if ProcessInfo.processInfo.arguments.contains("--ui-testing") {
            isUITest = true
            installUITestFixtures()
            return
        }
        #endif
        do {
            accounts = try storage.read()
            if let first = accounts.first { await selectAccount(first) }
        } catch {
            message = "Saved accounts could not be opened. Unlock your device and try again."
        }
    }

    func connect(server: String, username: String, password: String) async -> Bool {
        guard !loading else { return false }
        guard let url = URL(string: server.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", url.host != nil, url.user == nil,
              url.password == nil, url.query == nil, url.fragment == nil,
              !username.isEmpty, !password.isEmpty else {
            message = "Enter an HTTPS server address, username and app password."
            return false
        }
        loading = true
        let epoch = UUID()
        generation = epoch
        defer { if generation == epoch { loading = false } }
        let account = SavedAccount(id: UUID().uuidString, server: url,
                                   username: username, displayName: username)
        do {
            let client = makeClient(account)
            let discovered = try await client.listSpaces(credential: .basic(username: username, password: password))
            guard generation == epoch else { return false }
            try storage.savePassword(password, accountID: account.id)
            do { try storage.write(accounts + [account]) }
            catch {
                try storage.removePassword(accountID: account.id)
                throw error
            }
            accounts.append(account)
            selectedAccount = account
            spaces = discovered
            items = []
            selectedSpace = nil
            breadcrumbs = []
            folder = nil
            return true
        } catch {
            if generation == epoch { message = userMessage(error) }
            return false
        }
    }

    func selectAccount(_ account: SavedAccount) async {
        generation = UUID()
        selectedAccount = account
        selectedSpace = nil
        folder = nil
        breadcrumbs = []
        items = []
        spaces = []
        await refreshSpaces()
    }

    func refreshSpaces() async {
        guard !isUITest, let account = selectedAccount else { return }
        let epoch = generation
        loading = true
        defer { if generation == epoch { loading = false } }
        do {
            let result = try await makeClient(account).listSpaces(credential: credential(account))
            guard generation == epoch else { return }
            spaces = result
        } catch { if generation == epoch { message = userMessage(error) } }
    }

    func selectSpace(_ space: CloudSpace) async {
        selectedSpace = space
        folder = space.davRoot
        breadcrumbs = [(space.name, space.davRoot)]
        items = []
        await refreshFolder()
    }

    func openFolder(_ item: CloudItem) async {
        guard item.isFolder else { return }
        folder = item.url
        breadcrumbs.append((item.name, item.url))
        await refreshFolder()
    }

    func goBack() async {
        guard breadcrumbs.count > 1 else {
            selectedSpace = nil
            folder = nil
            breadcrumbs = []
            items = []
            return
        }
        breadcrumbs.removeLast()
        folder = breadcrumbs.last?.url
        await refreshFolder()
    }

    func refreshFolder() async {
        guard !isUITest, let account = selectedAccount, let space = selectedSpace else { return }
        let epoch = generation
        let requestedFolder = folder
        loading = true
        defer { if generation == epoch { loading = false } }
        do {
            let result = try await makeClient(account).children(in: space, folder: requestedFolder,
                                                               credential: credential(account))
            guard generation == epoch, selectedSpace?.id == space.id, folder == requestedFolder else { return }
            items = result
        } catch { if generation == epoch { message = userMessage(error) } }
    }

    func createFolder(name: String) async {
        guard let account = selectedAccount, let space = selectedSpace else { return }
        do {
            try await makeClient(account).createFolder(name: name, in: space, parent: folder,
                                                       credential: credential(account))
            await refreshFolder()
        } catch { message = userMessage(error) }
    }

    func remove(_ item: CloudItem) async {
        guard let account = selectedAccount, let space = selectedSpace else { return }
        do {
            try await makeClient(account).delete(item: item, in: space, credential: credential(account))
            await refreshFolder()
        } catch { message = userMessage(error) }
    }

    func removeAccount(_ account: SavedAccount) async {
        let remaining = accounts.filter { $0.id != account.id }
        do {
            generation = UUID()
            try storage.removePassword(accountID: account.id)
            try storage.write(remaining)
            accounts = remaining
            selectedAccount = nil
            selectedSpace = nil
            spaces = []
            items = []
            folder = nil
            breadcrumbs = []
            loading = false
            if let first = remaining.first { await selectAccount(first) }
        } catch { message = "Account removal could not finish. Unlock your device and try again." }
    }

    func makeClient(_ account: SavedAccount) -> OpenCloudClient {
        OpenCloudClient(account: CloudAccount(id: account.id, server: account.server, displayName: account.displayName))
    }

    func credential(_ account: SavedAccount) throws -> AccessCredential {
        .basic(username: account.username, password: try storage.password(accountID: account.id))
    }

    private func userMessage(_ error: Error) -> String {
        if error is CancellationError { return "The operation was cancelled." }
        if error is LocalStorageError { return "Unlock your device to access this account." }
        if let cloudError = error as? CloudError { return cloudError.localizedDescription }
        return "The operation could not finish. Check your connection, account and server permissions, then try again."
    }
}
