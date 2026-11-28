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
    @Published private(set) var recoveryRequired = false
    @Published private(set) var recoveryInProgress = false
    let library = FileLibrary()
    private let storage = AccountStorage()
    private var generation = UUID()
    private var didRestore = false
    private var requestCancellations: [UUID: @Sendable () -> Void] = [:]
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
            try library.restore(accounts: accounts)
            if let first = accounts.first { await selectAccount(first) }
        } catch {
            recoveryRequired = true
            message = "Saved accounts could not be opened. Unlock your device and try again."
        }
    }

    func retryRecovery() async {
        guard !recoveryInProgress else { return }
        recoveryInProgress = true
        defer { recoveryInProgress = false }
        didRestore = false
        recoveryRequired = false
        await restore()
    }

    func connect(server: String, username: String, password: String) async -> Bool {
        guard !loading, !recoveryRequired, !isUITest else { return false }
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
            let discovered = try await network {
                try await client.listSpaces(credential: .basic(username: username, password: password))
            }
            guard generation == epoch else { return false }
            try storage.savePassword(password, accountID: account.id)
            do { try storage.write(accounts + [account]) }
            catch {
                try storage.removePassword(accountID: account.id)
                throw error
            }
            accounts.append(account)
            library.admit(account.id)
            library.selectAccount(account.id)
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
        guard !recoveryRequired, accounts.contains(account) else { return }
        cancelRequests()
        generation = UUID()
        selectedAccount = account
        library.selectAccount(account.id)
        selectedSpace = nil
        folder = nil
        breadcrumbs = []
        items = []
        spaces = []
        await refreshSpaces()
    }

    func refreshSpaces() async {
        guard !isUITest, let account = selectedAccount else { return }
        let epoch = UUID()
        generation = epoch
        loading = true
        defer { if generation == epoch { loading = false } }
        do {
            let client = makeClient(account)
            let credential = try credential(account)
            let result = try await network { try await client.listSpaces(credential: credential) }
            guard generation == epoch else { return }
            spaces = result
        } catch { if generation == epoch { message = userMessage(error) } }
    }

    func selectSpace(_ space: CloudSpace) async {
        guard !recoveryRequired, spaces.contains(space) else { return }
        selectedSpace = space
        folder = space.davRoot
        breadcrumbs = [(space.name, space.davRoot)]
        items = []
        await refreshFolder()
    }

    func openFolder(_ item: CloudItem) async {
        guard !recoveryRequired, item.isFolder, items.contains(item) else { return }
        folder = item.url
        breadcrumbs.append((item.name, item.url))
        await refreshFolder()
    }

    func goBack() async {
        guard breadcrumbs.count > 1 else {
            generation = UUID()
            loading = false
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
        let epoch = UUID()
        generation = epoch
        let requestedFolder = folder
        loading = true
        defer { if generation == epoch { loading = false } }
        do {
            let client = makeClient(account)
            let credential = try credential(account)
            let result = try await network {
                try await client.children(in: space, folder: requestedFolder, credential: credential)
            }
            guard generation == epoch, selectedSpace?.id == space.id, folder == requestedFolder else { return }
            items = result
        } catch { if generation == epoch { message = userMessage(error) } }
    }

    func createFolder(name: String) async {
        guard !isUITest, !loading, let account = selectedAccount, let space = selectedSpace else { return }
        let epoch = generation
        let requestedFolder = folder
        loading = true
        defer { if generation == epoch { loading = false } }
        do {
            let client = makeClient(account)
            let credential = try credential(account)
            try await network {
                try await client.createFolder(name: name, in: space, parent: requestedFolder, credential: credential)
            }
            guard generation == epoch, folder == requestedFolder else { return }
            await refreshFolder()
        } catch { if generation == epoch { message = userMessage(error) } }
    }

    func remove(_ item: CloudItem) async {
        guard items.contains(item), !recoveryRequired else { return }
        guard !isUITest, !loading, let account = selectedAccount, let space = selectedSpace else { return }
        let epoch = generation
        let requestedFolder = folder
        loading = true
        defer { if generation == epoch { loading = false } }
        do {
            let client = makeClient(account)
            let credential = try credential(account)
            try await network { try await client.delete(item: item, in: space, credential: credential) }
            guard generation == epoch, folder == requestedFolder else { return }
            await refreshFolder()
        } catch { if generation == epoch { message = userMessage(error) } }
    }

    func removeAccount(_ account: SavedAccount) async {
        guard !isUITest, !recoveryInProgress, accounts.contains(account) else { return }
        recoveryInProgress = true
        defer { recoveryInProgress = false }
        cancelRequests()
        generation = UUID()
        selectedAccount = nil
        selectedSpace = nil
        spaces = []
        items = []
        folder = nil
        breadcrumbs = []
        loading = false
        accounts = []
        recoveryRequired = true
        await library.cancelAll(accountID: account.id)
        do {
            accounts = try storage.remove(accountID: account.id)
            library.forgetRemovedAccount(account.id)
            recoveryRequired = false
            if let first = accounts.first { await selectAccount(first) }
        } catch {
            recoveryRequired = true
            message = "Account removal could not finish. Unlock your device, then retry account recovery."
        }
    }

    func download(_ item: CloudItem) {
        guard !isUITest, !recoveryRequired, items.contains(item),
              let account = selectedAccount, let space = selectedSpace else { return }
        do {
            let request = try makeClient(account).downloadRequest(for: item, in: space, credential: credential(account))
            library.download(item: item, space: space, account: account, request: request)
        } catch { message = userMessage(error) }
    }

    func makeClient(_ account: SavedAccount) -> OpenCloudClient {
        OpenCloudClient(account: CloudAccount(id: account.id, server: account.server, displayName: account.displayName))
    }

    func credential(_ account: SavedAccount) throws -> AccessCredential {
        .basic(username: account.username, password: try storage.password(accountID: account.id))
    }

    private func network<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let id = UUID()
        let task = Task { try await operation() }
        requestCancellations[id] = { task.cancel() }
        defer { requestCancellations[id] = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func cancelRequests() {
        for cancel in requestCancellations.values { cancel() }
        requestCancellations.removeAll()
    }

    private func userMessage(_ error: Error) -> String {
        if error is CancellationError { return "The operation was cancelled." }
        if error is LocalStorageError { return "Unlock your device to access this account." }
        if let cloudError = error as? CloudError { return cloudError.localizedDescription }
        return "The operation could not finish. Check your connection, account and server permissions, then try again."
    }
}
