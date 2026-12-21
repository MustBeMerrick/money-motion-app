import SwiftUI

extension AppModel {
    /// Things in the status sheet that want a look: set-aside transactions,
    /// refused changes, notices, a clock warning.
    var attentionCount: Int {
        stranded.count + pending.count(where: { $0.rejected != nil }) + notices.count + (clockWarning == nil ? 0 : 1)
    }

    /// Only after a check that worked, and with nothing to send.
    var isInSync: Bool { pendingCount == 0 && behind == 0 && !checkFailed }

    /// "In sync", "3 to send · 2 to get"
    var syncSummary: String {
        if isInSync { return "In sync" }
        var parts: [String] = []
        if pendingCount > 0 { parts.append("\(pendingCount) to send") }
        if let behind, behind > 0 { parts.append("\(behind) to get") }
        if parts.isEmpty { return checkFailed ? "Couldn't check" : "Not checked yet" }
        return parts.joined(separator: " · ")
    }
}

/// The sync status, on every tab. There's no separate sync button: sync from
/// its popup's Sync Now, or pull down on a list.
struct SyncItems: ToolbarContent {
    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) { SyncIndicator() }
    }
}

/// The sync status as a toolbar item: a plain toolbar button, since the
/// Duo's side strip doesn't show a custom view. The strip shows only
/// the icon, so the counts are drawn into it: git-style "↑3", "↓2", "↑3↓2";
/// a cloud when there's nothing to count. Opens the status.
struct SyncIndicator: View {
    @Environment(AppModel.self) private var model
    @Environment(\.displayScale) private var displayScale
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            Label { Text(title) } icon: { icon }
        }
        .labelStyle(.titleAndIcon)
        .font(.caption2.weight(.semibold).monospacedDigit())
        .tint(model.attentionCount > 0 ? Theme.warn : model.checkFailed ? Theme.ink3 : Theme.lime)
        .accessibilityLabel("Sync status")
        .accessibilityValue(model.syncSummary)
        .sheet(isPresented: $showing) { SyncStatusView(isSheet: true) }
    }

    /// "↑1", "↓2", "↑1↓2", or "" when there's nothing to count
    private var counts: String {
        var text = ""
        if model.pendingCount > 0 { text += "↑\(model.pendingCount)" }
        if let behind = model.behind, behind > 0 { text += "↓\(behind)" }
        return text
    }

    private var title: String {
        if model.isInSync { return "In sync" }
        if !counts.isEmpty { return counts }
        return model.checkFailed ? "Offline" : "Not checked"
    }

    /// The counts as a template image (tinted like a symbol); with nothing to
    /// count, a cloud: ! needs a look, slashed couldn't reach the server, ✓ in
    /// sync, plain not checked yet.
    private var icon: Image {
        if !counts.isEmpty {
            let renderer = ImageRenderer(content: Text(counts).font(.system(size: 17, weight: .semibold)).monospacedDigit())
            renderer.scale = displayScale
            if let image = renderer.uiImage { return Image(uiImage: image.withRenderingMode(.alwaysTemplate)) }
        }
        if model.attentionCount > 0 { return Image(systemName: "exclamationmark.icloud") }
        if model.checkFailed { return Image(systemName: "icloud.slash") }
        return Image(systemName: model.isInSync ? "checkmark.icloud" : "icloud")
    }
}

/// A dashboard banner when sync has something to say.
struct SyncAttentionBanner: View {
    @Environment(AppModel.self) private var model
    @State private var showing = false

    var body: some View {
        let n = model.attentionCount
        if n > 0 {
            Button { showing = true } label: {
                Label("Sync has \(n) \(n == 1 ? "thing" : "things") for you to look at", systemImage: "exclamationmark.circle")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.warn)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Theme.warn.opacity(0.12), in: .rect(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showing) { SyncStatusView(isSheet: true) }
        }
    }
}

/// What's waiting to go, what needs you, and what sync did on its own. The
/// Sync tab, and a sheet from the dashboard banner and Settings.
struct SyncStatusView: View {
    var isSheet = false
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var target: TransactionTarget?

