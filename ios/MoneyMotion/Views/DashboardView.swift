import SwiftUI

struct DashboardView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            ScrollView {
                if let d = model.dashboard {
                    VStack(spacing: 12) {
                        Header(month: d.month)
                        if let problem = model.problem { ProblemBanner(text: problem) }
                        BudgetCards(d: d)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12, alignment: .top)], spacing: 12) {
                            IncomeCard(d: d)
                            ExpensesCard(d: d)
                            ExtraIncomeCard(extras: d.extras)
                            BillsCard(title: "Shared Recurring Bills", icon: "person.2", lines: d.sharedBills, showsPaid: true)
                            BillsCard(title: "Non-Shared Recurring", icon: "person", lines: d.soloBills, showsPaid: false)
                        }
                        BucketsCard(d: d)
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 20)
                } else if let problem = model.problem {
                    ProblemBanner(text: problem).padding()
                }
            }
            .background(Theme.bg)
            .refreshable { await model.sync() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Sync", systemImage: "arrow.trianglehead.2.clockwise") { Task { await model.sync() } }
                        .disabled(model.isSyncing || model.needsSignIn)
                }
            }
        }
    }
}

private struct Header: View {
    var month: String

    var body: some View {
        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(greeting), Marc! 👋").font(.title2.bold()).lineLimit(1).minimumScaleFactor(0.7)
                Text("Here's your financial overview").font(.subheadline).foregroundStyle(Theme.ink2)
            }
            Spacer()
            MonthTile(month: month)
        }
    }

    private var greeting: String {
        switch Calendar.current.component(.hour, from: .now) {
        case ..<12: "Good morning"
        case ..<18: "Good afternoon"
        default: "Good evening"
        }
    }
}

private struct ProblemBanner: View {
    var text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.footnote)
            .foregroundStyle(Theme.neg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Theme.neg.opacity(0.12), in: .rect(cornerRadius: 12))
    }
}

private struct BudgetCards: View {
    var d: Dashboard

    var body: some View {
        let s = d.snapshot
        HStack(spacing: 12) {
            Card(title: "Daily Budget") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) { today(s); tomorrow(s) }
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    HStack(spacing: 4) {
                        Money(s.plannedNetCents, tone: .plain)
                        Text("left").foregroundStyle(Theme.ink2)
                    }
                    .font(.caption)
                }
            }
            Card(title: "Days Left") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(s.daysLeft)").font(.title2.bold()).monospacedDigit()
                        Text("of \(s.daysInMonth) days").font(.caption).foregroundStyle(Theme.ink3)
                    }
                    ProgressBar(fraction: Double(s.daysInMonth - s.daysLeft) / Double(s.daysInMonth))
                }
                .accessibilityElement(children: .combine)
            }
        }
        .fixedSize(horizontal: false, vertical: true)

        if let c = d.checking {
            Card(title: "Left in Checking", icon: "wallet.bifold") {
                HStack(alignment: .top, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(dollars(c.remainingCents)).font(.title2.bold()).monospacedDigit()
                        HStack(spacing: 4) {
                            Text("Checking:").foregroundStyle(Theme.ink2)
                            Money(c.balanceCents, tone: .plain)
                        }
                        .font(.caption)
                    }
                    Theme.line.frame(width: 1)
                    VStack(spacing: 3) {
                        Text("BEFORE \(LocalDate.short(c.payday).uppercased())")
                            .font(.caption2.weight(.semibold)).kerning(1)
                            .foregroundStyle(Theme.ink3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if c.charges.isEmpty { AmountRow("None", 0, tone: .muted) }
                        ForEach(Array(c.charges.enumerated()), id: \.offset) { _, charge in
                            AmountRow(charge.name, charge.amountCents, tone: .plain)
                        }
                        Line()
                        AmountRow("Total", c.billsCents, tone: .plain)
                    }
                }
            }
        }
    }

    private func today(_ s: MonthSnapshot) -> some View {
        Text(dollars(s.dailyBudgetCents)).font(.title2.bold()).monospacedDigit().foregroundStyle(Theme.accent)
            .accessibilityLabel("Today \(dollars(s.dailyBudgetCents))")
    }

    @ViewBuilder private func tomorrow(_ s: MonthSnapshot) -> some View {
        if let cents = s.tomorrowBudgetCents {
            Text(dollars(cents)).font(.caption.weight(.semibold)).monospacedDigit().foregroundStyle(Theme.ink3)
                .accessibilityLabel("Tomorrow \(dollars(cents))")
        }
    }
}

