import SwiftUI

/// What to open the transaction sheet on: a new one, or one to edit.
struct TransactionTarget: Identifiable {
    var line: TransactionLine?
    var id: String { line?.id ?? "new" }
}

extension View {
    func transactionSheet(_ target: Binding<TransactionTarget?>) -> some View {
        sheet(item: target) { TransactionSheet(line: $0.line) }
    }
}

/// The + that opens a new transaction: a prominent lime button in the bottom
/// toolbar, so it sits just above the tabs, on the Duo's side strip too, and
/// apart from the actions at the top. Folded, it's at the right.
struct AddTransactionItem: ToolbarContent {
    @Binding var target: TransactionTarget?

    var body: some ToolbarContent {
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Button("Add Transaction", systemImage: "plus") { target = TransactionTarget() }
                .buttonStyle(.glassProminent)
                .tint(Theme.lime)
                .foregroundStyle(Theme.bg)
        }
    }
}

/// Add or edit a transaction: components/transaction-form.tsx, natively.
/// Works offline; saving writes to the phone's database.
struct TransactionSheet: View {
    var line: TransactionLine?

    @Environment(AppModel.self) private var model
    @State private var options: FormOptions?

    var body: some View {
        Group {
            if let options, let categories = model.categories {
                TransactionForm(line: line, options: options, categories: categories)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.bg)
            }
        }
        .task {
            let t = line?.transaction
            options = try? model.formOptions(keeping: [t?.accountId, t?.toAccountId].compactMap { $0 })
        }
    }
}

/// Reimburse is its own tab, as on the website, but saves as an EXPENSE with
/// the reimbursement flag set.
private enum Kind: String, CaseIterable, Identifiable {
    case expense = "Expense", income = "Income", transfer = "Transfer", reimburse = "Reimburse"
    var id: Self { self }

    var type: String {
        switch self {
        case .expense, .reimburse: "EXPENSE"
        case .income: "INCOME"
        case .transfer: "TRANSFER"
        }
    }

    /// TYPE_ACCENT in components/transaction-form.tsx
    var accent: Color {
        switch self {
        case .expense: Theme.neg
        case .income: Theme.lime
        case .transfer: Theme.info
        case .reimburse: Theme.warn
        }
    }
}

/// The website's type switcher: a slate capsule with a navy pill sliding
/// behind the chosen type, whose label takes that type's color.
private struct KindTabs: View {
    @Binding var kind: Kind
    /// tabs share the whole row; otherwise each is as wide as its label
    var fills = true
    @Namespace private var pill

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Kind.allCases) { k in
                Button {
                    withAnimation(.easeOut(duration: 0.2)) { kind = k }
                } label: {
                    Text(k.rawValue)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                        // folded, "Reimburse" may need to shrink a little to fit
                        .minimumScaleFactor(fills ? 0.8 : 1)
                        .foregroundStyle(kind == k ? k.accent : Theme.ink3)
                        .padding(.horizontal, fills ? 8 : 12)
                        .padding(.vertical, 7)
                        .frame(maxWidth: fills ? .infinity : nil)
                        .background {
                            if kind == k {
                                Capsule().fill(Theme.surface).matchedGeometryEffect(id: "pill", in: pill)
                            }
                        }
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(kind == k ? .isSelected : [])
            }
        }
        .padding(4)
        .background(Theme.surface2, in: .capsule)
    }
}

private struct TransactionForm: View {
    let line: TransactionLine?
    let options: FormOptions
    let categories: Categories

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var kind: Kind
    @State private var payeeName: String
    /// the suggestion last tapped, so its chip goes away
    @State private var pickedPayee: String?
    @State private var category: String?
    @State private var amountText: String
    @State private var amountCents: Int?
    @State private var date: Date
    @State private var accountId: String
    @State private var toAccountId: String
    @State private var memo: String
    @State private var error: String?
    @State private var saving = false
    @State private var confirmingDelete = false
    @State private var pickingCategory = false
    /// the unfolded card's height, which the sheet fits
    @State private var cardHeight: CGFloat = 0
    @Environment(\.posture) private var posture
    @FocusState private var focus: Field?

    private enum Field { case payee, amount, memo }

