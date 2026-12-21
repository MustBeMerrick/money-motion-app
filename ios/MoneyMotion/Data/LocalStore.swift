import Foundation
import GRDB

/// The phone's own database. Everything on screen is read from here, so the app
/// works the same with or without a connection.
struct LocalStore: Sendable {
    let db: any DatabaseWriter

    /// Every synced table, parents before children (SYNC_TABLES in lib/core/sync.ts).
    static let tables: [any SyncedRecord.Type] = [
        Account.self, Payee.self, Bill.self, BillMatchRule.self, BillOccurrence.self,
        LedgerTransaction.self, ExtraIncome.self, PiggyBucket.self, MonthPlan.self,
    ]

    static var tableNames: [String] { tables.map { $0.databaseTableName } }

    /// FOREIGN_KEYS in lib/core/sync.ts. `required`: the row can't exist
    /// without its parent (a transfer's toAccountId included).
    static let foreignKeys: [String: [(field: String, parent: String, required: Bool)]] = [
        "Payee": [("defaultAccountId", "Account", false)],
        "BillMatchRule": [("billId", "Bill", true)],
        "BillOccurrence": [("billId", "Bill", true)],
        "Transaction": [("accountId", "Account", true), ("toAccountId", "Account", true), ("payeeId", "Payee", false)],
    ]

    /// NATURAL_KEYS in lib/core/sync.ts: unique besides id.
    static let naturalKeys: [String: [String]] = [
        "BillOccurrence": ["billId", "date"],
        "MonthPlan": ["month"],
        "Payee": ["name"],
    ]

    init(_ db: any DatabaseWriter) throws {
        self.db = db
        try Self.migrator.migrate(db)
    }

    static func onDisk() throws -> LocalStore {
        let dir = URL.applicationSupportDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try LocalStore(DatabasePool(path: dir.appending(path: "moneymotion.sqlite").path))
    }

    static func inMemory() throws -> LocalStore {
        try LocalStore(DatabaseQueue())
    }

