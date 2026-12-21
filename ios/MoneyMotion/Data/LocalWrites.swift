import Foundation
import GRDB

// The phone's writes. They mirror the server actions in app/actions.ts row for
// row, side effects included, because the server only ever sees the rows: a
// push carries no "saveTransaction", just the Transaction, Payee and
// BillOccurrence rows it touched. Each write also queues those rows in
// `pending_change` for the next push.

/// One row waiting to be pushed.
struct PendingChange: Codable, FetchableRecord, PersistableRecord, Sendable, Equatable {
    static let databaseTableName = "pending_change"

    enum Op: String, Codable, Sendable { case upsert, delete }

    var tableName: String
    var rowId: String
    var op: Op
    /// the edit time, which is also the row's updatedAt (ISO, UTC, ms)
    var changedAt: String
    /// What the phone changed: each field it changed, with the value it had
    /// before (JSON). nil for a row made here whole, or a delete. A row made
    /// here by find-or-create (a tick, a month's plan, a payee) records the
    /// fields it set, against their empty values, so it can merge with the
    /// same row made on the website.
    var base: String? = nil
    /// the server's reason, if it refused this change
    var rejected: String? = nil

    var baseValues: Values? { BaseCoding.decode(base) }
}

/// What the transaction sheet hands over: the website form's fields.
struct TransactionDraft: Sendable, Equatable {
    /// nil: a new transaction
    var id: String?
    /// EXPENSE, INCOME or TRANSFER
    var type: String
    var date: String
    var amountCents: Int
    var accountId: String
    var toAccountId: String?
    var payeeName: String
    var category: String?
    var memo: String
    var reimbursement: Bool
}

/// What core.js `billTicks` returns.
struct BillTick: Codable, Sendable, Equatable {
    var billId: String
    var date: String
    var field: TickField
}

enum TickField: String, Codable, Sendable { case hit, paid }

enum SalaryTick: Sendable { case mid, end }

enum WriteError: LocalizedError, Equatable {
    case invalid(String)
    var errorDescription: String? {
        switch self { case .invalid(let message): message }
    }
}

enum Stamp {
    /// "2026-12-20T18:04:05.123Z", the same shape as the server's updatedAt, so
    /// the two compare as text.
    static func iso(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    static func date(_ iso: String) -> Date? {
        try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(iso)
    }

    /// Now, or just after `other` if that's later: an edit merged onto a server
    /// row must be newer than it, whatever this phone's clock says.
    static func after(_ other: String, now: Date) -> String {
        guard let then = date(other) else { return iso(now) }
        return iso(max(now, then.addingTimeInterval(0.001)))
    }
}

enum LocalID {
    private static let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyz")

    /// cuid-shaped, like the server's own ids: "c" and 24 random characters.
    static func make() -> String {
        "c" + String((0..<24).map { _ in alphabet.randomElement()! })
    }
}

/// Active accounts and every payee, for the transaction sheet.
struct FormOptions: Sendable {
    var accounts: [Account]
    var payees: [Payee]
}

/// A transaction with the names it points at, for lists.
struct TransactionLine: Identifiable, Sendable {
    var transaction: LedgerTransaction
    var payeeName: String?
    var accountName: String
    var toAccountName: String?
    var id: String { transaction.id }
}

extension LocalStore {
    // MARK: - Reading

    func pendingCount() throws -> Int {
        try db.read { try PendingChange.fetchCount($0) }
    }

    /// `keeping`: an archived account a transaction being edited still uses.
    func formOptions(keeping accountIds: [String] = []) throws -> FormOptions {
        try db.read { db in
            let ids = accountIds.isEmpty ? [""] : accountIds
            return FormOptions(
                accounts: try Account
                    .filter(sql: "active OR id IN (\(databaseQuestionMarks(count: ids.count)))", arguments: StatementArguments(ids))
                    .order(sql: "sortOrder, name").fetchAll(db),
                payees: try Payee.order(sql: "name").fetchAll(db)
            )
        }
    }

    /// Newest first, as the website lists them.
    func transactionLines() throws -> [TransactionLine] {
        try db.read { db in
            let payees = Dictionary(uniqueKeysWithValues: try Payee.fetchAll(db).map { ($0.id, $0.name) })
            let accounts = Dictionary(uniqueKeysWithValues: try Account.fetchAll(db).map { ($0.id, $0.name) })
            return try LedgerTransaction.order(sql: "date DESC, createdAt DESC").fetchAll(db).map { t in
                TransactionLine(
                    transaction: t,
                    payeeName: t.payeeId.flatMap { payees[$0] },
                    accountName: accounts[t.accountId] ?? "?",
                    toAccountName: t.toAccountId.flatMap { accounts[$0] }
                )
            }
        }
    }

