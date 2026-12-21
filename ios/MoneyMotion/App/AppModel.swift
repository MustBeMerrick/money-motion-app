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
    /// the same, described, newest first
    private(set) var pending: [PendingSummary] = []
    /// unsent transactions whose account was deleted on the website
    private(set) var stranded: [StrandedLine] = []
    /// Rows the server has that this phone doesn't, as of `checkedAt`. nil
    /// until the first check.
    private(set) var behind: Int?
    private(set) var checkedAt: Date?
    /// the last check couldn't reach the server, so `behind` may be stale
    private(set) var checkFailed = false
    /// what sync settled on its own, until dismissed
    private(set) var notices: [SyncNotice] = []
    /// set while this phone's clock is off the server's
    private(set) var clockWarning: String?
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
            pending = try store.pendingSummaries()
            pendingCount = pending.count
            stranded = try store.strandedLines()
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
        do {
            try await push(api)
            markInSync()
        } catch {
            problem = error.localizedDescription
        }
        await reload()
    }

    /// Pull what changed on the server, then send what changed here. Pulling
    /// first merges the website's edits in, so the push rarely conflicts.
    func sync() async {
        guard !isSyncing, let api else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            try await pull(api, since: syncState?.cursor)
            try await push(api)
            markInSync()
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

    /// Asks the server what changed, without applying it: the ↓ count. Like a
    /// `git fetch`.
    func checkBehind() async {
        guard !isSyncing, !needsSignIn, let api, let state = syncState else { return }
        do {
            let sentAt = Date.now
            let response = try await api.pull(since: state.cursor)
            behind = try store.behindCount(response)
            clockWarning = ClockCheck.notice(cursor: response.cursor, sentAt: sentAt, receivedAt: .now)?.text
            checkedAt = .now
            checkFailed = false
        } catch {
            checkFailed = true
            if error as? SyncError == .signInNeeded { needsSignIn = true }
        }
    }

    func dismissNotices() { notices = [] }

    /// Forgets a change the server refused, and copies everything from the
    /// server again so the phone has its version of that row back. Other
    /// unsent changes are kept. Needs a connection.
    func discardRefused(_ change: PendingSummary) async {
        guard !isSyncing, let api else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            let response = try await api.pull(since: nil)
            try store.discardPending(table: change.tableName, id: change.rowId)
            add(try store.apply(response, from: api.server.absoluteString))
            syncState = try store.syncState()
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
        await reload()
    }

    /// Drops a set-aside transaction for good. It was never on the server.
    func discardStranded(_ id: String) async {
        await write { try $0.discardStranded(id) }
    }

    /// Forgets the sign-in. Data already on the phone stays.
    func signOut() {
        TokenStore.delete(for: server)
        needsSignIn = true
    }

    /// The server this copy syncs with, signed in.
    private var api: SyncAPI? {
        guard let state = syncState, let url = URL(string: state.server) else { return nil }
        return SyncAPI(server: url, token: TokenStore.token(for: state.server))
    }

    private func pull(_ api: SyncAPI, since cursor: String?) async throws {
        let sentAt = Date.now
        let response = try await api.pull(since: cursor)
        clockWarning = ClockCheck.notice(cursor: response.cursor, sentAt: sentAt, receivedAt: .now)?.text
        let (state, notices) = try await Self.store(response, from: api.server.absoluteString, in: store)
        syncState = state
        add(notices)
    }

    private nonisolated static func store(_ pull: PullResponse, from server: String, in store: LocalStore) async throws -> (SyncState?, [SyncNotice]) {
        let notices = try store.apply(pull, from: server)
        return (try store.syncState(), notices)
    }

    /// Sends the queue. A row the server refuses is set aside with its reason
    /// and the rest goes again without it.
    private func push(_ api: SyncAPI) async throws {
        for _ in 0..<10 {
            let batch = try store.pushBatch()
            guard !batch.changes.isEmpty else { return }
            do {
                let reply = try await api.push(batch.changes)
                add(try store.applyPushReply(reply, sent: batch.sent))
                return
            } catch SyncError.pushRejected(let table, let id, let reason) {
                try store.markRejected(table: table, id: id, reason: reason)
            }
        }
    }

    /// Just pulled and pushed: nothing to fetch.
    private func markInSync() {
        behind = 0
        checkedAt = .now
        checkFailed = false
    }

    private func add(_ new: [SyncNotice]) {
        notices.append(contentsOf: new)
    }
}
