import Foundation
import GRDB

// The phone's copy of the server's tables: same names and fields as
// prisma/schema.prisma, so a row decodes straight from a sync pull, stores in
// SQLite, and encodes straight into core.js. Dates of events are "YYYY-MM-DD";
// createdAt/updatedAt stay the server's ISO strings, which sort as text.

protocol SyncedRecord: Codable, FetchableRecord, PersistableRecord, Identifiable, Sendable {
    var id: String { get }
    var updatedAt: String { get }
}

struct Account: SyncedRecord {
    static let databaseTableName = "Account"

    var id: String
    var name: String
    var type: String
    var startingBalanceCents: Int
    var color: String?
    var color2: String?
    var sortOrder: Int
    var active: Bool
    var createdAt: String
    var updatedAt: String
}

struct Payee: SyncedRecord {
    static let databaseTableName = "Payee"

    var id: String
    var name: String
    var category: String?
    var defaultAccountId: String?
    var createdAt: String
    var updatedAt: String
}

struct Bill: SyncedRecord {
    static let databaseTableName = "Bill"

    var id: String
    var name: String
    var amountCents: Int
    var shared: Bool
    var reimburseCents: Int
    var frequency: String
    var dueDay: Int
    var dueMonth: Int?
    var dueWeekday: Int?
    var color: String?
    var active: Bool
    var createdAt: String
    var updatedAt: String
}

struct BillMatchRule: SyncedRecord {
    static let databaseTableName = "BillMatchRule"

    var id: String
    var billId: String
    var payee: String?
    var category: String?
    var amountCents: Int?
    var matchAll: Bool
    var sortOrder: Int
    var updatedAt: String
}

struct BillOccurrence: SyncedRecord {
    static let databaseTableName = "BillOccurrence"

    var id: String
    var billId: String
    var date: String
    var hit: Bool
    var paid: Bool
    var updatedAt: String
}

/// "Transaction" on the server; renamed here because SwiftUI has one too.
struct LedgerTransaction: SyncedRecord {
    static let databaseTableName = "Transaction"

    var id: String
    var type: String
    var date: String
    var amountCents: Int
    var reimbursement: Bool
    var accountId: String
    var toAccountId: String?
    var payeeId: String?
    var category: String?
    var memo: String?
    var createdAt: String
    var updatedAt: String
}

struct ExtraIncome: SyncedRecord {
    static let databaseTableName = "ExtraIncome"

    var id: String
    var source: String
    var expectedCents: Int
    var receivedCents: Int
    var sortOrder: Int
    var createdAt: String
    var updatedAt: String
}

struct PiggyBucket: SyncedRecord {
    static let databaseTableName = "PiggyBucket"

    var id: String
    var name: String
    var kind: String
    var startedOn: String?
    var startDate: String
    var principalCents: Int
    var ratePerDayCents: Int
    var targetCents: Int?
    var totalCents: Int?
    var archived: Bool
    var createdAt: String
    var updatedAt: String
}

struct MonthPlan: SyncedRecord {
    static let databaseTableName = "MonthPlan"

    var id: String
    var month: String
    var salaryMidCents: Int
    var salaryMidReceived: Bool
    var salaryEndCents: Int
    var salaryEndReceived: Bool
    var savingsCents: Int
    var updatedAt: String
}

/// Where this copy came from and how far it has been synced. One row.
struct SyncState: Codable, FetchableRecord, PersistableRecord, Sendable, Equatable {
    static let databaseTableName = "sync_state"

    var id = 1
    var server: String
    /// sent as `since` on the next pull; always the server's clock, never ours
    var cursor: String
    var pulledAt: Date
}