    /// Bills and their match rules, for core.js `billTicks`.
    func billTickTables() throws -> (bills: [Bill], rules: [BillMatchRule]) {
        try db.read { db in
            (try Bill.fetchAll(db), try BillMatchRule.order(sql: "sortOrder").fetchAll(db))
        }
    }

    // MARK: - Writing

    /// saveTransaction: the row, its payee (found or created, category learned),
    /// the bill boxes it ticks (from core.js `billTicks`, worked out by the
    /// caller beforehand), then the payee's usual account. Returns the id.
    @discardableResult
    func saveTransaction(_ draft: TransactionDraft, ticks: [BillTick], at now: Date = .now) throws -> String {
        let types = ["EXPENSE", "INCOME", "TRANSFER"]
        guard types.contains(draft.type) else { throw WriteError.invalid("Unknown transaction type") }
        guard draft.amountCents > 0 else { throw WriteError.invalid("Enter a valid amount") }
        let isTransfer = draft.type == "TRANSFER"
        if isTransfer, draft.toAccountId == nil || draft.toAccountId == draft.accountId {
            throw WriteError.invalid("Pick a different destination account")
        }
        let stamp = Stamp.iso(now)

        return try db.write { db in
            guard try Account.exists(db, key: draft.accountId) else { throw WriteError.invalid("Pick an account") }
            let payeeId = isTransfer ? nil : try resolvePayee(db, name: draft.payeeName, category: draft.category, stamp: stamp)
            let memo = draft.memo.trimmingCharacters(in: .whitespacesAndNewlines)
            let existing = try draft.id.flatMap { try LedgerTransaction.fetchOne(db, key: $0) }
            let row = LedgerTransaction(
                // a transaction set aside (its account deleted) keeps its id
                id: existing?.id ?? draft.id ?? LocalID.make(),
                type: draft.type,
                date: draft.date,
                amountCents: draft.amountCents,
                // only meaningful for an expense
                reimbursement: draft.type == "EXPENSE" && draft.reimbursement,
                accountId: draft.accountId,
                toAccountId: isTransfer ? draft.toAccountId : nil,
                payeeId: payeeId,
                category: isTransfer ? nil : draft.category,
                memo: memo.isEmpty ? nil : memo,
                createdAt: existing?.createdAt ?? stamp,
                updatedAt: stamp
            )
            try row.save(db)
            try track(db, row, was: existing, stamp: stamp)
            // given a new account at last
            try StrandedTransaction.deleteOne(db, key: row.id)

            // ticks only ever set a box; editing never clears one
            for tick in ticks {
                try setOccurrence(db, billId: tick.billId, date: tick.date, field: tick.field, to: true, stamp: stamp)
            }

            // learn which account this payee is usually charged to
            if let payeeId, let before = try Payee.fetchOne(db, key: payeeId), before.defaultAccountId != draft.accountId {
                var payee = before
                payee.defaultAccountId = draft.accountId
                payee.updatedAt = stamp
                try payee.update(db)
                try track(db, payee, was: before, stamp: stamp)
            }
            return row.id
        }
    }

    /// deleteTransaction. Ticks it made stay ticked, as on the website.
    func deleteTransaction(_ id: String, at now: Date = .now) throws {
        try db.write { db in
            try StrandedTransaction.deleteOne(db, key: id)
            guard try LedgerTransaction.deleteOne(db, key: id) else { return }
            try PendingChange(tableName: LedgerTransaction.databaseTableName, rowId: id, op: .delete, changedAt: Stamp.iso(now)).save(db)
        }
    }

    /// setBillStatus (one date) and setBillStatusForMonth (all of a weekly
    /// bill's dates this month).
    func setBillStatus(billId: String, dates: [String], field: TickField, to value: Bool, at now: Date = .now) throws {
        let stamp = Stamp.iso(now)
        try db.write { db in
            for date in dates {
                try setOccurrence(db, billId: billId, date: date, field: field, to: value, stamp: stamp)
            }
        }
    }

