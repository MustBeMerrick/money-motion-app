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
                id: existing?.id ?? LocalID.make(),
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
            try queue(db, row, stamp)

            // ticks only ever set a box; editing never clears one
            for tick in ticks {
                try setOccurrence(db, billId: tick.billId, date: tick.date, field: tick.field, to: true, stamp: stamp)
            }

            // learn which account this payee is usually charged to
            if let payeeId, var payee = try Payee.fetchOne(db, key: payeeId), payee.defaultAccountId != draft.accountId {
                payee.defaultAccountId = draft.accountId
                payee.updatedAt = stamp
                try payee.update(db)
                try queue(db, payee, stamp)
            }
            return row.id
        }
    }

    /// deleteTransaction. Ticks it made stay ticked, as on the website.
    func deleteTransaction(_ id: String, at now: Date = .now) throws {
        try db.write { db in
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
            var plan = try MonthPlan.filter(sql: "month = ?", arguments: [carried.month]).fetchOne(db)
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
            try queue(db, plan, stamp)
        }
    }

    // MARK: - Pieces

    /// resolvePayee: by exact trimmed name. A category picked this time becomes
    /// the payee's learned one.
    private func resolvePayee(_ db: Database, name: String, category: String?, stamp: String) throws -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        if var existing = try Payee.filter(sql: "name = ?", arguments: [name]).fetchOne(db) {
            if let category, category != existing.category {
                existing.category = category
                existing.updatedAt = stamp
                try existing.update(db)
                try queue(db, existing, stamp)
            }
            return existing.id
        }
        let created = Payee(id: LocalID.make(), name: name, category: category, defaultAccountId: nil, createdAt: stamp, updatedAt: stamp)
        try created.insert(db)
        try queue(db, created, stamp)
        return created.id
    }

    /// Upserts the BillOccurrence for (billId, date). Absent means unticked, so
    /// clearing a box that has no row writes nothing.
    private func setOccurrence(_ db: Database, billId: String, date: String, field: TickField, to value: Bool, stamp: String) throws {
        var row = try BillOccurrence.filter(sql: "billId = ? AND date = ?", arguments: [billId, date]).fetchOne(db)
            ?? BillOccurrence(id: LocalID.make(), billId: billId, date: date, hit: false, paid: false, updatedAt: stamp)
        guard (field == .hit ? row.hit : row.paid) != value else { return }
        switch field {
        case .hit: row.hit = value
        case .paid: row.paid = value
        }
        row.updatedAt = stamp
        try row.save(db)
        try queue(db, row, stamp)
    }

    private func queue(_ db: Database, _ row: some SyncedRecord, _ stamp: String) throws {
        try PendingChange(tableName: type(of: row).databaseTableName, rowId: row.id, op: .upsert, changedAt: stamp).save(db)
    }
}