private struct IncomeCard: View {
    var d: Dashboard

    var body: some View {
        Card(title: "Income") {
            VStack(spacing: 6) {
                ForEach(d.assets) { AmountRow($0.account.name, $0.balanceCents) }
                Line()
                salary(d.payDates.mid, d.plan.salaryMidCents, received: d.plan.salaryMidReceived)
                salary(d.payDates.end, d.plan.salaryEndCents, received: d.plan.salaryEndReceived)
                AmountRow("Extra Income", d.snapshot.extraOutstandingCents, tone: .plain)
                AmountRow("Reimbursements", d.snapshot.pendingReimburseCents, tone: .plain)
                Line()
                AmountRow("Total Income", d.snapshot.plannedIncomeCents, tone: .positive)
            }
        }
    }

    private func salary(_ date: String, _ cents: Int, received: Bool) -> some View {
        AmountRow(cents: cents, tone: received ? .muted : .plain) {
            HStack(spacing: 6) {
                Text("Salary (\(LocalDate.short(date)))")
                Check(isOn: received, label: received ? "received" : "not received")
            }
        }
    }
}

private struct ExpensesCard: View {
    var d: Dashboard

    var body: some View {
        Card(title: "Expenses") {
            VStack(spacing: 6) {
                ForEach(d.cards) { line in
                    AmountRow(cents: line.balanceCents) { AccountName(account: line.account) }
                }
                Line()
                AmountRow("Total Credit Cards", d.snapshot.ccNetCents)
                AmountRow("Recurring", -d.snapshot.recurringOutOfPocketRemainingCents, tone: .negative)
                AmountRow("Savings", -d.plan.savingsCents, tone: .negative)
                Line()
                AmountRow("Total Expenses", d.snapshot.plannedExpensesCents)
            }
        }
    }
}

/// Credit cards wear their account color behind the name.
private struct AccountName: View {
    var account: Account

    var body: some View {
        if let first = account.color.flatMap({ Color(hex: $0) }) {
            let second = account.color2.flatMap { Color(hex: $0) } ?? first
            Text(account.name)
                .fontWeight(.medium)
                .foregroundStyle(second.readableInk)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(LinearGradient(colors: [first, second], startPoint: .leading, endPoint: .trailing), in: .rect(cornerRadius: 5))
        } else {
            Text(account.name)
        }
    }
}

private struct ExtraIncomeCard: View {
    var extras: [ExtraIncome]