    /// setSalaryReceived. A month nobody has edited yet has no plan row; this
    /// creates it from the carried-over amounts (core.js `dashboard`'s `plan`),
    /// as the website's getOrCreateMonthPlan does when its dashboard is viewed.
    func setSalaryReceived(_ which: SalaryTick, to received: Bool, carried: PlanAmounts, at now: Date = .now) throws {
        let stamp = Stamp.iso(now)
        try db.write { db in
            let existing = try MonthPlan.filter(sql: "month = ?", arguments: [carried.month]).fetchOne(db)
            var plan = existing
                ?? MonthPlan(
                    id: LocalID.make(), month: carried.month,
                    salaryMidCents: carried.salaryMidCents, salaryMidReceived: carried.salaryMidReceived,
                    salaryEndCents: carried.salaryEndCents, salaryEndReceived: carried.salaryEndReceived,
                    savingsCents: carried.savingsCents, updatedAt: stamp
                )
            switch which {
            case .mid: plan.salaryMidReceived = received
            case .end: plan.salaryEndReceived = received
            }
            plan.updatedAt = stamp
            try plan.save(db)
            // made here: only the tick is ours; the amounts are whatever the
            // month carries over, here or on the website
            let field = which == .mid ? "salaryMidReceived" : "salaryEndReceived"
            let before = which == .mid ? carried.salaryMidReceived : carried.salaryEndReceived
            try track(db, plan, was: existing, created: [field: before.databaseValue], stamp: stamp)
        }
    }

    // MARK: - Pieces

    /// resolvePayee: by exact trimmed name. A category picked this time becomes
    /// the payee's learned one.
    private func resolvePayee(_ db: Database, name: String, category: String?, stamp: String) throws -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        if let existing = try Payee.filter(sql: "name = ?", arguments: [name]).fetchOne(db) {
            if let category, category != existing.category {
                var payee = existing
                payee.category = category
                payee.updatedAt = stamp
                try payee.update(db)
                try track(db, payee, was: existing, stamp: stamp)
            }
            return existing.id
        }
        let created = Payee(id: LocalID.make(), name: name, category: category, defaultAccountId: nil, createdAt: stamp, updatedAt: stamp)
        try created.insert(db)
        try track(db, created, was: nil, created: category == nil ? [:] : ["category": .null], stamp: stamp)
        return created.id
    }

    /// Upserts the BillOccurrence for (billId, date). Absent means unticked, so
    /// clearing a box that has no row writes nothing.
    private func setOccurrence(_ db: Database, billId: String, date: String, field: TickField, to value: Bool, stamp: String) throws {
        let existing = try BillOccurrence.filter(sql: "billId = ? AND date = ?", arguments: [billId, date]).fetchOne(db)
        var row = existing
            ?? BillOccurrence(id: LocalID.make(), billId: billId, date: date, hit: false, paid: false, updatedAt: stamp)
        guard (field == .hit ? row.hit : row.paid) != value else { return }
        switch field {
        case .hit: row.hit = value
        case .paid: row.paid = value
        }
        row.updatedAt = stamp
        try row.save(db)
        // absent means unticked, so a new row changed just this box from false
        try track(db, row, was: existing, created: [field.rawValue: false.databaseValue], stamp: stamp)
    }

    /// Queues a write. `old` is the row before it; nil for a new row, whose
    /// `created` base (nil: the whole row is ours) says what it set. Repeated
    /// edits keep the earliest value of each field as the base.
    private func track<T: SyncedRecord>(_ db: Database, _ row: T, was old: T?, created: Values? = nil, stamp: String) throws {
        var base: Values?
        if let old {
            let before = try old.databaseDictionary, after = try row.databaseDictionary
            let changed = after.keys.filter { !["updatedAt", "createdAt"].contains($0) && before[$0] != after[$0] }
            guard !changed.isEmpty else { return }
            base = Dictionary(uniqueKeysWithValues: changed.map { ($0, before[$0] ?? .null) })
        } else {
            base = created
        }
        let table = T.databaseTableName
        if let queued = try PendingChange.fetchOne(db, key: ["tableName": table, "rowId": row.id]) {
            if queued.op == .delete || queued.base == nil {
                base = nil // whole stays whole
            } else if let earlier = queued.baseValues, let now = base {
                base = earlier.merging(now) { first, _ in first }
            }
        }
        try PendingChange(tableName: table, rowId: row.id, op: .upsert, changedAt: stamp, base: BaseCoding.encode(base)).save(db)
    }
}
