import Foundation

// What core.js returns. Field names match lib/core exactly.

struct MonthSnapshot: Decodable, Sendable, Equatable {
    var month: String
    var daysInMonth: Int
    var daysLeft: Int
    var ccNetCents: Int
    var extraOutstandingCents: Int
    var pendingReimburseCents: Int
    var recurringOutOfPocketRemainingCents: Int
    var piggyNetCents: Int
    var plannedIncomeCents: Int
    var plannedExpensesCents: Int
    var plannedNetCents: Int
    var dailyBudgetCents: Int
    /// nil on the last day of the month
    var tomorrowBudgetCents: Int?
}

struct PlanAmounts: Decodable, Sendable, Equatable {
    var month: String
    var salaryMidCents: Int
    var salaryMidReceived: Bool
    var salaryEndCents: Int
    var salaryEndReceived: Bool
    var savingsCents: Int
}

struct CheckingBeforePayday: Decodable, Sendable, Equatable {
    struct Charge: Decodable, Sendable, Equatable {
        var billId: String
        var name: String
        var date: String
        var amountCents: Int
    }
    var payday: String
    var balanceCents: Int
    var billsCents: Int
    var remainingCents: Int
    var charges: [Charge]
}

struct DashboardResult: Decodable, Sendable {
    struct Balance: Decodable, Sendable {
        var id: String
        var balanceCents: Int
    }
    var today: String
    var month: String
    var snapshot: MonthSnapshot
    var balances: [Balance]
    /// false: amounts carried over from the last month that has a plan
    var planExists: Bool
    var plan: PlanAmounts
    /// nil when there is no active Checking account with a color
    var checking: CheckingBeforePayday?
}

struct BillMonth: Decodable, Sendable {
    struct Charge: Decodable, Sendable, Equatable {
        var date: String
        var hit: Bool
        var paid: Bool
    }
    var id: String
    /// one per charge this month, in date order; empty when not due at all
    var occurrences: [Charge]
    var hit: Bool
    var paid: Bool
    var costCents: Int
    var outOfPocketCents: Int
}

struct BucketStatus: Decodable, Sendable {
    var id: String
    var valueCents: Int
    var complete: Bool
    /// nil = never completes
    var daysLeft: Int?
    var completionDate: String?
    var progress: Double?
    var remainingCents: Int?
}

struct PayDates: Decodable, Sendable, Equatable {
    var mid: String
    var end: String
}

/// core.js `categories`: the fixed category list, in picker order.
struct Categories: Decodable, Sendable {
    struct Node: Decodable, Sendable {
        var key: String
        var children: [String]
    }

    struct Info: Decodable, Sendable {
        var key: String
        /// "Internet"
        var label: String
        /// "Utilities: Internet"
        var fullLabel: String
        var emoji: String
        var colors: [String]
    }

    /// expenses and reimbursements
    var expense: [Node]
    var income: [Node]
    var info: [Info]

    /// keyed by category key
    var byKey: [String: Info] { Dictionary(info.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a }) }

    /// Parents, each followed by its children (flattenCategoryKeys).
    func keys(income isIncome: Bool) -> [String] {
        (isIncome ? income : expense).flatMap { [$0.key] + $0.children }
    }
}
