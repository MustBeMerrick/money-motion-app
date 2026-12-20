import Foundation
import Observation

@MainActor @Observable
final class AppModel {
    static let defaultServer = "https://moneymotion.mustbemerrick.com"

    private let store: LocalStore
    private let core: BudgetCore

    /// nil until the first pull (or while launching; see `isLoaded`)
    private(set) var dashboard: Dashboard?
    private(set) var syncState: SyncState?
    private(set) var isLoaded = false
    private(set) var isSyncing = false
    /// The server turned the token down, or there isn't one any more.
    private(set) var needsSignIn = false
    var problem: String?

    init(store: LocalStore? = nil) throws {
        self.store = try store ?? .onDisk()
        self.core = try BudgetCore()
        syncState = try self.store.syncState()
    }

    var server: String { syncState?.server ?? Self.defaultServer }

    /// Recomputes everything on screen from the local database.
    func reload() async {
        defer { isLoaded = true }
        guard syncState != nil else { return }
        do {
            dashboard = try await Dashboard.load(from: store, core: core, today: LocalDate.today())
        } catch {
            problem = error.localizedDescription
        }
    }

    /// First sign-in, a new password, or a different server. Nothing local
    /// changes unless the whole thing works.
    func connect(to address: String, password: String) async throws {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        var api = SyncAPI(server: try SyncAPI.serverURL(from: address))
        let server = api.server.absoluteString
        // a dev server has no password gate, so a blank one is worth trying
        if !password.isEmpty { api.token = try await api.signIn(password: password) }
        try await pull(api, since: syncState?.server == server ? syncState?.cursor : nil)
        if let token = api.token { try TokenStore.save(token, for: server) }
        needsSignIn = false
        problem = nil
        await reload()
    }

    /// Pull what changed on the server since last time. Read-only for now: the
    /// phone has nothing of its own to send.
    func sync() async {
        guard !isSyncing, let state = syncState, let url = URL(string: state.server) else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            try await pull(SyncAPI(server: url, token: TokenStore.token(for: state.server)), since: state.cursor)
            needsSignIn = false
            problem = nil
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch {
            needsSignIn = error as? SyncError == .signInNeeded
            problem = error.localizedDescription
        }
        await reload()
    }

    /// Forgets the sign-in. Data already on the phone stays.
    func signOut() {
        TokenStore.delete(for: server)
        needsSignIn = true
    }

    private func pull(_ api: SyncAPI, since cursor: String?) async throws {
        let response = try await api.pull(since: cursor)
        syncState = try await Self.store(response, from: api.server.absoluteString, in: store)
    }

    private nonisolated static func store(_ pull: PullResponse, from server: String, in store: LocalStore) async throws -> SyncState? {
        try store.apply(pull, from: server)
        return try store.syncState()
    }
}
