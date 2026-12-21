import Foundation
import GRDB
import Testing
@testable import MoneyMotion

/// Pushing the queue and applying the server's reply (lib/sync.ts's PushResult).
struct LocalSyncTests {
    let store: LocalStore

    init() throws {
        store = try .inMemory()
        try store.apply(firstPull(), from: "https://a")
    }

    private func draft(_ payee: String, cents: Int, date: String = "2027-01-03") -> TransactionDraft {
        TransactionDraft(id: nil, type: "EXPENSE", date: date, amountCents: cents, accountId: "a1", toAccountId: nil,
                         payeeName: payee, category: "COFFEE", memo: "", reimbursement: false)
    }

    private func pending() throws -> [String] {
        try store.db.read { db in
            try PendingChange.order(sql: "tableName, rowId").fetchAll(db).map { "\($0.op.rawValue) \($0.tableName)" }
        }
    }

    private func reply(_ json: String) throws -> PushResponse {
        try JSONDecoder().decode(PushResponse.self, from: Data(json.utf8))
    }

    private let nothing = #"{"applied":0,"overrides":[],"remaps":[],"dropped":[]}"#

    @Test func everyQueuedChangeGoesHoweverFarApart() throws {
        // weeks apart, with the server's own rows in between
        let first = try store.saveTransaction(draft("Corner Café", cents: 450, date: "2026-11-02"), ticks: [],
                                              at: Date(timeIntervalSince1970: 1_790_000_000))
        var later = emptyPull(cursor: "c2")
        later.tables.transactions = (0..<50).map { transaction("s\($0)", cents: 100 + $0) }
        try store.apply(later, from: "https://a")
        let second = try store.saveTransaction(draft("Corner Café", cents: 525, date: "2026-12-19"), ticks: [])
        try store.deleteTransaction("t1")

        let batch = try store.pushBatch()
        // parents first: the new payee before the transactions that use it
        #expect(batch.changes.map(\.table) == ["Payee", "Transaction", "Transaction", "Transaction"])
        #expect(Set(batch.changes.map(\.id)).isSuperset(of: [first, second, "t1"]))
        #expect(batch.changes.first { $0.id == "t1" }?.data == nil)

        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(batch.changes)) as? [[String: Any]])
        let row = try #require(json.first { $0["id"] as? String == first }?["data"] as? [String: Any])
        #expect(row["amountCents"] as? Int == 450)
        #expect(row["reimbursement"] is Bool) // a JSON boolean, as zod wants, not 0/1
        #expect(json.first { $0["id"] as? String == first }?["op"] as? String == "upsert")

        try store.applyPushReply(try reply(nothing), sent: batch.sent)
        #expect(try pending().isEmpty)
        #expect(try store.pushBatch().changes.isEmpty) // nothing to send twice
    }

    @Test func anEditMadeWhileAPushIsOutGoesNextTime() throws {
        var d = draft("Corner Café", cents: 450)
        d.id = try store.saveTransaction(d, ticks: [], at: Date(timeIntervalSince1970: 1_800_000_000))
        let batch = try store.pushBatch()
        d.amountCents = 500
        try store.saveTransaction(d, ticks: [], at: Date(timeIntervalSince1970: 1_800_000_100))
        try store.applyPushReply(try reply(nothing), sent: batch.sent)
        #expect(try pending() == ["upsert Transaction"])
    }

    @Test func aNewerServerRowStandsWithANotice() throws {
        var d = draft("Landlord", cents: 4_200)
        d.id = "t1"
        try store.saveTransaction(d, ticks: [], at: Date(timeIntervalSince1970: 1_800_000_000))
        let batch = try store.pushBatch()
        let notices = try store.applyPushReply(try reply("""
        {"applied":1,"remaps":[],"dropped":[],"overrides":[{"table":"Transaction","row":{
          "id":"t1","type":"EXPENSE","date":"2026-12-19","amountCents":9900,"reimbursement":false,"accountId":"a1",
          "toAccountId":null,"payeeId":"p1","category":"RENT","memo":null,
          "createdAt":"2026-01-01T00:00:00.000Z","updatedAt":"2027-02-01T00:00:00.000Z"}}]}
        """), sent: batch.sent)
        #expect(try store.db.read { try LedgerTransaction.fetchOne($0, key: "t1") }?.amountCents == 9_900)
        #expect(notices.map(\.text) == ["Landlord, Dec 19 ($99.00): the website's newer edit replaced yours."])
        #expect(try pending().isEmpty)
    }

    @Test func aRemapAdoptsTheServersIdForTheSameCharge() throws {
        try store.setBillStatus(billId: "b1", dates: ["2027-01-05"], field: .hit, to: true)
        let batch = try store.pushBatch()
        let local = try #require(batch.changes.first?.id)
        try store.applyPushReply(try reply("""
        {"applied":1,"overrides":[],"dropped":[],"remaps":[{"table":"BillOccurrence","clientId":"\(local)","serverId":"o-server"}]}
        """), sent: batch.sent)
        let rows = try store.db.read { try BillOccurrence.filter(sql: "date = '2027-01-05'").fetchAll($0) }
        #expect(rows.map(\.id) == ["o-server"])
        #expect(try pending().isEmpty)
    }

    @Test func aDroppedTransactionIsSetAsideAndADroppedTickVanishes() throws {
        let id = try store.saveTransaction(draft("Landlord", cents: 4_200), ticks: [BillTick(billId: "b1", date: "2027-01-05", field: .hit)])
        let batch = try store.pushBatch()
        let tick = try #require(batch.changes.first { $0.table == "BillOccurrence" }?.id)
        let notices = try store.applyPushReply(try reply("""
        {"applied":0,"overrides":[],"remaps":[],"dropped":[
          {"table":"Transaction","id":"\(id)","reason":"missing parent"},
          {"table":"BillOccurrence","id":"\(tick)","reason":"missing parent"}]}
        """), sent: batch.sent)
        #expect(try store.strandedLines().map(\.id) == [id])
        #expect(try store.db.read { try BillOccurrence.fetchOne($0, key: tick) } == nil)
        #expect(notices.count == 1)
        #expect(try pending().isEmpty)
    }

    @Test func aRefusedChangeIsHeldBackAndTheRestStillGo() throws {
        let a = try store.saveTransaction(draft("Corner Café", cents: 450), ticks: [])
        try store.markRejected(table: "Transaction", id: a, reason: "category: Invalid option")
        let batch = try store.pushBatch()
        #expect(!batch.changes.contains { $0.id == a })
        #expect(batch.changes.map(\.table) == ["Payee"])
        let refused = try store.pendingSummaries().filter { $0.rejected != nil }
        #expect(refused.map(\.text) == ["Corner Café, Jan 3 ($4.50)"])

        // editing it again tries again
        var d = draft("Corner Café", cents: 475)
        d.id = a
        try store.saveTransaction(d, ticks: [])
        #expect(try store.pushBatch().changes.contains { $0.id == a })
    }

    @Test func pushRepliesDecodeLikeTheServerSendsThem() throws {
        let r = try reply("""
        {"applied":2,"overrides":[{"table":"SomeFutureTable","row":{"id":"x"}}],"remaps":[],"dropped":[]}
        """)
        #expect(r.applied == 2)
        #expect(r.overrides.first?.row == nil) // a table this version doesn't know is skipped
    }

    @Test func behindCountsOnlyWhatAPullWouldChange() throws {
        var pull = emptyPull(cursor: "c2")
        pull.tables.transactions = [
            transaction("t1", cents: 1_250, payee: "p1"), // the same as here
            transaction("t-new", cents: 300),
        ]
        var edited = transaction("t1", cents: 1_300, payee: "p1")
        edited.updatedAt = "2099-01-01T00:00:00.000Z"
        pull.deletions = [.init(tableName: "Bill", rowId: "b1", deletedAt: nil), .init(tableName: "Bill", rowId: "gone", deletedAt: nil)]
        #expect(try store.behindCount(pull) == 2)
        pull.tables.transactions[0] = edited
        #expect(try store.behindCount(pull) == 3)
    }

    @Test func aClockMoreThanTwoMinutesOffIsFlagged() throws {
        let server = try #require(Stamp.date("2027-01-15T12:00:05.000Z")) // cursor + 5 s
        let cursor = "2027-01-15T12:00:00.000Z"
        #expect(ClockCheck.notice(cursor: cursor, sentAt: server.addingTimeInterval(-1), receivedAt: server.addingTimeInterval(1)) == nil)
        #expect(ClockCheck.notice(cursor: cursor, sentAt: server.addingTimeInterval(60), receivedAt: server.addingTimeInterval(62)) == nil)
        let ahead = ClockCheck.notice(cursor: cursor, sentAt: server.addingTimeInterval(600), receivedAt: server.addingTimeInterval(602))
        #expect(ahead?.text.hasPrefix("This phone's clock is 10 minutes ahead of the server's.") == true)
        let behind = ClockCheck.notice(cursor: cursor, sentAt: server.addingTimeInterval(-300), receivedAt: server.addingTimeInterval(-298))
        #expect(behind?.text.contains("5 minutes behind") == true)
    }
}