    // Foreign keys mirror the server's, so deleting a bill takes its ticks and
    // rules along and deleting a payee clears it from its transactions, exactly
    // as they did there (the server sends no tombstones for those rows). They
    // are deferred: a pull is only checked once all of it is in.
    private static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("v1") { db in
            try db.create(table: "Account") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("type", .text).notNull()
                t.column("startingBalanceCents", .integer).notNull()
                t.column("color", .text)
                t.column("color2", .text)
                t.column("sortOrder", .integer).notNull()
                t.column("active", .boolean).notNull()
                t.column("createdAt", .text).notNull()
                t.column("updatedAt", .text).notNull()
            }
            try db.create(table: "Payee") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull().unique()
                t.column("category", .text)
                t.column("defaultAccountId", .text).references("Account", onDelete: .setNull, deferred: true)
                t.column("createdAt", .text).notNull()
                t.column("updatedAt", .text).notNull()
            }
            try db.create(table: "Bill") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("amountCents", .integer).notNull()
                t.column("shared", .boolean).notNull()
                t.column("reimburseCents", .integer).notNull()
                t.column("frequency", .text).notNull()
                t.column("dueDay", .integer).notNull()
                t.column("dueMonth", .integer)
                t.column("dueWeekday", .integer)
                t.column("color", .text)
                t.column("active", .boolean).notNull()
                t.column("createdAt", .text).notNull()
                t.column("updatedAt", .text).notNull()
            }
            try db.create(table: "BillMatchRule") { t in
                t.primaryKey("id", .text)
                t.column("billId", .text).notNull().indexed().references("Bill", onDelete: .cascade, deferred: true)
                t.column("payee", .text)
                t.column("category", .text)
                t.column("amountCents", .integer)
                t.column("matchAll", .boolean).notNull()
                t.column("sortOrder", .integer).notNull()
                t.column("updatedAt", .text).notNull()
            }
            try db.create(table: "BillOccurrence") { t in
                t.primaryKey("id", .text)
                t.column("billId", .text).notNull().references("Bill", onDelete: .cascade, deferred: true)
                t.column("date", .text).notNull().indexed()
                t.column("hit", .boolean).notNull()
                t.column("paid", .boolean).notNull()
                t.column("updatedAt", .text).notNull()
                t.uniqueKey(["billId", "date"])
            }
            try db.create(table: "Transaction") { t in
                t.primaryKey("id", .text)
                t.column("type", .text).notNull()
                t.column("date", .text).notNull().indexed()
                t.column("amountCents", .integer).notNull()
                t.column("reimbursement", .boolean).notNull()
                t.column("accountId", .text).notNull().indexed().references("Account", deferred: true)
                t.column("toAccountId", .text).indexed().references("Account", deferred: true)
                t.column("payeeId", .text).indexed().references("Payee", onDelete: .setNull, deferred: true)
                t.column("category", .text)
                t.column("memo", .text)
                t.column("createdAt", .text).notNull()
                t.column("updatedAt", .text).notNull()
            }
            try db.create(table: "ExtraIncome") { t in
                t.primaryKey("id", .text)
                t.column("source", .text).notNull()
                t.column("expectedCents", .integer).notNull()
                t.column("receivedCents", .integer).notNull()
                t.column("sortOrder", .integer).notNull()
                t.column("createdAt", .text).notNull()
                t.column("updatedAt", .text).notNull()
            }
            try db.create(table: "PiggyBucket") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("kind", .text).notNull()
                t.column("startedOn", .text)
                t.column("startDate", .text).notNull()
                t.column("principalCents", .integer).notNull()
                t.column("ratePerDayCents", .integer).notNull()
                t.column("targetCents", .integer)
                t.column("totalCents", .integer)
                t.column("archived", .boolean).notNull()
                t.column("createdAt", .text).notNull()
                t.column("updatedAt", .text).notNull()
            }
            try db.create(table: "MonthPlan") { t in
                t.primaryKey("id", .text)
                t.column("month", .text).notNull().unique()
                t.column("salaryMidCents", .integer).notNull()
                t.column("salaryMidReceived", .boolean).notNull()
                t.column("salaryEndCents", .integer).notNull()
                t.column("salaryEndReceived", .boolean).notNull()
                t.column("savingsCents", .integer).notNull()
                t.column("updatedAt", .text).notNull()
            }
            try db.create(table: "sync_state") { t in
                t.primaryKey("id", .integer)
                t.column("server", .text).notNull()
                t.column("cursor", .text).notNull()
                t.column("pulledAt", .datetime).notNull()
            }
        }
        // Every local write, waiting to be pushed: one entry per row, the
        // latest op winning. The row itself is read at push time.
        m.registerMigration("v2") { db in
            try db.create(table: "pending_change") { t in
                t.column("tableName", .text).notNull()
                t.column("rowId", .text).notNull()
                t.column("op", .text).notNull()
                t.column("changedAt", .text).notNull()
                t.primaryKey(["tableName", "rowId"])
            }
        }
        // What each queued edit changed and from what (a three-way merge base),
        // a refusal from the server, and transactions whose account was deleted
        // on the website before they were sent.
        m.registerMigration("v3") { db in
            try db.alter(table: "pending_change") { t in
                t.add(column: "base", .text)
                t.add(column: "rejected", .text)
            }
            try db.create(table: "stranded_transaction") { t in
                t.primaryKey("id", .text)
                t.column("data", .text).notNull()
                t.column("reason", .text).notNull()
                t.column("strandedAt", .text).notNull()
            }
        }
        return m
    }

    // MARK: - Reading

    func syncState() throws -> SyncState? {
        try db.read { try SyncState.fetchOne($0) }
    }

    /// Whole tables in the website's order (lib/data.ts), which core.js keeps.
    func dashboardTables() throws -> DashboardTables {
        try db.read { db in
            DashboardTables(
                accounts: try Account.order(sql: "sortOrder, name").fetchAll(db),
                transactions: try LedgerTransaction.fetchAll(db),
                plans: try MonthPlan.fetchAll(db),
                bills: try Bill.order(sql: "dueMonth, dueDay, name").fetchAll(db),
                occurrences: try BillOccurrence.fetchAll(db),
                extras: try ExtraIncome.order(sql: "sortOrder, createdAt").fetchAll(db),
                buckets: try PiggyBucket.filter(sql: "NOT archived").order(sql: "createdAt").fetchAll(db)
            )
        }
    }
}

struct DashboardTables: Sendable {
    var accounts: [Account]
    var transactions: [LedgerTransaction]
    var plans: [MonthPlan]
    var bills: [Bill]
    var occurrences: [BillOccurrence]
    var extras: [ExtraIncome]
    var buckets: [PiggyBucket]
}
