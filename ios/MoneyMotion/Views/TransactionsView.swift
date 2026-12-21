import SwiftUI

/// Every transaction, newest first, by day. Tap to edit, swipe to delete.
struct TransactionsView: View {
    @Environment(AppModel.self) private var model
    @State private var target: TransactionTarget?
    @State private var search = ""

    private struct Day: Identifiable {
        var date: String
        var lines: [TransactionLine]
        var id: String { date }
    }

    var body: some View {
        let days = days
        NavigationStack {
            List {
                ForEach(days) { day in
                    Section(LocalDate.dayHeader(day.date, today: model.dashboard?.today ?? LocalDate.today())) {
                        ForEach(day.lines) { line in
                            Button { target = TransactionTarget(line: line) } label: {
                                TransactionRow(line: line, categories: model.categories)
                            }
                            .swipeActions {
                                Button("Delete", systemImage: "trash", role: .destructive) {
                                    Task { await model.deleteTransaction(line.id) }
                                }
                                // the app-wide lime tint would paint it green
                                .tint(.red)
                            }
                        }
                    }
                    .listRowBackground(Theme.surface)
                }
            }
            .overlay {
                if model.transactions.isEmpty {
                    ContentUnavailableView("No transactions", systemImage: "list.bullet.rectangle")
                } else if days.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .searchable(text: $search, prompt: "Payee, memo or amount")
            .navigationTitle("Transactions")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Add Transaction", systemImage: "plus") { target = TransactionTarget() }
                }
            }
            .transactionSheet($target)
        }
    }

    private var days: [Day] {
        let lines = search.isEmpty ? model.transactions : model.transactions.filter(matches)
        var out: [Day] = []
        for line in lines {
            if out.last?.date == line.transaction.date { out[out.count - 1].lines.append(line) }
            else { out.append(Day(date: line.transaction.date, lines: [line])) }
        }
        return out
    }

    private func matches(_ line: TransactionLine) -> Bool {
        let t = line.transaction
        return [line.payeeName, t.memo, line.accountName, dollars(t.amountCents)]
            .compactMap { $0 }
            .contains { $0.localizedStandardContains(search) }
    }
}

private struct TransactionRow: View {
    var line: TransactionLine
    var categories: Categories?

    var body: some View {
        let t = line.transaction
        let info = t.category.flatMap { categories?.byKey[$0] }
        HStack(spacing: 12) {
            Text(t.type == "TRANSFER" ? "🔁" : info?.emoji ?? "🏷️")
                .font(.title3)
                .frame(width: 36, height: 36)
                .background(Theme.surface2, in: .circle)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(Theme.ink).lineLimit(1)
                Text(subtitle(info)).font(.caption).foregroundStyle(Theme.ink3).lineLimit(1)
                if let memo = t.memo {
                    Text(memo).font(.caption).foregroundStyle(Theme.ink2).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Money(signedCents, tone: tone).fixedSize()
        }
        .accessibilityElement(children: .combine)
    }

    private var title: String {
        switch line.transaction.type {
        case "TRANSFER": "Transfer"
        default: line.payeeName ?? "No payee"
        }
    }

    private func subtitle(_ info: Categories.Info?) -> String {
        let t = line.transaction
        if t.type == "TRANSFER" { return "\(line.accountName) → \(line.toAccountName ?? "?")" }
        let kind = t.reimbursement ? "Reimbursement" : info?.fullLabel
        return [kind, line.accountName].compactMap { $0 }.joined(separator: " · ")
    }

    /// money out negative, money in (income, a reimbursement) positive
    private var signedCents: Int {
        let t = line.transaction
        return t.type == "INCOME" || t.reimbursement || t.type == "TRANSFER" ? t.amountCents : -t.amountCents
    }

    private var tone: Money.Tone {
        let t = line.transaction
        if t.type == "TRANSFER" { return .plain }
        return t.type == "INCOME" ? .positive : t.reimbursement ? .positive : .negative
    }
}
