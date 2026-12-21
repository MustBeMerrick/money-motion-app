import Foundation
import GRDB

// Sync against the server: applying a pull without losing unsent work, building
// a push from the queue, and applying the server's reply. The server's rules
// are in lib/core/sync.ts and lib/sync.ts; this is the phone's half.
//
// Conflicts are settled per field where the phone knows what it changed
// (`PendingChange.base`): the server's row, plus the phone's changes to fields
// the server didn't touch. A field both sides changed goes to the later edit.
// A row with no base (one the phone created whole) goes to the later edit as a
// whole.

/// A row as column values, by table name.
typealias Values = [String: DatabaseValue]

/// Something sync did on its own that you'd want to know about.
struct SyncNotice: Identifiable, Sendable, Equatable {
    var id = UUID()
    var text: String
}

/// An unsent transaction whose account was deleted on the website. Kept aside
/// until you pick another account for it, or discard it.
struct StrandedTransaction: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    static let databaseTableName = "stranded_transaction"

    var id: String
    /// the LedgerTransaction, as JSON
    var data: String
    var reason: String
    var strandedAt: String

    var transaction: LedgerTransaction? {
        try? JSONDecoder().decode(LedgerTransaction.self, from: Data(data.utf8))
    }
}

/// A set-aside transaction, ready for the transaction sheet.
struct StrandedLine: Identifiable, Sendable {
    var stranded: StrandedTransaction
    var line: TransactionLine
    var id: String { stranded.id }
}

/// One line in the list of unsent changes.
struct PendingSummary: Identifiable, Sendable {
    var id: String
    var text: String
    /// the server's reason, if it refused this change
    var rejected: String?
    var tableName: String
    var rowId: String
}

/// What a push sends, and the queue entries it covers.
struct PushBatch: Sendable {
    var changes: [OutgoingChange]
    var sent: [PendingChange]
}

/// A Change (lib/core/sync.ts), as the server's push expects it.
struct OutgoingChange: Encodable, Sendable {
    struct RowData: Encodable, Sendable {
        let record: any SyncedRecord
        func encode(to encoder: any Encoder) throws { try record.encode(to: encoder) }
    }

    var table: String
    var id: String
    var op: PendingChange.Op
    var updatedAt: String
    var data: RowData?
}