    var body: some View {
        Card(title: "Extra Income", icon: "dollarsign.circle") {
            VStack(spacing: 6) {
                if extras.isEmpty { Text("None").font(.subheadline).foregroundStyle(Theme.ink3) }
                ForEach(extras) { e in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(e.source).lineLimit(1).foregroundStyle(Theme.ink2)
                        Spacer(minLength: 8)
                        if e.receivedCents > 0 {
                            Money(e.receivedCents)
                            Text("of").foregroundStyle(Theme.ink3)
                        }
                        Money(e.expectedCents, tone: .plain)
                    }
                    .font(.subheadline)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

private struct BillsCard: View {
    var title: String
    var icon: String
    var lines: [Dashboard.BillLine]
    var showsPaid: Bool

    var body: some View {
        Card(title: title, icon: icon) {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Bill").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Amount").gridColumnAlignment(.trailing)
                    Text("Hit").gridColumnAlignment(.center)
                    if showsPaid { Text("Paid").gridColumnAlignment(.center) }
                    Text("Due").gridColumnAlignment(.trailing)
                }
                .font(.caption2).foregroundStyle(Theme.ink3)
                ForEach(lines) { line in
                    GridRow {
                        Text(line.bill.name).fontWeight(.medium).lineLimit(1)
                        Money(line.month.costCents, tone: .plain)
                        status(line.month.occurrences.map(\.hit), "hit")
                        if showsPaid { status(line.month.occurrences.map(\.paid), "paid") }
                        Text(due(line)).font(.caption).foregroundStyle(Theme.ink3)
                    }
                }
                GridRow {
                    Text("Total").fontWeight(.semibold)
                    Money(lines.reduce(0) { $0 + $1.month.costCents }, tone: .plain)
                }
            }
            .font(.subheadline)
        }
    }

    /// One charge is a checkmark; a weekly bill counts how many have landed.
    @ViewBuilder private func status(_ ticks: [Bool], _ word: String) -> some View {
        if ticks.count == 1 {
            Check(isOn: ticks[0], label: ticks[0] ? word : "not \(word)")
        } else {
            let done = ticks.count(where: { $0 })
            Text("\(done)/\(ticks.count)")
                .font(.caption.weight(.semibold)).monospacedDigit()
                .foregroundStyle(done == ticks.count ? Theme.lime : Theme.ink3)
                .accessibilityLabel("\(done) of \(ticks.count) \(word)")
        }
    }

    private func due(_ line: Dashboard.BillLine) -> String {
        guard line.bill.frequency == "WEEKLY" else { return LocalDate.short(line.month.occurrences[0].date) }
        let days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        return line.bill.dueWeekday.map { days[$0] } ?? "—"
    }
}

private struct Check: View {
    var isOn: Bool
    var label: String

    var body: some View {
        Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(isOn ? Theme.lime : Theme.ink3.opacity(0.6))
            .accessibilityLabel(label)
    }
}

private struct BucketsCard: View {
    var d: Dashboard

    var body: some View {
        Card(title: "Active Buckets", icon: "tray.2") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 10, alignment: .top)], spacing: 10) {
                ForEach(d.buckets) { BucketTile(line: $0, today: d.today) }
            }
            if d.buckets.isEmpty { Text("No buckets yet").font(.subheadline).foregroundStyle(Theme.ink3) }
            else { AmountRow("Total", d.snapshot.piggyNetCents) }
        }
    }
}

private struct BucketTile: View {
    var line: Dashboard.BucketLine
    var today: String

    var body: some View {
        let s = line.status
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(line.bucket.name).fontWeight(.medium).lineLimit(1)
                Spacer()
                if let days = s.daysLeft {
                    if days == 0 { Pill(text: "Done", highlighted: true) }
                    else { Text("\(days)d left").foregroundStyle(Theme.ink2) }
                } else {
                    Pill(text: "perpetual")
                }
            }
            HStack {
                Money(s.valueCents)
                Spacer()
                Money(line.bucket.ratePerDayCents, signed: true)
                Text("/day").foregroundStyle(Theme.ink3)
            }
            if let progress = s.progress {
                HStack(spacing: 8) {
                    ProgressBar(fraction: progress)
                    Text("\(Int((progress * 100).rounded()))%").font(.caption).monospacedDigit().foregroundStyle(Theme.ink2)
                }
            }
            if let remaining = s.remainingCents, s.daysLeft != 0 {
                let ends = s.completionDate.map { "Ends \(LocalDate.short($0, today: today)) · " } ?? ""
                Text("\(ends)\(dollars(abs(remaining))) to go").font(.caption).foregroundStyle(Theme.ink3)
            }
        }
        .font(.subheadline)
        .padding(12)
        .background(Theme.bg.opacity(0.4), in: .rect(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line) }
        .accessibilityElement(children: .combine)
    }
}
