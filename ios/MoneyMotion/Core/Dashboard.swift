import Foundation

/// Everything the dashboard shows: local rows joined with core.js's numbers.
struct Dashboard: Sendable {
    struct AccountLine: Identifiable, Sendable {
        var account: Account
        var balanceCents: Int
        var id: String { account.id }
    }

    struct BillLine: Identifiable, Sendable {
        var bill: Bill
        var month: BillMonth
        var id: String { bill.id }
    }

    struct BucketLine: Identifiable, Sendable {
        var bucket: PiggyBucket
        var status: BucketStatus
        var id: String { bucket.id }
    }

    var today: String
    var month: String
    var snapshot: MonthSnapshot
    var plan: PlanAmounts
    var payDates: PayDates
    var checking: CheckingBeforePayday?
    /// cash, checking, savings
    var assets: [AccountLine]
    var cards: [AccountLine]
    var extras: [ExtraIncome]
    var sharedBills: [BillLine]
    var soloBills: [BillLine]
    var buckets: [BucketLine]

    static func load(from store: LocalStore, core: BudgetCore, today: String) async throws -> Dashboard {
        struct DashboardInput: Encodable, Sendable {
            var today: String
            var accounts: [Account]
            var transactions: [LedgerTransaction]
            var plans: [MonthPlan]
            var bills: [Bill]
            var occurrences: [BillOccurrence]
            var extras: [ExtraIncome]
            var buckets: [PiggyBucket]
        }
        struct BillsInput: Encodable, Sendable {
            var month: String
            var bills: [Bill]
            var occurrences: [BillOccurrence]
        }
        struct BucketsInput: Encodable, Sendable {
            var date: String
            var buckets: [PiggyBucket]
        }

        let t = try store.dashboardTables()
        let result: DashboardResult = try await core.call("dashboard", DashboardInput(
            today: today, accounts: t.accounts, transactions: t.transactions, plans: t.plans,
            bills: t.bills, occurrences: t.occurrences, extras: t.extras, buckets: t.buckets
        ))
        let billMonths: [BillMonth] = try await core.call(
            "billsInMonth", BillsInput(month: result.month, bills: t.bills, occurrences: t.occurrences)
        )
        let bucketStatuses: [BucketStatus] = try await core.call("buckets", BucketsInput(date: today, buckets: t.buckets))
        let payDates: PayDates = try await core.call("payDates", ["month": result.month])

        let balances = Dictionary(uniqueKeysWithValues: result.balances.map { ($0.id, $0.balanceCents) })
        let accounts = t.accounts.filter(\.active).map { AccountLine(account: $0, balanceCents: balances[$0.id] ?? 0) }
        let billsById = Dictionary(uniqueKeysWithValues: t.bills.map { ($0.id, $0) })
        // not due this month = not part of this month's picture; the rest go by
        // first charge date, since dueDay means nothing for a weekly bill
        let bills = billMonths
            .filter { !$0.occurrences.isEmpty }
            .compactMap { m in billsById[m.id].map { BillLine(bill: $0, month: m) } }
            .sorted { $0.month.occurrences[0].date < $1.month.occurrences[0].date }
        let statuses = Dictionary(uniqueKeysWithValues: bucketStatuses.map { ($0.id, $0) })

        return Dashboard(
            today: today,
            month: result.month,
            snapshot: result.snapshot,
            plan: result.plan,
            payDates: payDates,
            checking: result.checking,
            assets: accounts.filter { $0.account.type != "CREDIT" },
            cards: accounts.filter { $0.account.type == "CREDIT" },
            extras: t.extras,
            sharedBills: bills.filter(\.bill.shared),
            soloBills: bills.filter { !$0.bill.shared },
            buckets: t.buckets.compactMap { b in statuses[b.id].map { BucketLine(bucket: b, status: $0) } }
        )
    }
}