enum BaseCoding {
    /// Values as a JSON object; nil stays nil (a whole row).
    static func encode(_ values: Values?) -> String? {
        guard let values else { return nil }
        let object = values.mapValues { v -> Any in
            switch v.storage {
            case .null: NSNull()
            case .int64(let i): i
            case .double(let d): d
            case .string(let s): s
            case .blob(let b): b.base64EncodedString()
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func decode(_ text: String?) -> Values? {
        guard let text, let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return nil }
        return object.mapValues { v in
            switch v {
            case let s as String: s.databaseValue
            case let n as NSNumber: CFNumberIsFloatType(n) ? n.doubleValue.databaseValue : n.int64Value.databaseValue
            default: .null
            }
        }
    }
}

enum ClockCheck {
    /// The server's clock, from a pull: its cursor is the server's time less
    /// a 5-second overlap (CURSOR_OVERLAP_MS in lib/sync.ts).
    static func serverTime(cursor: String) -> Date? {
        Stamp.date(cursor).map { $0.addingTimeInterval(5) }
    }

    /// A warning when this phone's clock is more than two minutes off the
    /// server's, which would make sync misjudge which edit came last.
    static func notice(cursor: String, sentAt: Date, receivedAt: Date) -> SyncNotice? {
        guard let server = serverTime(cursor: cursor) else { return nil }
        let phone = sentAt.addingTimeInterval(receivedAt.timeIntervalSince(sentAt) / 2)
        let skew = phone.timeIntervalSince(server)
        guard abs(skew) > 120 else { return nil }
        let minutes = Int((abs(skew) / 60).rounded())
        return SyncNotice(text: "This phone's clock is \(minutes) minutes \(skew > 0 ? "ahead of" : "behind") the server's. Sync decides which edit came last by time, so set the clock automatically in Settings › General › Date & Time.")
    }
}

extension LocalStore {
    // MARK: - Applying a pull

    /// All of a pull lands, cursor included, or none of it does. Unsent edits
    /// survive it (see the top of this file). A pull from a different server
    /// than last time drops them, since they belong to the other server's data.
    @discardableResult
    func apply(_ pull: PullResponse, from server: String, at now: Date = .now) throws -> [SyncNotice] {
        try db.write { db in
            var notices: [SyncNotice] = []
            if try SyncState.fetchOne(db).map({ $0.server != server }) ?? true {
                try PendingChange.deleteAll(db)
                try StrandedTransaction.deleteAll(db)
            }
            if pull.full {
                try replaceAll(db, with: pull.tables, now: now, notices: &notices)
            } else {
                try applyDeletions(db, pull.deletions, notices: &notices)
                // within each table, rows this phone has go first: a payee
                // renamed on the website frees its old name for a new payee
                // later in the same pull
                let rows = pull.tables.all
                for table in Self.tableNames {
                    var known: [any SyncedRecord] = [], new: [any SyncedRecord] = []
                    for row in rows where type(of: row).databaseTableName == table {
                        if try values(db, table, row.id) != nil { known.append(row) } else { new.append(row) }
                    }
                    for row in known + new { try merge(db, pulled: row, now: now, notices: &notices) }
                }
            }
            try strandOrphans(db, notices: &notices)
            try dropVanishedPending(db)
            try SyncState(server: server, cursor: pull.cursor, pulledAt: now).save(db)
            return notices
        }
    }

    /// A full pull: the server's copy, then the unsent edits merged back in.
    private func replaceAll(_ db: Database, with tables: PullResponse.Tables, now: Date, notices: inout [SyncNotice]) throws {
        // set the unsent rows aside, parents first, before the wipe
        let pending = try PendingChange.fetchAll(db)
        var kept: [(entry: PendingChange, values: Values)] = []
        for table in Self.tableNames {
            for entry in pending where entry.tableName == table && entry.op == .upsert {
                if let row = try values(db, table, entry.rowId) { kept.append((entry, row)) }
            }
        }

        for table in Self.tables.reversed() { try table.deleteAll(db) }
        for row in tables.all { try row.insert(db) }

        var remaps: [(table: String, from: String, to: String)] = []
        for item in kept {
            var entry = item.entry
            var local = item.values
            var server = try values(db, entry.tableName, entry.rowId)
            // the server has its own row for the same charge, month or payee name
            if server == nil, let serverId = try naturalKeyMatch(db, entry.tableName, local, besides: entry.rowId) {
                try rekeyPending(db, entry.tableName, from: entry.rowId, to: serverId)
                remaps.append((entry.tableName, entry.rowId, serverId))
                entry.rowId = serverId
                local["id"] = serverId.databaseValue
                server = try values(db, entry.tableName, serverId)
            }
            try reconcile(db, entry, server: server, local: local, now: now, notices: &notices)
        }
        for r in remaps { try repoint(db, children: r.table, from: r.from, to: r.to) }

        for entry in pending where entry.op == .delete {
            try reconcile(db, entry, server: try values(db, entry.tableName, entry.rowId), local: nil, now: now, notices: &notices)
        }
    }

    private func applyDeletions(_ db: Database, _ deletions: [PullResponse.Deletion], notices: inout [SyncNotice]) throws {
        // deletions first: a row deleted and then re-created is in both
        for d in deletions {
            guard Self.tableNames.contains(d.tableName) else { continue }
            let mine = try PendingChange.fetchOne(db, key: ["tableName": d.tableName, "rowId": d.rowId])
            if let mine, mine.op == .upsert, let deletedAt = d.deletedAt, mine.changedAt > deletedAt {
                continue // edited here after it was deleted there: the edit wins
            }
            if let mine, mine.op == .upsert, d.tableName == LedgerTransaction.databaseTableName,
               let row = try values(db, d.tableName, d.rowId) {
                notices.append(SyncNotice(text: "\(try describeTransaction(db, row)): your edit was dropped, because it was deleted on the website afterwards."))
            }
            try deleteRow(db, d.tableName, d.rowId)
            try dropPending(db, d.tableName, d.rowId)
        }
    }

    /// One pulled row against the local copy.
    private func merge(_ db: Database, pulled row: any SyncedRecord, now: Date, notices: inout [SyncNotice]) throws {
        let table = type(of: row).databaseTableName
        let server = try row.databaseDictionary
        if try PendingChange.fetchOne(db, key: ["tableName": table, "rowId": row.id]) == nil,
           let localId = try naturalKeyMatch(db, table, server, besides: row.id) {
            if try PendingChange.fetchOne(db, key: ["tableName": table, "rowId": localId]) != nil {
                // made here and there before either side heard of the other:
                // adopt the server's id, then merge as usual
                try rekey(db, table, from: localId, to: row.id)
            } else {
                try deleteRow(db, table, localId)
            }
        }
        if let entry = try PendingChange.fetchOne(db, key: ["tableName": table, "rowId": row.id]) {
            try reconcile(db, entry, server: server, local: try values(db, table, row.id), now: now, notices: &notices)
        } else {
            try row.save(db)
        }
    }

    /// Settles one queued change against the server's row (nil: the server
    /// doesn't have it). Writes the result locally, and keeps in the queue
    /// only what the phone still has to send.
    private func reconcile(_ db: Database, _ entry: PendingChange, server: Values?, local: Values?, now: Date,
                           notices: inout [SyncNotice]) throws {
        let table = entry.tableName
        let isTransaction = table == LedgerTransaction.databaseTableName
        let serverStamp = server?["updatedAt"].flatMap(String.fromDatabaseValue)

        if entry.op == .delete {
            guard let server, let serverStamp, serverStamp > entry.changedAt else {
                try deleteRow(db, table, entry.rowId)
                return
            }
            try put(db, table, server)
            try dropPending(db, table, entry.rowId)
            if isTransaction {
                notices.append(SyncNotice(text: "\(try describeTransaction(db, server)): you deleted it, but it was edited on the website afterwards, so it's back."))
            }
            return
        }

        guard let local else {
            if let server { try put(db, table, server) }
            try dropPending(db, table, entry.rowId)
            return
        }
        guard let server, let serverStamp else {
            try put(db, table, local)
            return
        }

        guard let base = entry.baseValues else {
            // a row made here, whole: the later one wins
            if serverStamp > entry.changedAt {
                try put(db, table, server)
                try dropPending(db, table, entry.rowId)
                if isTransaction, Self.differ(server, local) {
                    notices.append(SyncNotice(text: "\(try describeTransaction(db, server)): the website's newer edit replaced yours."))
                }
            } else {
                try put(db, table, local)
            }
            return
        }

        var merged = server
        var stillMine: Values = [:]
        var lost: [String] = []
        for (field, before) in base {
            let theirs = server[field] ?? .null, mine = local[field] ?? .null
            if theirs == mine { continue }
            // the website left this field alone, or changed it before we did
            if theirs == before || entry.changedAt > serverStamp {
                merged[field] = mine
                stillMine[field] = theirs
            } else {
                lost.append(field)
            }
        }
        if stillMine.isEmpty {
            try put(db, table, server)
            try dropPending(db, table, entry.rowId)
        } else {
            // newer than the server's row, or the push would lose to it
            let stamp = Stamp.after(serverStamp, now: now)
            merged["updatedAt"] = stamp.databaseValue
            try put(db, table, merged)
            var updated = entry
            updated.changedAt = stamp
            updated.base = BaseCoding.encode(stillMine)
            try updated.save(db)
        }
        if isTransaction, !lost.isEmpty {
            notices.append(SyncNotice(text: "\(try describeTransaction(db, server)): the website's newer edit replaced your \(Self.describeChange(lost, mine: local, theirs: server))."))
        }
    }

    /// Unsent rows whose parent is gone. A transaction (its account deleted on
    /// the website) is set aside for you to give another account; a tick on a
    /// deleted bill is dropped, as the server drops it; an optional link is
    /// cleared. A pulled row that doesn't fit is the server's mistake, and fails
    /// the whole pull.
    private func strandOrphans(_ db: Database, notices: inout [SyncNotice]) throws {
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
                guard let column,
                      let id = try String.fetchOne(db, sql: "SELECT id FROM \(table.quotedDatabaseIdentifier) WHERE rowid = ?", arguments: [rowid]),
                      try PendingChange.fetchOne(db, key: ["tableName": table, "rowId": id]) != nil
                else { continue }
                if Self.foreignKeys[table]?.first(where: { $0.field == column })?.required ?? true {
                    if table == LedgerTransaction.databaseTableName {
                        try strand(db, id, reason: "Its account was deleted on the website.", notices: &notices)
                    } else {
                        try deleteRow(db, table, id)
                        try dropPending(db, table, id)
                    }
                } else {
                    try db.execute(sql: "UPDATE \(table.quotedDatabaseIdentifier) SET \(column.quotedDatabaseIdentifier) = NULL WHERE id = ?", arguments: [id])
                }
            }
        }
    }