    var body: some View {
        let refused = model.pending.filter { $0.rejected != nil }
        let unsent = model.pending.filter { $0.rejected == nil }
        NavigationStack {
            List {
                Section {
                    LabeledContent("Status", value: model.syncSummary)
                    LabeledContent("Checked") {
                        if let at = model.checkedAt {
                            Text(at, format: .relative(presentation: .named))
                        } else {
                            Text("Never")
                        }
                    }
                    LabeledContent("Last synced") {
                        if let at = model.syncState?.pulledAt {
                            Text(at, format: .relative(presentation: .named))
                        } else {
                            Text("Never")
                        }
                    }
                } footer: {
                    if model.checkFailed {
                        Text("Couldn't reach the server, so the count of changes to get may be out of date.")
                    } else if let problem = model.problem {
                        Text(problem).foregroundStyle(Theme.neg)
                    }
                }
                .listRowBackground(Theme.surface)

                if let warning = model.clockWarning {
                    Section {
                        Label(warning, systemImage: "clock.badge.exclamationmark").foregroundStyle(Theme.warn)
                    }
                    .listRowBackground(Theme.surface)
                }

                if !model.stranded.isEmpty {
                    Section {
                        ForEach(model.stranded) { s in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(describe(s.line))
                                Text(s.stranded.reason).font(.caption).foregroundStyle(Theme.ink3)
                                HStack {
                                    Button("Pick Account") { target = TransactionTarget(line: s.line) }
                                    Spacer()
                                    Button("Discard", role: .destructive) { Task { await model.discardStranded(s.id) } }
                                        .tint(.red)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    } header: {
                        Text("Needs an account")
                    } footer: {
                        Text("These weren't sent yet when their account was deleted on the website.")
                    }
                    .listRowBackground(Theme.surface)
                }

                if !refused.isEmpty {
                    Section {
                        ForEach(refused) { change in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(change.text)
                                Text(change.rejected ?? "").font(.caption).foregroundStyle(Theme.neg)
                                Button("Discard Change", role: .destructive) { Task { await model.discardRefused(change) } }
                                    .tint(.red)
                                    .buttonStyle(.borderless)
                                    .disabled(model.isSyncing)
                            }
                        }
                    } header: {
                        Text("Refused by the server")
                    } footer: {
                        Text("Everything else still goes. Discarding a change puts back the server's version of that row, which needs a connection.")
                    }
                    .listRowBackground(Theme.surface)
                }

                if !model.notices.isEmpty {
                    Section {
                        ForEach(model.notices) { Text($0.text) }
                    } header: {
                        HStack {
                            Text("Settled on its own")
                            Spacer()
                            Button("Clear") { model.dismissNotices() }.font(.caption)
                        }
                    }
                    .listRowBackground(Theme.surface)
                }

                Section("Not sent yet") {
                    if unsent.isEmpty {
                        Text("Nothing").foregroundStyle(Theme.ink3)
                    }
                    ForEach(unsent) { Text($0.text) }
                }
                .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .refreshable { await model.sync() }
            .navigationTitle("Sync")
            .navigationBarTitleDisplayMode(isSheet ? .inline : .automatic)
            .toolbar {
                if isSheet {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if model.isSyncing {
                        ProgressView()
                    } else {
                        Button("Sync Now") {
                            Task {
                                let before = model.attentionCount
                                await model.sync()
                                // done with it, unless the sync failed or left
                                // something new to look at here
                                if isSheet, model.problem == nil, model.attentionCount <= before { dismiss() }
                            }
                        }
                        .disabled(model.needsSignIn)
                    }
                }
            }
            .transactionSheet($target)
        }
    }

    /// "Corner Café, Dec 18 ($4.50)"
    private func describe(_ line: TransactionLine) -> String {
        let t = line.transaction
        let name = line.payeeName ?? (t.type == "TRANSFER" ? "Transfer" : "Transaction")
        return "\(name), \(LocalDate.short(t.date)) (\(dollars(t.amountCents)))"
    }
}
