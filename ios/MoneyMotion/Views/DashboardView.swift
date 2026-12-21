import SwiftUI

/// How the Duo is held, which decides the dashboard's columns.
enum Posture {
    /// folded, or any ordinary iPhone: one column
    case compact
    /// unfolded, portrait: pairs
    case tall
    /// unfolded, landscape: threes
    case wide

    /// From the whole screen's size, side strip included. Unfolded is at least
    /// 520pt both ways; folded, the short side is 466 at most.
    init(screen: CGSize) {
        guard min(screen.width, screen.height) >= 520 else { self = .compact; return }
        self = screen.width > screen.height ? .wide : .tall
    }
}

/// Column widths shared by every row with the same number of cards, so the
/// cards' edges line up from row to row.
struct Columns {
    var width: CGFloat
    let gap: CGFloat = 12

    /// tall: halves
    var half: CGFloat { (width - gap) / 2 }
    /// rows of three; in tall, the halves' edge falls mid–Days Left
    var third: CGFloat { (width - 2 * gap) / 3 }
}

/// A row of equally tall cards.
struct CardRow<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 12) { content }
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct DashboardView: View {
    @Environment(AppModel.self) private var model
    @State private var target: TransactionTarget?
    /// the cards' width
    @State private var width: CGFloat = 0
    /// the whole screen's, which tells the Duo's postures apart
    @State private var screen: CGSize = .zero

    private var posture: Posture { Posture(screen: screen) }

    var body: some View {
        NavigationStack {
            ScrollView {
                if let d = model.dashboard {
                    let posture = posture
                    let cols = Columns(width: width)
                    VStack(spacing: 12) {
                        Header(month: d.month)
                        if let problem = model.problem { ProblemBanner(text: problem) }
                        // in thirds of a landscape row, one text size down so
                        // "Salary (12/15)" and "Total Expenses" fit
                        Group {
                            BudgetCards(d: d, posture: posture, cols: cols)
                            if posture == .wide {
                                CardRow {
                                    IncomeCard(d: d).frame(width: cols.third)
                                    ExtraIncomeCard(extras: d.extras).frame(width: cols.third)
                                    ExpensesCard(d: d)
                                }
                            }
                        }
                        .dynamicTypeSize(posture == .wide ? .small : posture == .tall ? .xSmall : .large)
                        switch posture {
                        case .wide:
                            CardRow {
                                sharedBills(d).frame(width: cols.half)
                                soloBills(d)
                            }
                        case .tall:
                            CardRow {
                                IncomeCard(d: d).frame(width: cols.half)
                                ExpensesCard(d: d)
                            }
                            ExtraIncomeCard(extras: d.extras)
                            CardRow {
                                sharedBills(d).frame(width: cols.half)
                                soloBills(d)
                            }
                        case .compact:
                            // one column, or two on a wide-enough ordinary iPhone
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12, alignment: .top)], spacing: 12) {
                                IncomeCard(d: d)
                                ExpensesCard(d: d)
                                ExtraIncomeCard(extras: d.extras)
                                sharedBills(d)
                                soloBills(d)
                            }
                        }
                        BucketsCard(d: d, columns: posture == .wide ? 3 : posture == .tall ? 2 : nil)
                    }
                    // unfolded portrait fits two cards in ~480pt: smaller text and
                    // padding, as the website does
                    .dynamicTypeSize(posture == .tall ? .xSmall : .large)
                    .environment(\.compactCards, posture == .tall)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 20)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width - 28 } action: { width = $0 }
                } else if let problem = model.problem {
                    ProblemBanner(text: problem).padding()
                }
            }
            .background(Theme.bg)
            // insets included: the side strip and toolbar take a different share
            // of the screen in each posture
            .onGeometryChange(for: CGSize.self) { g in
                CGSize(
                    width: g.size.width + g.safeAreaInsets.leading + g.safeAreaInsets.trailing,
                    height: g.size.height + g.safeAreaInsets.top + g.safeAreaInsets.bottom
                )
            } action: { screen = $0 }
            .refreshable { await model.sync() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Sync", systemImage: "arrow.trianglehead.2.clockwise") { Task { await model.sync() } }
                        .disabled(model.isSyncing || model.needsSignIn)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Add Transaction", systemImage: "plus") { target = TransactionTarget() }
                }
            }
            .transactionSheet($target)
        }
    }

    private func sharedBills(_ d: Dashboard) -> some View {
        BillsCard(title: "Shared Recurring Bills", icon: "person.2", lines: d.sharedBills, showsPaid: true)
    }

    private func soloBills(_ d: Dashboard) -> some View {
        BillsCard(title: "Non-Shared Recurring", icon: "person", lines: d.soloBills, showsPaid: false)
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
    var posture: Posture
    var cols: Columns
    @Environment(\.compactCards) private var compact

    var body: some View {
        switch (posture, d.checking) {
        case (.wide, let c?):
            CardRow {
                dailyCard.frame(width: cols.third)
                daysCard.frame(width: cols.third)
                checkingCard(c, stacked: true)
            }
        case (.tall, let c?):
            CardRow {
                dailyCard.frame(width: cols.third)
                daysCard.frame(width: cols.third)
                checkingCard(c, stacked: true)
            }
        default:
            CardRow {
                dailyCard.frame(width: cols.half)
                daysCard
            }
            // the divider falls under the gap between the two cards above:
            // half the row, less the card's padding and the spacing beside it
            if let c = d.checking {
                checkingCard(c, stacked: false, amountWidth: cols.half + cols.gap / 2 - (compact ? 10 : 14) - 14 - 0.5)
            }
        }
    }

    private var dailyCard: some View {
        let s = d.snapshot
        return Card(title: "Daily Budget") {
            VStack(alignment: .leading, spacing: 4) {
                // in a third of a narrow row they stack if they must; otherwise
                // they shrink a little rather than stack
                if compact {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) { today(s); tomorrow(s) }
                        VStack(alignment: .leading, spacing: 0) { today(s); tomorrow(s) }
                    }
                    .lineLimit(1)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 6) { today(s); tomorrow(s) }
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
                HStack(spacing: 4) {
                    Money(s.plannedNetCents, tone: .plain)
                    Text("left").foregroundStyle(Theme.ink2)
                }
                .font(.caption)
            }
        }
    }

    private var daysCard: some View {
        let s = d.snapshot
        return Card(title: "Days Left") {
            VStack(alignment: .leading, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) { daysLeft(s); ofDays(s) }
                    VStack(alignment: .leading, spacing: 0) { daysLeft(s); ofDays(s) }
                }
                ProgressBar(fraction: Double(s.daysInMonth - s.daysLeft) / Double(s.daysInMonth))
            }
            .accessibilityElement(children: .combine)
        }
    }

    /// Stacked: the before-payday list goes under the amount instead of beside
    /// it, when the card shares its row (as the website does).
    /// Stacked: the before-payday list goes under the amount, when the card
    /// shares its row (as the website does). Otherwise beside it, with its
    /// heading on the card title's row and the divider running full height.
    @ViewBuilder
    private func checkingCard(_ c: CheckingBeforePayday, stacked: Bool, amountWidth: CGFloat? = nil) -> some View {
        if stacked {
            Card(title: "Left in Checking", icon: "wallet.bifold") {
                VStack(alignment: .leading, spacing: 10) {
                    amount(c)
                    Theme.line.frame(height: 1)
                    VStack(spacing: 3) {
                        beforeTitle(c)
                        charges(c)
                    }
                }
            }
        } else {
            Card(title: nil) {
                HStack(alignment: .top, spacing: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        CardTitle(title: "Left in Checking", icon: "wallet.bifold")
                        amount(c)
                    }
                    .frame(width: amountWidth, alignment: .leading)
                    Theme.line.frame(width: 1)
                    VStack(alignment: .leading, spacing: 10) {
                        CardTitle(title: beforeText(c), color: Theme.ink3)
                        VStack(spacing: 3) { charges(c) }
                    }
                }
            }
        }
    }

    private func amount(_ c: CheckingBeforePayday) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(dollars(c.remainingCents)).font(.title2.bold()).monospacedDigit()
            HStack(spacing: 4) {
                Text("Checking:").foregroundStyle(Theme.ink2)
                Money(c.balanceCents, tone: .plain)
            }
            .font(.caption)
        }
        .fixedSize()
    }

    private func beforeText(_ c: CheckingBeforePayday) -> String {
        "Before \(LocalDate.short(c.payday))"
    }

    private func beforeTitle(_ c: CheckingBeforePayday) -> some View {
        Text(beforeText(c).uppercased())
            .font(.caption2.weight(.semibold)).kerning(1)
            .foregroundStyle(Theme.ink3)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func charges(_ c: CheckingBeforePayday) -> some View {
        if c.charges.isEmpty { AmountRow("None", 0, tone: .muted) }
        ForEach(Array(c.charges.enumerated()), id: \.offset) { _, charge in
            AmountRow(charge.name, charge.amountCents, tone: .plain)
        }
        Line()
        AmountRow("Total", c.billsCents, tone: .plain)
    }

    private func daysLeft(_ s: MonthSnapshot) -> some View {
        Text("\(s.daysLeft)").font(.title2.bold()).monospacedDigit()
    }

    private func ofDays(_ s: MonthSnapshot) -> some View {
        Text("of \(s.daysInMonth) days").font(.caption).foregroundStyle(Theme.ink3).lineLimit(1)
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
    @Environment(AppModel.self) private var model

    var body: some View {
        Card(title: "Income") {
            VStack(spacing: 6) {
                ForEach(d.assets) { AmountRow($0.account.name, $0.balanceCents) }
                Line()
                salary(.mid, d.payDates.mid, d.plan.salaryMidCents, received: d.plan.salaryMidReceived)
                salary(.end, d.payDates.end, d.plan.salaryEndCents, received: d.plan.salaryEndReceived)
                AmountRow("Extra Income", d.snapshot.extraOutstandingCents, tone: .plain)
                AmountRow("Reimbursements", d.snapshot.pendingReimburseCents, tone: .plain)
                Line()
                AmountRow("Total Income", d.snapshot.plannedIncomeCents, tone: .positive)
            }
        }
    }

    private func salary(_ which: SalaryTick, _ date: String, _ cents: Int, received: Bool) -> some View {
        AmountRow(cents: cents, tone: received ? .muted : .plain) {
            HStack(spacing: 6) {
                Text("Salary (\(LocalDate.numeric(date)))")
                Check(isOn: received, label: "Salary \(LocalDate.numeric(date)) received") {
                    Task { await model.setSalary(which, received: !received) }
                }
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
                AmountRow("Total CCs", d.snapshot.ccNetCents)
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
    @Environment(\.compactCards) private var compact
    @Environment(AppModel.self) private var model

    var body: some View {
        Card(title: title, icon: icon) {
            Grid(alignment: .leading, horizontalSpacing: compact ? 6 : 10, verticalSpacing: 8) {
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
                        Money(line.month.costCents, tone: .plain).fixedSize()
                        status(line, .hit)
                        if showsPaid { status(line, .paid) }
                        Text(due(line)).font(.caption).foregroundStyle(Theme.ink3)
                    }
                }
                GridRow {
                    Text("Total").fontWeight(.semibold)
                    Money(lines.reduce(0) { $0 + $1.month.costCents }, tone: .plain).fixedSize()
                }
            }
            .font(.subheadline)
        }
    }

    /// One charge is a checkmark; a weekly bill counts how many have landed,
    /// and opens a menu to tick them one by one or all at once.
    @ViewBuilder private func status(_ line: Dashboard.BillLine, _ field: TickField) -> some View {
        let charges = line.month.occurrences
        let ticks = charges.map { field == .hit ? $0.hit : $0.paid }
        let word = field.rawValue
        if charges.count == 1 {
            Check(isOn: ticks[0], label: "\(line.bill.name) \(word)") {
                Task { await model.setBill(line.bill.id, dates: [charges[0].date], field, to: !ticks[0]) }
            }
        } else {
            let done = ticks.count(where: { $0 })
            let allDone = done == ticks.count
            Menu {
                Button(allDone ? "Clear All" : "Mark All") {
                    Task { await model.setBill(line.bill.id, dates: charges.map(\.date), field, to: !allDone) }
                }
                Divider()
                ForEach(Array(zip(charges, ticks)), id: \.0.date) { charge, on in
                    Button {
                        Task { await model.setBill(line.bill.id, dates: [charge.date], field, to: !on) }
                    } label: {
                        Label(LocalDate.short(charge.date), systemImage: on ? "checkmark.circle.fill" : "circle")
                    }
                }
            } label: {
                Text("\(done)/\(ticks.count)")
                    .font(.caption.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(allDone ? Theme.lime : Theme.ink3)
                    .padding(6).contentShape(.rect).padding(-6)
            }
            .accessibilityLabel("\(line.bill.name): \(done) of \(ticks.count) \(word)")
        }
    }

    private func due(_ line: Dashboard.BillLine) -> String {
        let date = line.month.occurrences[0].date
        // every date here is in the month on the tile, so the day says it all
        // when room is short
        guard line.bill.frequency == "WEEKLY" else { return compact ? String(Int(date.suffix(2)) ?? 0) : LocalDate.short(date) }
        let days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        return line.bill.dueWeekday.map { days[$0] } ?? "—"
    }
}

/// A tappable tick. Its hit area reaches a little past the circle, without
/// making the row any taller.
private struct Check: View {
    var isOn: Bool
    var label: String
    var toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isOn ? Theme.lime : Theme.ink3.opacity(0.6))
                .padding(8).contentShape(.rect).padding(-8)
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: isOn)
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? "on" : "off")
        .accessibilityAddTraits(.isToggle)
    }
}

private struct BucketsCard: View {
    var d: Dashboard
    /// nil: as many as fit
    var columns: Int?

    var body: some View {
        Card(title: "Active Buckets", icon: "tray.2") {
            let grid = columns.map { Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: $0) }
                ?? [GridItem(.adaptive(minimum: 280), spacing: 10, alignment: .top)]
            LazyVGrid(columns: grid, spacing: 10) {
                ForEach(d.buckets) { BucketTile(line: $0, today: d.today) }
            }
            if d.buckets.isEmpty { Text("No buckets yet").font(.subheadline).foregroundStyle(Theme.ink3) }
            else {
                // as the website's: the value, then the combined daily rate
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Total").foregroundStyle(Theme.ink2)
                    Spacer(minLength: 8)
                    Money(d.snapshot.piggyNetCents).fixedSize()
                    HStack(spacing: 3) {
                        Money(d.buckets.reduce(0) { $0 + $1.bucket.ratePerDayCents }, signed: true)
                        Text("/day").foregroundStyle(Theme.ink3)
                    }
                    .font(.caption)
                    .fixedSize()
                }
                .font(.subheadline)
                .accessibilityElement(children: .combine)
            }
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