    private func strand(_ db: Database, _ id: String, reason: String, notices: inout [SyncNotice]) throws {
        guard let t = try LedgerTransaction.fetchOne(db, key: id), let row = try values(db, LedgerTransaction.databaseTableName, id) else { return }
        let description = try describeTransaction(db, row)
        try StrandedTransaction(
            id: id, data: String(decoding: try JSONEncoder().encode(t), as: UTF8.self),
            reason: reason, strandedAt: Stamp.iso(.now)
        ).save(db)
        try deleteRow(db, LedgerTransaction.databaseTableName, id)
        try dropPending(db, LedgerTransaction.databaseTableName, id)
        notices.append(SyncNotice(text: "\(description): \(reason) Pick another account for it under Sync."))
    }

    /// A queued edit whose row went with its parent has nothing left to send.
    private func dropVanishedPending(_ db: Database) throws {
        for table in Self.tableNames {
            try db.execute(
                sql: "DELETE FROM pending_change WHERE tableName = ? AND op = 'upsert' AND rowId NOT IN (SELECT id FROM \(table.quotedDatabaseIdentifier))",
                arguments: [table]
            )
        }
    }

    // MARK: - Pushing

    /// Every queued change the server hasn't refused, each upsert carrying its
    /// row as it is now.
    func pushBatch() throws -> PushBatch {
        try db.read { db in
            var batch = PushBatch(changes: [], sent: [])
            let entries = try PendingChange.filter(sql: "rejected IS NULL").fetchAll(db)
            for type in Self.tables {
                let table = type.databaseTableName
                for entry in entries where entry.tableName == table {
                    var data: OutgoingChange.RowData?
                    if entry.op == .upsert {
                        guard let record = try type.fetchOne(db, key: entry.rowId) else { continue }
                        data = .init(record: record)
                    }
                    batch.changes.append(OutgoingChange(table: table, id: entry.rowId, op: entry.op, updatedAt: entry.changedAt, data: data))
                    batch.sent.append(entry)
                }
            }
            return batch
        }
    }

