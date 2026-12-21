import Foundation
import GRDB
import Testing
@testable import MoneyMotion

struct LocalStoreTests {
    let store: LocalStore

    init() throws {
        store = try .inMemory()
        try store.apply(firstPull(), from: "https://a")
    }

    @Test func firstPullFillsTheDatabaseAndTheDashboard() async throws {
        let state = try #require(try store.syncState())
        #expect(state.server == "https://a")
        #expect(state.cursor == "c1")

        let d = try await Dashboard.load(from: store, core: BudgetCore(), today: "2026-12-20")
        #expect(d.assets.map(\.balanceCents) == [98_750]) // 1,000.00 - 12.50
        #expect(d.checking?.payday == "2026-12-31")
        #expect(d.soloBills.map(\.bill.name) == ["Rent"])
        #expect(d.soloBills[0].month.hit)
    }

    @Test func laterPullUpdatesRowsAndCascadesDeletions() throws {
        var pull = emptyPull(cursor: "c2")
        pull.tables.transactions = [transaction("t1", cents: 9_900, payee: "p1")]
        pull.deletions = [
            .init(tableName: "Bill", rowId: "b1"), // takes its tick and rule along
            .init(tableName: "Payee", rowId: "p1"), // clears it from transactions...
            .init(tableName: "SomethingNew", rowId: "x"), // a table this version doesn't know
        ]
        pull.tables.transactions[0].payeeId = nil // ...as the server's own row shows
        try store.apply(pull, from: "https://a")

        try store.db.read { (db: Database) throws in
            #expect(try LedgerTransaction.fetchOne(db)?.amountCents == 9_900)
            #expect(try LedgerTransaction.fetchOne(db)?.payeeId == nil)
            #expect(try Bill.fetchCount(db) == 0)
            #expect(try BillOccurrence.fetchCount(db) == 0)
            #expect(try BillMatchRule.fetchCount(db) == 0)
            #expect(try Account.fetchCount(db) == 1)
        }
        #expect(try store.syncState()?.cursor == "c2")
    }

    @Test func payeeDeletionClearsTransactionsTheServerDidNotResend() throws {
        var pull = emptyPull(cursor: "c2")
        pull.deletions = [.init(tableName: "Payee", rowId: "p1")]
        try store.apply(pull, from: "https://a")
        try store.db.read { (db: Database) throws in #expect(try LedgerTransaction.fetchOne(db)?.payeeId == nil) }
    }

    @Test func fullPullReplacesEverything() throws {
        var pull = emptyPull(cursor: "c9")
        pull.full = true
        pull.tables.accounts = [account("other")]
        try store.apply(pull, from: "https://b")
        try store.db.read { (db: Database) throws in
            #expect(try Account.fetchAll(db).map(\.id) == ["other"])
            #expect(try LedgerTransaction.fetchCount(db) == 0)
        }
        #expect(try store.syncState()?.server == "https://b")
    }

    @Test func aPullThatDoesNotFitChangesNothing() throws {
        var pull = emptyPull(cursor: "c2")
        pull.tables.transactions = [transaction("t2", cents: 100, account: "missing")]
        pull.deletions = [.init(tableName: "Bill", rowId: "b1")]
        #expect(throws: (any Error).self) { try store.apply(pull, from: "https://a") }
        #expect(try store.syncState()?.cursor == "c1")
        try store.db.read { (db: Database) throws in
            #expect(try LedgerTransaction.fetchCount(db) == 1)
            #expect(try Bill.fetchCount(db) == 1)
        }
    }

    /// The local tables and cascades must match lib/core/sync.ts.
    @Test func schemaMatchesTheServersSyncRules() async throws {
        struct Rules: Decodable, Sendable {
            struct Key: Decodable, Sendable { var field: String; var table: String; var required: Bool }
            struct Cascade: Decodable, Sendable { var table: String; var field: String; var action: String }
            var tables: [String]
            var foreignKeys: [String: [Key]]
            var naturalKeys: [String: [String]]
            var cascades: [String: [Cascade]]
        }
        let rules: Rules = try await BudgetCore().call("syncRules", [String: String]())
        #expect(rules.tables == LocalStore.tables.map { $0.databaseTableName })
        #expect(rules.naturalKeys == LocalStore.naturalKeys)
        for (table, keys) in rules.foreignKeys {
            let mine = (LocalStore.foreignKeys[table] ?? []).map { "\($0.field)>\($0.parent):\($0.required)" }
            #expect(Set(mine) == Set(keys.map { "\($0.field)>\($0.table):\($0.required)" }), "\(table)")
        }
        try await store.db.read { db in
            for (table, keys) in rules.foreignKeys {
                let local = try db.foreignKeys(on: table).map { "\($0.mapping[0].origin)>\($0.destinationTable)" }
                #expect(Set(local) == Set(keys.map { "\($0.field)>\($0.table)" }))
            }
            for (parent, cascades) in rules.cascades {
                for c in cascades {
                    let rows = try Row.fetchAll(db, sql: "PRAGMA foreign_key_list(\(c.table.quotedDatabaseIdentifier))")
                    let onDelete: String? = rows.first { $0["table"] == parent && $0["from"] == c.field }?["on_delete"]
                    #expect(onDelete == (c.action == "delete" ? "CASCADE" : "SET NULL"))
                }
            }
        }
    }
}

func account(_ id: String) -> Account {
    Account(id: id, name: "Checking", type: "CHECKING", startingBalanceCents: 100_000, color: "#112233", color2: nil,
            sortOrder: 0, active: true, createdAt: stamp, updatedAt: stamp)
}

func transaction(_ id: String, cents: Int, payee: String? = nil, account: String = "a1") -> LedgerTransaction {
    LedgerTransaction(id: id, type: "EXPENSE", date: "2026-12-19", amountCents: cents, reimbursement: false, accountId: account,
                      toAccountId: nil, payeeId: payee, category: "RENT", memo: nil, createdAt: stamp, updatedAt: stamp)
}

func emptyPull(cursor: String) -> PullResponse {
    PullResponse(
        cursor: cursor, full: false,
        tables: .init(accounts: [], payees: [], bills: [], rules: [], occurrences: [], transactions: [], extras: [], buckets: [], plans: []),
        deletions: []
    )
}

func firstPull() -> PullResponse {
    var pull = emptyPull(cursor: "c1")
    pull.full = true
    pull.tables.accounts = [account("a1")]
    pull.tables.payees = [Payee(id: "p1", name: "Landlord", category: "RENT", defaultAccountId: "a1", createdAt: stamp, updatedAt: stamp)]
    pull.tables.bills = [Bill(id: "b1", name: "Rent", amountCents: 1_250, shared: false, reimburseCents: 0, frequency: "MONTHLY", dueDay: 5,
                              dueMonth: nil, dueWeekday: nil, color: "#112233", active: true, createdAt: stamp, updatedAt: stamp)]
    pull.tables.rules = [BillMatchRule(id: "r1", billId: "b1", payee: "Landlord", category: nil, amountCents: nil, matchAll: true, sortOrder: 0, updatedAt: stamp)]
    pull.tables.occurrences = [BillOccurrence(id: "o1", billId: "b1", date: "2026-12-05", hit: true, paid: false, updatedAt: stamp)]
    pull.tables.transactions = [transaction("t1", cents: 1_250, payee: "p1")]
    return pull
}
