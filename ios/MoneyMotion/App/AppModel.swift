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
    /// newest first; refreshed with the dashboard
    private(set) var transactions: [TransactionLine] = []
    /// the fixed category list, from core.js
    private(set) var categories: Categories?
    /// local edits not pushed yet
    private(set) var pendingCount = 0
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
            if categories == nil { categories = try await core.call("categories", [String: String]()) }
            dashboard = try await Dashboard.load(from: store, core: core, today: LocalDate.today())
            transactions = try store.transactionLines()
            pendingCount = try store.pendingCount()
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

    /// Pull what changed on the server since last time. Local edits survive it
    /// (see LocalStore.apply); sending them is the next step.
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

    // MARK: - Local writes
    // Work offline. Each lands in the local database, queues itself for the
    // next push, and recomputes the budget before returning.

    func formOptions(keeping accountIds: [String] = []) throws -> FormOptions {
        try store.formOptions(keeping: accountIds)
    }

    /// "12.50+3.25" -> 1575, the website's amount calculator. nil if invalid.
    func amountCents(_ text: String) async -> Int? {
        let cents: Int?? = try? await core.call("amountCents", ["text": text])
        return cents ?? nil
    }

    /// Errors are for the sheet to show; nothing is saved when one is thrown.
    func save(_ draft: TransactionDraft) async throws {
        struct Candidate: Encodable, Sendable {
            var type: String
            var date: String
            var reimbursement: Bool
            var payeeName: String
            var category: String?
            var amountCents: Int
        }
        struct Input: Encodable, Sendable {
            var transaction: Candidate
            var bills: [Bill]
            var rules: [BillMatchRule]
        }
        let tables = try store.billTickTables()
        let ticks: [BillTick] = try await core.call("billTicks", Input(
            transaction: Candidate(
                type: draft.type, date: draft.date, reimbursement: draft.type == "EXPENSE" && draft.reimbursement,
                payeeName: draft.payeeName, category: draft.category, amountCents: draft.amountCents
            ),
            bills: tables.bills, rules: tables.rules
        ))
        try store.saveTransaction(draft, ticks: ticks)
        await reload()
    }

    func deleteTransaction(_ id: String) async {
        await write { try $0.deleteTransaction(id) }
    }

    /// One charge, or every charge of a weekly bill this month.
    func setBill(_ billId: String, dates: [String], _ field: TickField, to value: Bool) async {
        await write { try $0.setBillStatus(billId: billId, dates: dates, field: field, to: value) }
    }

    func setSalary(_ which: SalaryTick, received: Bool) async {
        guard let plan = dashboard?.plan else { return }
        await write { try $0.setSalaryReceived(which, to: received, carried: plan) }
    }

    private func write(_ change: (LocalStore) throws -> Void) async {
        do {
            try change(store)
        } catch {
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