    /// The server's answer to a push. A row edited again while the push was
    /// on its way keeps its queue entry, to go with the next push.
    @discardableResult
    func applyPushReply(_ reply: PushResponse, sent: [PendingChange]) throws -> [SyncNotice] {
        try db.write { db in
            var notices: [SyncNotice] = []
            var sentAt: [String: String] = [:] // "table/id" -> changedAt when sent
            for s in sent { sentAt["\(s.tableName)/\(s.rowId)"] = s.changedAt }
            func unchanged(_ table: String, _ id: String) throws -> Bool {
                guard let sent = sentAt["\(table)/\(id)"] else { return false }
                return try PendingChange.fetchOne(db, key: ["tableName": table, "rowId": id])?.changedAt == sent
            }

            // the server had the same charge, month or payee under another id
            for r in reply.remaps {
                if try values(db, r.table, r.serverId) != nil {
                    // and the phone already has it: fold ours into it
                    try repoint(db, children: r.table, from: r.clientId, to: r.serverId)
                    try deleteRow(db, r.table, r.clientId)
                    try dropPending(db, r.table, r.clientId)
                } else {
                    try rekey(db, r.table, from: r.clientId, to: r.serverId)
                }
                if let changedAt = sentAt.removeValue(forKey: "\(r.table)/\(r.clientId)") {
                    sentAt["\(r.table)/\(r.serverId)"] = changedAt
                }
            }

            // the server's row was newer: it stands
            for o in reply.overrides {
                guard let row = o.row, try unchanged(o.table, row.id) else { continue }
                let local = try values(db, o.table, row.id)
                let server = try row.databaseDictionary
                try put(db, o.table, server)
                try dropPending(db, o.table, row.id)
                sentAt["\(o.table)/\(row.id)"] = nil
                if o.table == LedgerTransaction.databaseTableName, let local, Self.differ(server, local) {
                    notices.append(SyncNotice(text: "\(try describeTransaction(db, server)): the website's newer edit replaced yours."))
                }
            }

            // its parent is gone on the server
            for d in reply.dropped {
                guard try unchanged(d.table, d.id) else { continue }
                if d.table == LedgerTransaction.databaseTableName {
                    try strand(db, d.id, reason: "Its account was deleted on the website.", notices: &notices)
                } else {
                    try deleteRow(db, d.table, d.id)
                    try dropPending(db, d.table, d.id)
                }
                sentAt["\(d.table)/\(d.id)"] = nil
            }

            // everything else landed
            for key in sentAt.keys {
                let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
                if try unchanged(parts[0], parts[1]) { try dropPending(db, parts[0], parts[1]) }
            }
            return notices
        }
    }

