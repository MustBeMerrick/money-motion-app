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

    /// All of a pull lands, cursor included, or none of it does. Rows edited on
    /// this phone and not yet pushed (`pending_change`) survive it: each one
    /// goes to whichever side changed it last, the same rule the server applies
    /// to a push. A pull from a different server than last time drops them,
    /// since they belong to the other server's data.
    func apply(_ pull: PullResponse, from server: String, at now: Date = .now) throws {
        try db.write { db in
            if try SyncState.fetchOne(db).map({ $0.server != server }) ?? true {
                try PendingChange.deleteAll(db)
            }
            if pull.full {
                try replaceAll(db, with: pull.tables)
            } else {
                try applyDeletions(db, pull.deletions)
                // within each table, rows this phone has go first: a payee
                // renamed on the website frees its old name for a new payee
                // later in the same pull
                let rows = pull.tables.all
                for table in Self.tableNames {
                    var known: [any SyncedRecord] = [], new: [any SyncedRecord] = []
                    for row in rows where type(of: row).databaseTableName == table {
                        if try serverUpdatedAt(db, table, row.id) != nil { known.append(row) } else { new.append(row) }
                    }
                    for row in known + new { try merge(db, pulled: row) }
                }
            }
            try resolveOrphans(db)
            try dropVanishedPending(db)
            try SyncState(server: server, cursor: pull.cursor, pulledAt: now).save(db)
        }
    }

    /// A full pull: the server's copy, plus whatever local edits are newer.
    private func replaceAll(_ db: Database, with tables: PullResponse.Tables) throws {
        // keep the pending rows aside, parents first, before the wipe
        let pending = try PendingChange.fetchAll(db)
        struct Kept {
            var table: String
            var values: [String: DatabaseValue]
            var changedAt: String
        }
        var kept: [Kept] = []
        for table in Self.tableNames {
            for change in pending where change.tableName == table && change.op == .upsert {
                if let row = try Row.fetchOne(db, sql: "SELECT * FROM \(table.quotedDatabaseIdentifier) WHERE id = ?", arguments: [change.rowId]) {
                    var values: [String: DatabaseValue] = [:]
                    for (column, value) in row { values[column] = value }
                    kept.append(Kept(table: table, values: values, changedAt: change.changedAt))
                }
            }
        }

        for table in Self.tables.reversed() { try table.deleteAll(db) }
        for row in tables.all { try row.insert(db) }

        var remaps: [String: [String: String]] = [:]
        for var local in kept {
            guard let dbId = local.values["id"], var id = String.fromDatabaseValue(dbId) else { continue }
            // the server has its own row for the same charge, month or payee name
            if try serverUpdatedAt(db, local.table, id) == nil, let serverId = try naturalKeyMatch(db, local.table, local.values, besides: id) {
                try rekeyPending(db, local.table, from: id, to: serverId)
                remaps[local.table, default: [:]][id] = serverId
                id = serverId
                local.values["id"] = id.databaseValue
            }
            if let serverStamp = try serverUpdatedAt(db, local.table, id) {
                if serverStamp > local.changedAt {
                    try dropPending(db, local.table, id)
                } else {
                    try update(db, local.table, id: id, with: local.values)
                }
            } else {
                try insert(db, local.table, local.values)
            }
        }
        for (table, ids) in remaps {
            for (from, to) in ids { try repoint(db, children: table, from: from, to: to) }
        }

        // deletes made here: still deleted, unless the server changed the row later
        for change in pending where change.op == .delete {
            if let serverStamp = try serverUpdatedAt(db, change.tableName, change.rowId), serverStamp > change.changedAt {
                try dropPending(db, change.tableName, change.rowId)
            } else {
                try deleteRow(db, change.tableName, change.rowId)
            }
        }
    }

    private func applyDeletions(_ db: Database, _ deletions: [PullResponse.Deletion]) throws {
        // deletions first: a row deleted and then re-created is in both
        for d in deletions {
            guard Self.tables.contains(where: { $0.databaseTableName == d.tableName }) else { continue }
            if let mine = try PendingChange.fetchOne(db, key: ["tableName": d.tableName, "rowId": d.rowId]),
               mine.op == .upsert, let deletedAt = d.deletedAt, mine.changedAt > deletedAt {
                continue // edited here after it was deleted there: the edit wins
            }
            try deleteRow(db, d.tableName, d.rowId)
            try dropPending(db, d.tableName, d.rowId)
        }
    }

    /// One pulled row against the local copy.
    private func merge(_ db: Database, pulled row: any SyncedRecord) throws {
        let table = type(of: row).databaseTableName
        if try PendingChange.fetchOne(db, key: ["tableName": table, "rowId": row.id]) == nil,
           let localId = try naturalKeyMatch(db, table, try row.databaseDictionary, besides: row.id) {
            if try PendingChange.fetchOne(db, key: ["tableName": table, "rowId": localId]) != nil {
                // made here and there before either side heard of the other:
                // adopt the server's id, then last write wins as usual
                try db.execute(sql: "UPDATE \(table.quotedDatabaseIdentifier) SET id = ? WHERE id = ?", arguments: [row.id, localId])
                try repoint(db, children: table, from: localId, to: row.id)
                try rekeyPending(db, table, from: localId, to: row.id)
            } else {
                try deleteRow(db, table, localId)
            }
        }
        if let mine = try PendingChange.fetchOne(db, key: ["tableName": table, "rowId": row.id]) {
            guard row.updatedAt > mine.changedAt else { return }
            try dropPending(db, table, row.id)
        }
        try row.save(db)
    }

    /// Unsent rows whose parent is gone (say, a transaction on an account deleted
    /// on the website): dropped if they can't exist without it, as the server
    /// drops such a pushed change; otherwise the link is cleared. A pulled row
    /// that doesn't fit is the server's mistake, and fails the whole pull.
    private func resolveOrphans(_ db: Database) throws {
        // a few rounds, in case dropping one row strands another
        for _ in 0..<3 {
            let violations = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check")
            if violations.isEmpty { return }
            for v in violations {
                let table: String = v["table"]
                let rowid: Int64 = v["rowid"]
                let fkid: Int = v["fkid"]
                let column: String? = try Row.fetchAll(db, sql: "PRAGMA foreign_key_list(\(table.quotedDatabaseIdentifier))")
                    .first { $0["id"] == fkid }?["from"]
                guard let column, let id = try String.fetchOne(db, sql: "SELECT id FROM \(table.quotedDatabaseIdentifier) WHERE rowid = ?", arguments: [rowid]),
                      try PendingChange.fetchOne(db, key: ["tableName": table, "rowId": id]) != nil
                else { continue }
                if Self.foreignKeys[table]?.first(where: { $0.field == column })?.required ?? true {
                    try deleteRow(db, table, id)
                    try dropPending(db, table, id)
                } else {
                    try db.execute(sql: "UPDATE \(table.quotedDatabaseIdentifier) SET \(column.quotedDatabaseIdentifier) = NULL WHERE id = ?", arguments: [id])
                }
            }
        }
    }

    /// A pending edit whose row went with its parent has nothing left to send.
    private func dropVanishedPending(_ db: Database) throws {
        for table in Self.tableNames {
            try db.execute(
                sql: "DELETE FROM pending_change WHERE tableName = ? AND op = 'upsert' AND rowId NOT IN (SELECT id FROM \(table.quotedDatabaseIdentifier))",
                arguments: [table]
            )
        }
    }

    // MARK: - Row helpers, by table name

    private func serverUpdatedAt(_ db: Database, _ table: String, _ id: String) throws -> String? {
        try String.fetchOne(db, sql: "SELECT updatedAt FROM \(table.quotedDatabaseIdentifier) WHERE id = ?", arguments: [id])
    }

    /// Another row with the same natural key (bill + date, month, payee name).
    private func naturalKeyMatch(_ db: Database, _ table: String, _ values: [String: DatabaseValue], besides id: String) throws -> String? {
        guard let key = Self.naturalKeys[table] else { return nil }
        let clause = key.map { "\($0.quotedDatabaseIdentifier) = ?" }.joined(separator: " AND ")
        return try String.fetchOne(
            db, sql: "SELECT id FROM \(table.quotedDatabaseIdentifier) WHERE \(clause) AND id != ?",
            arguments: StatementArguments(key.map { values[$0] ?? .null } + [id.databaseValue])
        )
    }

    private func insert(_ db: Database, _ table: String, _ values: [String: DatabaseValue]) throws {
        let columns = Array(values.keys)
        try db.execute(
            sql: "INSERT INTO \(table.quotedDatabaseIdentifier) (\(columns.map(\.quotedDatabaseIdentifier).joined(separator: ", "))) VALUES (\(databaseQuestionMarks(count: columns.count)))",
            arguments: StatementArguments(columns.map { values[$0]! })
        )
    }

    private func update(_ db: Database, _ table: String, id: String, with values: [String: DatabaseValue]) throws {
        let columns = values.keys.filter { $0 != "id" }
        try db.execute(
            sql: "UPDATE \(table.quotedDatabaseIdentifier) SET \(columns.map { "\($0.quotedDatabaseIdentifier) = ?" }.joined(separator: ", ")) WHERE id = ?",
            arguments: StatementArguments(columns.map { values[$0]! } + [id.databaseValue])
        )
    }

    private func deleteRow(_ db: Database, _ table: String, _ id: String) throws {
        try db.execute(sql: "DELETE FROM \(table.quotedDatabaseIdentifier) WHERE id = ?", arguments: [id])
    }

    /// Children of a row that changed id follow it.
    private func repoint(_ db: Database, children parent: String, from: String, to: String) throws {
        for (child, keys) in Self.foreignKeys {
            for key in keys where key.parent == parent {
                try db.execute(
                    sql: "UPDATE \(child.quotedDatabaseIdentifier) SET \(key.field.quotedDatabaseIdentifier) = ? WHERE \(key.field.quotedDatabaseIdentifier) = ?",
                    arguments: [to, from]
                )
            }
        }
    }

    private func rekeyPending(_ db: Database, _ table: String, from: String, to: String) throws {
        try db.execute(sql: "UPDATE OR REPLACE pending_change SET rowId = ? WHERE tableName = ? AND rowId = ?", arguments: [to, table, from])
    }

    func dropPending(_ db: Database, _ table: String, _ id: String) throws {
        try db.execute(sql: "DELETE FROM pending_change WHERE tableName = ? AND rowId = ?", arguments: [table, id])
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
