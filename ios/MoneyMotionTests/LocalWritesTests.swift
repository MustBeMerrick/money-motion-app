import Foundation
import GRDB
import Testing
@testable import MoneyMotion

/// Offline writes (mirroring app/actions.ts) and pulls that must not lose them.
@MainActor
struct LocalWritesTests {
    let store: LocalStore
    let model: AppModel

    init() throws {
        store = try .inMemory()
        try store.apply(firstPull(), from: "https://a")
        model = try AppModel(store: store)
    }

    private func draft(_ payee: String = "Landlord", cents: Int = 1_250, date: String = "2027-01-03", category: String? = nil) -> TransactionDraft {
        TransactionDraft(id: nil, type: "EXPENSE", date: date, amountCents: cents, accountId: "a1", toAccountId: nil,
                         payeeName: payee, category: category, memo: "", reimbursement: false)
    }

    /// GRDB's synchronous read, even from an async test
    private func read<T>(_ fetch: (Database) throws -> T) throws -> T {
        try store.db.read(fetch)
    }

    private func pending() throws -> [String] {
        try read { (db: Database) throws in
            try PendingChange.order(sql: "tableName, rowId").fetchAll(db).map { "\($0.op.rawValue) \($0.tableName)" }
        }
    }

    // MARK: - saveTransaction

    @Test func savingAnExpenseTicksTheBillItPays() async throws {
        try await model.save(draft())
        try read { (db: Database) throws in
            let tick = try #require(try BillOccurrence.filter(sql: "date = '2027-01-05'").fetchOne(db))
            #expect(tick.billId == "b1")
            #expect(tick.hit && !tick.paid)
        }
        // the row, its tick, and the payee's account (already a1: unchanged)
        #expect(try pending() == ["upsert BillOccurrence", "upsert Transaction"])
        #expect(model.pendingCount == 2)
        #expect(model.transactions.first?.payeeName == "Landlord")
    }

    @Test func payeesAreFoundOrCreatedAndLearnCategoryAndAccount() throws {
        try store.db.write { db in
            try account("a2").with { $0.name = "Visa"; $0.type = "CREDIT" }.insert(db)
        }
        var d = draft("  Landlord ", category: "UTILITIES_WATER")
        d.accountId = "a2"
        try store.saveTransaction(d, ticks: [])
        try store.saveTransaction(draft("Corner Café", category: "COFFEE"), ticks: [])
        try read { (db: Database) throws in
            let landlord = try #require(try Payee.fetchOne(db, key: "p1"))
            #expect(landlord.category == "UTILITIES_WATER")
            #expect(landlord.defaultAccountId == "a2")
            let cafe = try #require(try Payee.filter(sql: "name = 'Corner Café'").fetchOne(db))
            #expect(cafe.category == "COFFEE")
            #expect(cafe.defaultAccountId == "a1")
            #expect(try Payee.fetchCount(db) == 2)
        }
    }

    @Test func savedFieldsFollowTheWebsitesRules() throws {
        var transfer = draft()
        transfer.type = "TRANSFER"
        transfer.category = "RENT"
        transfer.reimbursement = true
        transfer.memo = "  "
        #expect(throws: WriteError.self) { try store.saveTransaction(transfer, ticks: []) } // no destination
        try store.db.write { db in try account("a2").insert(db) }
        transfer.toAccountId = "a2"
        let id = try store.saveTransaction(transfer, ticks: [])

        var income = draft()
        income.type = "INCOME"
        income.reimbursement = true
        income.memo = " bonus "
        let incomeId = try store.saveTransaction(income, ticks: [])

        try read { (db: Database) throws in
            let t = try #require(try LedgerTransaction.fetchOne(db, key: id))
            #expect(t.payeeId == nil && t.category == nil && t.memo == nil && !t.reimbursement)
            let i = try #require(try LedgerTransaction.fetchOne(db, key: incomeId))
            #expect(!i.reimbursement && i.memo == "bonus" && i.toAccountId == nil)
        }
        #expect(throws: WriteError.self) { try store.saveTransaction(draft(cents: 0), ticks: []) }
    }