    /// The server refused this change: set it aside, with its reason, so the
    /// rest can go. Editing the row again, or discarding it, clears that.
    func markRejected(table: String, id: String, reason: String) throws {
        try db.write { db in
            try db.execute(sql: "UPDATE pending_change SET rejected = ? WHERE tableName = ? AND rowId = ?", arguments: [reason, table, id])
        }
    }

    /// Forgets a refused change and puts the server's copy back on the next
    /// full sync. The local row stays as it is until then.
    func discardPending(table: String, id: String) throws {
        try db.write { db in try dropPending(db, table, id) }
    }

    // MARK: - Ahead and behind

    /// How many rows a pull would change here: ones this phone doesn't have or
    /// has an older copy of (not merely a different one: the server clamps a
    /// fast phone clock), and deletions of rows it still has.
    func behindCount(_ pull: PullResponse) throws -> Int {
        try db.read { db in
            var count = 0
            for row in pull.tables.all {
                let table = type(of: row).databaseTableName
                if let local = try values(db, table, row.id)?["updatedAt"].flatMap(String.fromDatabaseValue) {
                    if row.updatedAt > local { count += 1 }
                } else if let mine = try PendingChange.fetchOne(db, key: ["tableName": table, "rowId": row.id]), mine.op == .delete {
                    if row.updatedAt > mine.changedAt { count += 1 }
                } else {
                    count += 1
                }
            }
            for d in pull.deletions where Self.tableNames.contains(d.tableName) {
                if try values(db, d.tableName, d.rowId) != nil { count += 1 }
            }
            return count
        }
    }

    func pendingSummaries() throws -> [PendingSummary] {
        try db.read { db in
            try PendingChange.order(sql: "changedAt DESC").fetchAll(db).map { entry in
                PendingSummary(
                    id: "\(entry.tableName)/\(entry.rowId)",
                    text: try describe(db, entry),
                    rejected: entry.rejected,
                    tableName: entry.tableName,
                    rowId: entry.rowId
                )
            }
        }
    }

    func strandedLines() throws -> [StrandedLine] {
        try db.read { db in
            try StrandedTransaction.order(sql: "strandedAt").fetchAll(db).compactMap { s in
                guard let t = s.transaction else { return nil }
                let name = { (id: String?) in try id.flatMap { try String.fetchOne(db, sql: "SELECT name FROM Account WHERE id = ?", arguments: [$0]) } }
                return StrandedLine(stranded: s, line: TransactionLine(
                    transaction: t,
                    payeeName: try t.payeeId.flatMap { try String.fetchOne(db, sql: "SELECT name FROM Payee WHERE id = ?", arguments: [$0]) },
                    accountName: try name(t.accountId) ?? "Deleted account",
                    toAccountName: try name(t.toAccountId)
                ))
            }
        }
    }

    func discardStranded(_ id: String) throws {
        try db.write { db in _ = try StrandedTransaction.deleteOne(db, key: id) }
    }

    // MARK: - Words

    private func describe(_ db: Database, _ entry: PendingChange) throws -> String {
        let row = try values(db, entry.tableName, entry.rowId)
        switch (entry.tableName, row) {
        case (_, nil):
            return entry.tableName == LedgerTransaction.databaseTableName ? "Deleted a transaction" : "Deleted a \(entry.tableName) row"
        case (LedgerTransaction.databaseTableName, let row?):
            return try describeTransaction(db, row)
        case (BillOccurrence.databaseTableName, let row?):
            let bill = try String.fetchOne(db, sql: "SELECT name FROM Bill WHERE id = ?", arguments: [row["billId"] ?? .null]) ?? "Bill"
            let date = row["date"].flatMap(String.fromDatabaseValue).map { LocalDate.short($0) } ?? ""
            let hit = row["hit"].flatMap(Bool.fromDatabaseValue) ?? false
            let paid = row["paid"].flatMap(Bool.fromDatabaseValue) ?? false
            return "\(bill), \(date): Hit \(hit ? "✓" : "–"), Paid \(paid ? "✓" : "–")"
        case (MonthPlan.databaseTableName, let row?):
            let month = row["month"].flatMap(String.fromDatabaseValue) ?? ""
            return "\(LocalDate.monthName(month)) salary received"
        case (Payee.databaseTableName, let row?):
            return "Payee \(row["name"].flatMap(String.fromDatabaseValue) ?? "")"
        default:
            return "\(entry.tableName) change"
        }
    }