    init(line: TransactionLine?, options: FormOptions, categories: Categories) {
        self.line = line
        self.options = options
        self.categories = categories
        let t = line?.transaction
        let reserve = options.accounts.first { $0.name == "Reserve" }?.id ?? options.accounts.first?.id ?? ""
        _kind = State(initialValue: t.map { $0.type == "INCOME" ? .income : $0.type == "TRANSFER" ? .transfer : $0.reimbursement ? .reimburse : .expense } ?? .expense)
        _payeeName = State(initialValue: line?.payeeName ?? "")
        _pickedPayee = State(initialValue: line?.payeeName)
        _category = State(initialValue: t?.category)
        _amountText = State(initialValue: t.map { String(format: "%.2f", Double($0.amountCents) / 100) } ?? "")
        _amountCents = State(initialValue: t?.amountCents)
        _date = State(initialValue: LocalDate.date(t?.date ?? LocalDate.today()))
        _accountId = State(initialValue: t?.accountId ?? reserve)
        _toAccountId = State(initialValue: t?.toAccountId ?? options.accounts.first { $0.id != reserve }?.id ?? "")
        _memo = State(initialValue: t?.memo ?? "")
    }

    private var isTransfer: Bool { kind == .transfer }
    private var categoryKeys: [String] { categories.keys(income: kind == .income) }

    /// Up to three payees starting with what's typed, from this tab's
    /// categories only (an income-only payee never shows under Expense).
    private var suggestions: [Payee] {
        let typed = payeeName.trimmingCharacters(in: .whitespaces).lowercased()
        guard !isTransfer, !typed.isEmpty, payeeName != pickedPayee else { return [] }
        let keys = Set(categoryKeys)
        return Array(options.payees
            .filter { $0.name.lowercased().hasPrefix(typed) && ($0.category.map(keys.contains) ?? true) }
            .prefix(3))
    }