    @Test func editingKeepsTheRowAndItsCreationTime() throws {
        var d = draft()
        d.id = "t1"
        d.amountCents = 4_200
        try store.saveTransaction(d, ticks: [], at: Date(timeIntervalSince1970: 1_800_000_000))
        try read { (db: Database) throws in
            let t = try #require(try LedgerTransaction.fetchOne(db, key: "t1"))
            #expect(t.amountCents == 4_200)
            #expect(t.createdAt == stamp)
            #expect(t.updatedAt == "2027-01-15T08:00:00.000Z")
            #expect(try LedgerTransaction.fetchCount(db) == 1)
        }
    }

    @Test func deletingQueuesATombstoneAndLeavesTicksAlone() async throws {
        await model.deleteTransaction("t1")
        try read { (db: Database) throws in
            #expect(try LedgerTransaction.fetchCount(db) == 0)
            #expect(try BillOccurrence.fetchOne(db, key: "o1")?.hit == true)
        }
        #expect(try pending() == ["delete Transaction"])
    }

    // MARK: - Ticks

    @Test func tickingByHandUpsertsByBillAndDate() async throws {
        await model.setBill("b1", dates: ["2026-12-05"], .paid, to: true) // existing row
        await model.setBill("b1", dates: ["2027-01-05"], .hit, to: false) // no row, nothing to clear
        await model.setBill("b1", dates: ["2027-02-05", "2027-03-05"], .hit, to: true)
        try read { (db: Database) throws in
            #expect(try BillOccurrence.fetchOne(db, key: "o1").map { $0.hit && $0.paid } == true)
            #expect(try BillOccurrence.fetchCount(db) == 3)
        }
        #expect(try pending() == ["upsert BillOccurrence", "upsert BillOccurrence", "upsert BillOccurrence"])
    }

    @Test func tickingSalaryCreatesTheMonthsPlanFromCarriedAmounts() throws {
        let carried = PlanAmounts(month: "2027-01", salaryMidCents: 300_000, salaryMidReceived: false,
                                  salaryEndCents: 310_000, salaryEndReceived: false, savingsCents: 50_000)
        try store.setSalaryReceived(.mid, to: true, carried: carried)
        try store.setSalaryReceived(.end, to: true, carried: carried)
        try store.setSalaryReceived(.mid, to: false, carried: carried)
        try read { (db: Database) throws in
            let plans = try MonthPlan.fetchAll(db)
            #expect(plans.count == 1)
            #expect(plans[0].salaryEndCents == 310_000 && plans[0].savingsCents == 50_000)
            #expect(!plans[0].salaryMidReceived && plans[0].salaryEndReceived)
        }
        #expect(try pending() == ["upsert MonthPlan"])
    }

    // MARK: - Pulls with pending edits

    @Test func ticksOnDifferentBoxesOnEachSideBothStay() throws {
        // Paid ticked here; Hit unticked on the website, before or after
        try store.setBillStatus(billId: "b1", dates: ["2026-12-05"], field: .paid, to: true, at: Date(timeIntervalSince1970: 1_800_000_000))
        var pull = emptyPull(cursor: "c2")
        pull.tables.occurrences = [BillOccurrence(id: "o1", billId: "b1", date: "2026-12-05", hit: false, paid: false, updatedAt: "2027-01-01T00:00:00.000Z")]
        for serverTime in ["2027-01-01T00:00:00.000Z", "2027-02-01T00:00:00.000Z"] {
            pull.tables.occurrences[0].updatedAt = serverTime
            try store.apply(pull, from: "https://a")
            let row = try #require(try read { try BillOccurrence.fetchOne($0, key: "o1") })
            #expect(!row.hit && row.paid)
            #expect(row.updatedAt > serverTime) // so the push beats the server's row
            #expect(try pending().count == 1)
        }
    }