    /// "Corner Café, Dec 18 ($4.50)"
    func describeTransaction(_ db: Database, _ row: Values) throws -> String {
        let payee = try row["payeeId"].flatMap(String.fromDatabaseValue).flatMap {
            try String.fetchOne(db, sql: "SELECT name FROM Payee WHERE id = ?", arguments: [$0])
        }
        let type = row["type"].flatMap(String.fromDatabaseValue)
        let name = payee ?? (type == "TRANSFER" ? "Transfer" : "Transaction")
        let date = row["date"].flatMap(String.fromDatabaseValue).map { LocalDate.short($0) } ?? ""
        let cents = row["amountCents"].flatMap(Int.fromDatabaseValue) ?? 0
        return "\(name), \(date) (\(dollars(cents)))"
    }

    /// "amount ($5.25 → $4.75)", "memo and date"
    private static func describeChange(_ fields: [String], mine: Values, theirs: Values) -> String {
        let words = ["amountCents": "amount", "date": "date", "payeeId": "payee", "category": "category", "memo": "memo",
                     "accountId": "account", "toAccountId": "account", "type": "type", "reimbursement": "reimbursement"]
        var names: [String] = []
        for f in fields.sorted() {
            var name = words[f] ?? f
            if f == "amountCents", let m = mine[f].flatMap(Int.fromDatabaseValue), let t = theirs[f].flatMap(Int.fromDatabaseValue) {
                name += " (\(dollars(m)) → \(dollars(t)))"
            }
            if !names.contains(name) { names.append(name) }
        }
        return names.count < 2 ? names.joined() : names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    /// Different apart from timestamps.
    private static func differ(_ a: Values, _ b: Values) -> Bool {
        let ignore: Set = ["updatedAt", "createdAt"]
        return Set(a.keys).union(b.keys).subtracting(ignore).contains { (a[$0] ?? .null) != (b[$0] ?? .null) }
    }

    // MARK: - Row helpers, by table name

    func values(_ db: Database, _ table: String, _ id: String) throws -> Values? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM \(table.quotedDatabaseIdentifier) WHERE id = ?", arguments: [id]) else { return nil }
        var values: Values = [:]
        for (column, value) in row { values[column] = value }
        return values
    }

    /// Another row with the same natural key (bill + date, month, payee name).
    private func naturalKeyMatch(_ db: Database, _ table: String, _ values: Values, besides id: String) throws -> String? {
        guard let key = Self.naturalKeys[table] else { return nil }
        let clause = key.map { "\($0.quotedDatabaseIdentifier) = ?" }.joined(separator: " AND ")
        return try String.fetchOne(
            db, sql: "SELECT id FROM \(table.quotedDatabaseIdentifier) WHERE \(clause) AND id != ?",
            arguments: StatementArguments(key.map { values[$0] ?? .null } + [id.databaseValue])
        )
    }

    /// Update the row if it's here, insert it if not.
    private func put(_ db: Database, _ table: String, _ values: Values) throws {
        guard let id = values["id"].flatMap(String.fromDatabaseValue) else { return }
        if try self.values(db, table, id) != nil {
            let columns = values.keys.filter { $0 != "id" }
            try db.execute(
                sql: "UPDATE \(table.quotedDatabaseIdentifier) SET \(columns.map { "\($0.quotedDatabaseIdentifier) = ?" }.joined(separator: ", ")) WHERE id = ?",
                arguments: StatementArguments(columns.map { values[$0]! } + [id.databaseValue])
            )
        } else {
            let columns = Array(values.keys)
            try db.execute(
                sql: "INSERT INTO \(table.quotedDatabaseIdentifier) (\(columns.map(\.quotedDatabaseIdentifier).joined(separator: ", "))) VALUES (\(databaseQuestionMarks(count: columns.count)))",
                arguments: StatementArguments(columns.map { values[$0]! })
            )
        }
    }

    private func deleteRow(_ db: Database, _ table: String, _ id: String) throws {
        try db.execute(sql: "DELETE FROM \(table.quotedDatabaseIdentifier) WHERE id = ?", arguments: [id])
    }

    /// A local row takes the server's id; its children and queue entry follow.
    private func rekey(_ db: Database, _ table: String, from: String, to: String) throws {
        try db.execute(sql: "UPDATE \(table.quotedDatabaseIdentifier) SET id = ? WHERE id = ?", arguments: [to, from])
        try repoint(db, children: table, from: from, to: to)
        try rekeyPending(db, table, from: from, to: to)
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
