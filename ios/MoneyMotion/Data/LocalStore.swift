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

    // MARK: - Applying a pull

    /// All of a pull lands, cursor included, or none of it does.
    func apply(_ pull: PullResponse, from server: String, at now: Date = .now) throws {
        try db.write { db in
            if pull.full {
                for table in Self.tables.reversed() { try table.deleteAll(db) }
            } else {
                // deletions first: a row deleted and then re-created is in both
                for d in pull.deletions {
                    guard let table = Self.tables.first(where: { $0.databaseTableName == d.tableName }) else { continue }
                    try db.execute(sql: "DELETE FROM \(table.databaseTableName.quotedDatabaseIdentifier) WHERE id = ?", arguments: [d.rowId])
                }
            }
            for row in pull.tables.all { try row.save(db) }
            try SyncState(server: server, cursor: pull.cursor, pulledAt: now).save(db)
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