    @Test func anAmountChangedOnBothSidesGoesToTheLaterEdit() throws {
        // t1 is $12.50; changed here to $42.00, on the website to $99.00
        var d = draft(cents: 4_200, date: "2026-12-19", category: "RENT")
        d.id = "t1"
        try store.saveTransaction(d, ticks: [], at: Date(timeIntervalSince1970: 1_800_000_000)) // 2027-01-15
        var server = transaction("t1", cents: 9_900, payee: "p1")
        server.memo = "from the website"

        // the website's edit came first: ours wins, theirs stays where we didn't touch
        server.updatedAt = "2027-01-01T00:00:00.000Z"
        var pull = emptyPull(cursor: "c2")
        pull.tables.transactions = [server]
        #expect(try store.apply(pull, from: "https://a").isEmpty)
        var row = try #require(try read { try LedgerTransaction.fetchOne($0, key: "t1") })
        #expect(row.amountCents == 4_200 && row.memo == "from the website")
        #expect(try pending() == ["upsert Transaction"])

        // a later website edit to another field leaves our amount alone
        server.memo = "edited again"
        server.updatedAt = "2027-01-20T00:00:00.000Z"
        pull.tables.transactions = [server]
        #expect(try store.apply(pull, from: "https://a").isEmpty)
        row = try #require(try read { try LedgerTransaction.fetchOne($0, key: "t1") })
        #expect(row.amountCents == 4_200 && row.memo == "edited again")

        // then the website changes the amount again, later than us: theirs wins, with a note
        server.amountCents = 7_700
        server.updatedAt = "2027-02-01T00:00:00.000Z"
        pull.tables.transactions = [server]
        let notices = try store.apply(pull, from: "https://a")
        row = try #require(try read { try LedgerTransaction.fetchOne($0, key: "t1") })
        #expect(row.amountCents == 7_700)
        #expect(notices.map(\.text) == ["Landlord, Dec 19 ($77.00): the website's newer edit replaced your amount ($42.00 → $77.00)."])
        #expect(try pending().isEmpty)
    }

    @Test func aPayeeRenamedOnTheWebsiteKeepsTheAccountLearnedHere() throws {
        try store.db.write { db in try account("a2").insert(db) }
        var d = draft()
        d.accountId = "a2"
        try store.saveTransaction(d, ticks: [], at: Date(timeIntervalSince1970: 1_800_000_000))
        var pull = emptyPull(cursor: "c2")
        pull.tables.payees = [Payee(id: "p1", name: "Landlord LLC", category: "RENT", defaultAccountId: "a1",
                                    createdAt: stamp, updatedAt: "2027-02-01T00:00:00.000Z")]
        try store.apply(pull, from: "https://a")
        let payee = try #require(try read { try Payee.fetchOne($0, key: "p1") })
        #expect(payee.name == "Landlord LLC" && payee.defaultAccountId == "a2")
        #expect(payee.updatedAt > "2027-02-01T00:00:00.000Z")
    }

    @Test func aSalaryTickMergesIntoTheWebsitesPlanForTheMonth() throws {
        let carried = PlanAmounts(month: "2027-01", salaryMidCents: 300_000, salaryMidReceived: false,
                                  salaryEndCents: 310_000, salaryEndReceived: false, savingsCents: 50_000)
        try store.setSalaryReceived(.mid, to: true, carried: carried)
        var pull = emptyPull(cursor: "c2")
        pull.tables.plans = [MonthPlan(id: "plan-web", month: "2027-01", salaryMidCents: 333_300, salaryMidReceived: false,
                                       salaryEndCents: 310_000, salaryEndReceived: false, savingsCents: 0, updatedAt: "2099-01-01T00:00:00.000Z")]
        try store.apply(pull, from: "https://a")
        let plans = try read { try MonthPlan.fetchAll($0) }
        #expect(plans.map(\.id) == ["plan-web"])
        #expect(plans[0].salaryMidCents == 333_300 && plans[0].savingsCents == 0) // the website's amounts
        #expect(plans[0].salaryMidReceived) // our tick
    }