    var body: some View {
        NavigationStack {
            Group {
                if posture == .compact { formLayout } else { cardLayout }
            }
            .confirmationDialog("Delete this transaction?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    guard let id = line?.id else { return }
                    Task {
                        await model.deleteTransaction(id)
                        dismiss()
                    }
                }
            }
            .task(id: amountText) { amountCents = await model.amountCents(amountText) }
            .onChange(of: kind) { _, kind in
                // the two category lists never overlap
                category = nil
                // a new transfer is almost always Checking -> Reserve
                if kind == .transfer, line == nil {
                    if let checking = options.accounts.first(where: { $0.type == "CHECKING" }) { accountId = checking.id }
                    if let reserve = options.accounts.first(where: { $0.name == "Reserve" }) { toAccountId = reserve.id }
                }
            }
            .onAppear { if line == nil { focus = .payee } }
        }
        // unfolded: a sheet just tall enough for the card, as the website's
        // popup, with room for the home indicator so Save is never clipped
        .presentationDetents(posture == .compact ? [.large] : [.height(max(cardHeight, 280) + 20)])
    }

    /// Folded: a regular form, one field per row.
    private var formLayout: some View {
            Form {
                Section {
                    KindTabs(kind: $kind)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }

                if !isTransfer {
                    Section {
                        HStack(spacing: 12) {
                            Text(category.flatMap { categories.byKey[$0]?.emoji } ?? "🏷️").font(.title2)
                            TextField("Payee", text: $payeeName)
                                .textInputAutocapitalization(.words)
                                .focused($focus, equals: .payee)
                                .submitLabel(.next)
                                .onSubmit { focus = .amount }
                        }
                        ForEach(suggestions) { payee in
                            Button { pick(payee) } label: {
                                HStack {
                                    Text(payee.category.flatMap { categories.byKey[$0]?.emoji } ?? "🏷️")
                                    Text(payee.name).foregroundStyle(Theme.ink)
                                    Spacer()
                                    if let label = payee.category.flatMap({ categories.byKey[$0]?.label }) {
                                        Text(label).font(.caption).foregroundStyle(Theme.ink3)
                                    }
                                }
                            }
                        }
                        NavigationLink {
                            CategoryList(keys: categoryKeys, categories: categories, selection: $category)
                        } label: {
                            LabeledContent("Category", value: category.flatMap { categories.byKey[$0]?.fullLabel } ?? "None")
                        }
                    }
                    .listRowBackground(rowBackground)
                }

                Section {
                    HStack {
                        Text(isTransfer ? "🔁" : "$").foregroundStyle(Theme.ink3)
                        TextField("0.00", text: $amountText)
                            .keyboardType(.numbersAndPunctuation)
                            .focused($focus, equals: .amount)
                            .font(.title3.weight(.semibold).monospacedDigit())
                    }
                    // a sum like "12.50+3.25" shows what it comes to
                    if let amountCents, amountText.dropFirst().contains(where: { "+-*/".contains($0) }) {
                        LabeledContent("Total", value: dollars(amountCents))
                    }
                }
                .listRowBackground(rowBackground)

                Section {
                    DateField(title: "Date", date: $date)
                    accountPicker(isTransfer ? "From" : "Account", selection: $accountId)
                    if isTransfer { accountPicker("To", selection: $toAccountId) }
                    TextField("Memo", text: $memo, axis: .vertical).focused($focus, equals: .memo)
                } footer: {
                    if let error { Text(error).foregroundStyle(Theme.neg) }
                }
                .listRowBackground(rowBackground)

                if line != nil {
                    Section {
                        Button("Delete Transaction", role: .destructive) { confirmingDelete = true }
                    }
                    .listRowBackground(rowBackground)
                }
            }
            .scrollContentBackground(.hidden)
            .background(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(Theme.bg))
            .navigationTitle(line == nil ? "New Transaction" : "Edit Transaction")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(saving)
                }
            }
    }

    /// Unfolded: the website's popup. Tabs and close; payee with its category
    /// under it, amount beside; date and account; memo; Cancel and Save.
    private var cardLayout: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                // its own width, always: offered only part of the row, the
                // labels would shrink, each by a different amount
                KindTabs(kind: $kind, fills: false)
                    .fixedSize()
                Spacer()
                Button("Close", systemImage: "xmark") { dismiss() }
                    .labelStyle(.iconOnly)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.ink3)
                    .buttonStyle(.plain)
            }

            HStack(alignment: .top, spacing: 12) {
                Text(isTransfer ? "🔁" : category.flatMap { categories.byKey[$0]?.emoji } ?? "🏷️")
                    .font(.title2)
                    .frame(width: 44, height: 44)
                    .background(Theme.surface2, in: .circle)
                if !isTransfer {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("Payee", text: $payeeName)
                            .textInputAutocapitalization(.words)
                            .focused($focus, equals: .payee)
                            .submitLabel(.next)
                            .onSubmit { focus = .amount }
                            .fieldBox()
                        Button { pickingCategory = true } label: {
                            Text(category.flatMap { categories.byKey[$0]?.fullLabel } ?? "No category")
                                .font(.caption).foregroundStyle(Theme.ink2).lineLimit(1)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(Theme.surface2, in: .rect(cornerRadius: 6))
                                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.line2) }
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    // a transfer has no payee, so the date takes its place
                    DateField(title: nil, date: $date)
                    Spacer()
                }
                VStack(alignment: .trailing, spacing: 4) {
                    TextField("0.00", text: $amountText)
                        .keyboardType(.numbersAndPunctuation)
                        .focused($focus, equals: .amount)
                        .multilineTextAlignment(.trailing)
                        .font(.title3.weight(.semibold).monospacedDigit())
                        .fieldBox()
                        .frame(width: 130)
                    // a sum like "12.50+3.25" shows what it comes to
                    if let amountCents, amountText.dropFirst().contains(where: { "+-*/".contains($0) }) {
                        Text("= \(dollars(amountCents))").font(.caption).monospacedDigit().foregroundStyle(Theme.ink2)
                    }
                }
            }

            if !suggestions.isEmpty {
                HStack(spacing: 8) {
                    ForEach(suggestions) { payee in
                        Button { pick(payee) } label: {
                            HStack(spacing: 4) {
                                Text(payee.category.flatMap { categories.byKey[$0]?.emoji } ?? "🏷️")
                                Text(payee.name).lineLimit(1)
                            }
                            .font(.subheadline).foregroundStyle(Theme.ink)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Theme.surface2, in: .capsule)
                            .overlay { Capsule().strokeBorder(Theme.line2) }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // a transfer's two accounts need the whole row, as on the website
            if isTransfer {
                HStack(spacing: 10) {
                    AccountSelect(title: nil, accounts: options.accounts, selection: $accountId)
                        .frame(maxWidth: .infinity)
                    Image(systemName: "arrow.right").foregroundStyle(Theme.ink3)
                    AccountSelect(title: nil, accounts: options.accounts, selection: $toAccountId)
                        .frame(maxWidth: .infinity)
                }
            } else {
                HStack(spacing: 12) {
                    DateField(title: nil, date: $date)
                    AccountSelect(title: nil, accounts: options.accounts, selection: $accountId)
                }
            }

            TextField("Memo (optional)", text: $memo, axis: .vertical)
                .lineLimit(2...4)
                .focused($focus, equals: .memo)
                .fieldBox()

            if let error { Text(error).font(.footnote).foregroundStyle(Theme.neg) }

            HStack(spacing: 10) {
                if line != nil {
                    Button("Delete") { confirmingDelete = true }
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.neg)
                        .buttonStyle(.plain)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(Theme.surface2, in: .rect(cornerRadius: 10))
                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line2) }
                    .buttonStyle(.plain)
                Button("Save", action: save)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color(hex: 0x08130A))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(LinearGradient(colors: [Theme.forest, Theme.lime], startPoint: .top, endPoint: .bottom), in: .rect(cornerRadius: 10))
                    .buttonStyle(.plain)
                    .disabled(saving)
            }
        }
        .padding(20)
        .frame(maxWidth: 512)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(Theme.surface))
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $pickingCategory) {
            NavigationStack {
                CategoryList(keys: categoryKeys, categories: categories, selection: $category)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { pickingCategory = false } }
                    }
            }
        }
    }

    /// categoryBackground in components/transaction-form.tsx: the category's
    /// hue(s) blended into the surface, fading out diagonally (CSS 160deg).
    private var tint: LinearGradient? {
        guard !isTransfer, let colors = category.flatMap({ categories.byKey[$0]?.colors }), !colors.isEmpty else { return nil }
        let stops: [Gradient.Stop] = colors.count == 1
            ? [.init(color: Theme.blend(colors[0], 0.65), location: 0), .init(color: Theme.surface, location: 0.9)]
            : colors.enumerated().map { i, hex in
                .init(color: Theme.blend(hex, 0.6), location: Double(i) / Double(colors.count - 1) * 0.9)
            } + [.init(color: Theme.surface, location: 1)]
        return LinearGradient(stops: stops, startPoint: UnitPoint(x: 0.33, y: 0.03), endPoint: UnitPoint(x: 0.67, y: 0.97))
    }

    /// see-through over a tint, so it reads as the sheet's color as on the website
    private var rowBackground: Color { tint == nil ? Theme.surface : Theme.surface.opacity(0.55) }

    private func accountPicker(_ title: String, selection: Binding<String>) -> some View {
        AccountSelect(title: title, accounts: options.accounts, selection: selection)
    }

    /// Tapping a suggestion (not typing the name out) brings its usual
    /// category and account along.
    private func pick(_ payee: Payee) {
        payeeName = payee.name
        pickedPayee = payee.name
        category = payee.category
        if let account = payee.defaultAccountId, options.accounts.contains(where: { $0.id == account }) {
            accountId = account
        }
        focus = .amount
    }

    private func save() {
        error = nil
        Task {
            // the field may have changed since the last parse finished
            let cents = await model.amountCents(amountText)
            guard let cents, cents > 0 else { error = "Enter a valid amount"; return }
            if isTransfer, toAccountId.isEmpty || toAccountId == accountId {
                error = "Pick a different destination account"; return
            }
            if !isTransfer, payeeName.trimmingCharacters(in: .whitespaces).isEmpty {
                error = "Enter a payee"; return
            }
            saving = true
            defer { saving = false }
            do {
                try await model.save(TransactionDraft(
                    id: line?.id, type: kind.type, date: LocalDate.today(date), amountCents: cents,
                    accountId: accountId, toAccountId: isTransfer ? toAccountId : nil,
                    payeeName: isTransfer ? "" : payeeName, category: isTransfer ? nil : category,
                    memo: memo, reimbursement: kind == .reimburse
                ))
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// The fixed category list, parents followed by their children.
private struct CategoryList: View {
    var keys: [String]
    var categories: Categories
    @Binding var selection: String?
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        let info = categories.byKey
        let shown = search.isEmpty ? keys : keys.filter { info[$0]?.fullLabel.localizedStandardContains(search) ?? false }
        List {
            if search.isEmpty {
                row(nil, emoji: "🏷️", label: "No category", indented: false)
            }
            ForEach(shown, id: \.self) { key in
                let i = info[key]
                // children read "Internet" under their parent; searching
                // shows "Utilities: Internet" since the parent may be hidden
                let isChild = i.map { $0.label != $0.fullLabel } ?? false
                row(key, emoji: i?.emoji ?? "", label: (search.isEmpty ? i?.label : i?.fullLabel) ?? key, indented: isChild && search.isEmpty)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .searchable(text: $search)
        .navigationTitle("Category")
    }

    private func row(_ key: String?, emoji: String, label: String, indented: Bool) -> some View {
        Button {
            selection = key
            dismiss()
        } label: {
            HStack(spacing: 10) {
                Text(emoji).opacity(indented ? 0 : 1)
                Text(label).foregroundStyle(Theme.ink)
                Spacer()
                if selection == key { Image(systemName: "checkmark").foregroundStyle(Theme.lime) }
            }
            .padding(.leading, indented ? 20 : 0)
        }
        .listRowBackground(Theme.surface)
    }
}

/// AccountSelect in components/transaction-form.tsx: the account's color dot,
/// name and a chevron, opening a sheet with one big row per account.
private struct AccountSelect: View {
    /// nil: no label, drawn as a boxed field (the unfolded card)
    var title: String?
    var accounts: [Account]
    @Binding var selection: String
    @State private var isOpen = false

    var body: some View {
        let selected = accounts.first { $0.id == selection }
        Button { isOpen = true } label: {
            HStack(spacing: 8) {
                if let title {
                    Text(title).foregroundStyle(Theme.ink)
                    Spacer(minLength: 8)
                }
                AccountSwatch(account: selected, size: 16)
                Text(selected?.name ?? "Select account").foregroundStyle(Theme.ink).lineLimit(1)
                if title == nil { Spacer(minLength: 4) }
                Image(systemName: "chevron.down").font(.caption).foregroundStyle(Theme.ink3)
            }
            .contentShape(.rect)
            .modifier(BoxedIf(boxed: title == nil))
        }
        .buttonStyle(.plain)
        .accessibilityValue(selected?.name ?? "none")
        .sheet(isPresented: $isOpen) {
            AccountSheet(accounts: accounts, selection: $selection)
                .presentationDetents([.medium, .large])
                .presentationBackground(Theme.surface)
        }
    }
}

private struct AccountSheet: View {
    var accounts: [Account]
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(accounts) { account in
                            let isSelected = account.id == selection
                            Button {
                                selection = account.id
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    AccountSwatch(account: account, size: 28)
                                    Text(account.name).font(.body).lineLimit(1)
                                    Spacer()
                                    if isSelected { Image(systemName: "checkmark").fontWeight(.semibold) }
                                }
                                .foregroundStyle(isSelected ? Theme.lime : Theme.ink)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 14)
                                .background(isSelected ? Theme.surface2 : .clear, in: .rect(cornerRadius: 8))
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .id(account.id)
                        }
                    }
                    .padding(.horizontal, 8)
                }
                // reopening shows the current account, even in a long list
                .onAppear { proxy.scrollTo(selection, anchor: .center) }
            }
            .navigationTitle("Select Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

/// An account's color, or its two colors blended (CSS 120deg) as on the
/// website. Steel blue when it has none.
private struct AccountSwatch: View {
    var account: Account?
    var size: CGFloat

    var body: some View {
        let first = account?.color.flatMap { Color(hex: $0) } ?? Theme.ink3
        let second = account?.color2.flatMap { Color(hex: $0) } ?? first
        Circle()
            .fill(LinearGradient(colors: [first, second], startPoint: UnitPoint(x: 0.07, y: 0.25), endPoint: UnitPoint(x: 0.93, y: 0.75)))
            .overlay { Circle().strokeBorder(Theme.line2) }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// The website's input look: deep navy with a fine border.
private struct FieldBox: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Theme.bg.opacity(0.85), in: .rect(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line2) }
    }
}

private struct BoxedIf: ViewModifier {
    var boxed: Bool
    func body(content: Content) -> some View {
        if boxed { content.modifier(FieldBox()) } else { content }
    }
}

extension View {
    fileprivate func fieldBox() -> some View { modifier(FieldBox()) }
}

/// A date button whose calendar closes the moment a day is tapped (the
/// system's compact DatePicker waits for a tap outside). Paging months
/// doesn't change the date, so it doesn't close.
private struct DateField: View {
    /// nil: no label, drawn as a boxed field (the unfolded card)
    var title: String?
    @Binding var date: Date
    @State private var isOpen = false

    var body: some View {
        Button { isOpen = true } label: {
            HStack(spacing: 8) {
                if let title {
                    Text(title).foregroundStyle(Theme.ink)
                    Spacer(minLength: 8)
                }
                Text(date, format: title == nil ? .dateTime.month(.twoDigits).day(.twoDigits).year() : .dateTime.month(.abbreviated).day().year())
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(title == nil ? Theme.ink : Theme.lime)
                if title == nil { Image(systemName: "calendar").font(.subheadline).foregroundStyle(Theme.ink3) }
            }
            .contentShape(.rect)
            .modifier(BoxedIf(boxed: title == nil))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title ?? "Date")
        .accessibilityValue(Text(date, format: .dateTime.month(.wide).day().year()))
        .popover(isPresented: $isOpen) {
            DatePicker("Date", selection: $date, displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
                .frame(width: 320)
                .padding(8)
                .presentationCompactAdaptation(.popover)
                .onChange(of: date) { isOpen = false }
        }
    }
}