    @Test func aTransactionDeletedHereComesBackIfEditedThereLater() throws {
        try store.deleteTransaction("t1", at: Date(timeIntervalSince1970: 1_800_000_000))
        var pull = emptyPull(cursor: "c2")
        pull.tables.transactions = [transaction("t1", cents: 1_250, payee: "p1")]
        pull.tables.transactions[0].updatedAt = "2027-02-01T00:00:00.000Z"
        let notices = try store.apply(pull, from: "https://a")
        #expect(try read { try LedgerTransaction.fetchCount($0) } == 1)
        #expect(notices.first?.text.hasSuffix("you deleted it, but it was edited on the website afterwards, so it's back.") == true)
        #expect(try pending().isEmpty)
    }

    @Test func repeatedEditsKeepTheFirstValueAsTheBase() throws {
        var d = draft(cents: 4_200, date: "2026-12-19", category: "RENT")
        d.id = "t1"
        try store.saveTransaction(d, ticks: [])
        d.amountCents = 5_000
        try store.saveTransaction(d, ticks: [])
        let entry = try #require(try read { try PendingChange.fetchOne($0) })
        #expect(entry.baseValues == ["amountCents": 1_250.databaseValue])
    }

    @Test func theSameChargeTickedOnBothSidesTakesTheServersId() throws {
        try store.setBillStatus(billId: "b1", dates: ["2027-01-05"], field: .hit, to: true, at: Date(timeIntervalSince1970: 1_800_000_000))
        var pull = emptyPull(cursor: "c2")
        pull.tables.occurrences = [BillOccurrence(id: "server", billId: "b1", date: "2027-01-05", hit: false, paid: true, updatedAt: "2027-01-01T00:00:00.000Z")]
        try store.apply(pull, from: "https://a")
        try read { (db: Database) throws in
            let rows = try BillOccurrence.filter(sql: "date = '2027-01-05'").fetchAll(db)
            #expect(rows.map(\.id) == ["server"])
            #expect(rows[0].hit && rows[0].paid) // our Hit, the website's Paid
            #expect(try PendingChange.fetchAll(db).map(\.rowId) == ["server"])
        }
    }

    @Test func aNewPayeeCreatedOnBothSidesKeepsItsTransactions() throws {
        let id = try store.saveTransaction(draft("Corner Café"), ticks: [])
        var pull = emptyPull(cursor: "c2")
        pull.tables.payees = [Payee(id: "p9", name: "Corner Café", category: "COFFEE", defaultAccountId: nil, createdAt: stamp, updatedAt: stamp)]
        try store.apply(pull, from: "https://a")
        try read { (db: Database) throws in
            #expect(try LedgerTransaction.fetchOne(db, key: id)?.payeeId == "p9")
            #expect(try Payee.filter(sql: "name = 'Corner Café'").fetchAll(db).map(\.id) == ["p9"])
        }
    }

    @Test func aRenamedPayeeFreesItsNameInTheSamePull() throws {
        var pull = emptyPull(cursor: "c2")
        pull.tables.payees = [
            Payee(id: "p2", name: "Landlord", category: nil, defaultAccountId: nil, createdAt: stamp, updatedAt: stamp),
            Payee(id: "p1", name: "Old Landlord", category: "RENT", defaultAccountId: "a1", createdAt: stamp, updatedAt: stamp),
        ]
        try store.apply(pull, from: "https://a")
        try read { (db: Database) throws in
            #expect(try Payee.order(sql: "id").fetchAll(db).map(\.name) == ["Old Landlord", "Landlord"])
            #expect(try LedgerTransaction.fetchOne(db, key: "t1")?.payeeId == "p1")
        }
    }

    @Test func aDeletionLosesToALaterLocalEdit() throws {
        var d = draft()
        d.id = "t1"
        try store.saveTransaction(d, ticks: [], at: Date(timeIntervalSince1970: 1_800_000_000))
        var pull = emptyPull(cursor: "c2")
        pull.deletions = [.init(tableName: "Transaction", rowId: "t1", deletedAt: "2027-01-01T00:00:00.000Z")]
        try store.apply(pull, from: "https://a")
        #expect(try read { try LedgerTransaction.fetchCount($0) } == 1)

        pull.deletions[0].deletedAt = "2027-02-01T00:00:00.000Z"
        let notices = try store.apply(pull, from: "https://a")
        #expect(notices.map(\.text) == ["Landlord, Jan 3 ($12.50): your edit was dropped, because it was deleted on the website afterwards."])
        #expect(try read { try LedgerTransaction.fetchCount($0) } == 0)
        #expect(try pending().isEmpty)
    }

    @Test func aTransactionOnADeletedAccountIsSetAsideNotWedged() throws {
        try store.db.write { db in try account("a2").insert(db) }
        var d = draft()
        d.accountId = "a2"
        try store.saveTransaction(d, ticks: [])
        var pull = emptyPull(cursor: "c2")
        pull.deletions = [.init(tableName: "Account", rowId: "a2")]
        let notices = try store.apply(pull, from: "https://a")
        try read { (db: Database) throws in
            #expect(try LedgerTransaction.fetchAll(db).map(\.id) == ["t1"])
            #expect(try Payee.fetchOne(db, key: "p1")?.defaultAccountId == nil) // learned a2, now gone
        }
        let stranded = try store.strandedLines()
        #expect(stranded.map(\.line.transaction.accountId) == ["a2"])
        #expect(stranded.first?.line.payeeName == "Landlord")
        #expect(notices.count == 1)
        #expect(try store.syncState()?.cursor == "c2")

        // given another account, it's a transaction again
        var fixed = draft()
        fixed.id = stranded[0].id
        try store.saveTransaction(fixed, ticks: [])
        #expect(try store.strandedLines().isEmpty)
        #expect(try read { try LedgerTransaction.fetchOne($0, key: fixed.id!) }?.accountId == "a1")
    }

    @Test func aFullPullKeepsNewerLocalWorkAndDeletes() throws {
        let later = Date(timeIntervalSince1970: 1_800_000_000)
        let added = try store.saveTransaction(draft("Corner Café"), ticks: [], at: later)
        try store.setBillStatus(billId: "b1", dates: ["2027-01-05"], field: .hit, to: true, at: later)
        try store.deleteTransaction("t1", at: later)

        var pull = firstPull()
        pull.cursor = "c9"
        pull.tables.occurrences.append(BillOccurrence(id: "server", billId: "b1", date: "2027-01-05", hit: false, paid: false, updatedAt: stamp))
        try store.apply(pull, from: "https://a")
        try read { (db: Database) throws in
            #expect(try LedgerTransaction.fetchAll(db).map(\.id) == [added])
            #expect(try BillOccurrence.fetchOne(db, key: "server")?.hit == true)
            #expect(try BillOccurrence.fetchCount(db) == 2)
        }
        #expect(try pending().count == 4) // the transaction, its new payee, the tick, the delete
    }

    @Test func aDifferentServerDropsUnsentChanges() throws {
        try store.saveTransaction(draft(), ticks: [])
        var pull = firstPull()
        pull.cursor = "c9"
        try store.apply(pull, from: "https://b")
        #expect(try pending().isEmpty)
        #expect(try read { try LedgerTransaction.fetchCount($0) } == 1)
    }
}

extension Account {
    func with(_ change: (inout Account) -> Void) -> Account {
        var copy = self
        change(&copy)
        return copy
    }
}
