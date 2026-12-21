import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var isConnecting = false
    @State private var showingStatus = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Server", value: URL(string: model.server)?.host() ?? model.server)
                    Button { showingStatus = true } label: {
                        LabeledContent("Status") {
                            HStack(spacing: 4) {
                                if model.attentionCount > 0 {
                                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.warn)
                                }
                                Text(model.syncSummary)
                            }
                        }
                    }
                    .foregroundStyle(Theme.ink)
                    LabeledContent("Last synced") {
                        if let date = model.syncState?.pulledAt {
                            Text(date, format: .relative(presentation: .named))
                        } else {
                            Text("Never")
                        }
                    }
                    Button {
                        Task { await model.sync() }
                    } label: {
                        HStack {
                            Text(model.isSyncing ? "Syncing…" : "Sync Now")
                            if model.isSyncing { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(model.isSyncing || model.needsSignIn)
                } header: {
                    Text("Sync")
                } footer: {
                    if let problem = model.problem {
                        Text(problem).foregroundStyle(Theme.neg)
                    } else {
                        Text("Syncing gets the website's changes, then sends this phone's. Changes made offline wait here until then.")
                    }
                }
                .listRowBackground(Theme.surface)
                Section {
                    Button(model.needsSignIn ? "Sign In…" : "Change Server or Password…") { isConnecting = true }
                    if !model.needsSignIn {
                        Button("Sign Out", role: .destructive) { model.signOut() }
                    }
                } footer: {
                    if model.needsSignIn { Text("Signed out. Your budget is still on this phone, but it won't update.") }
                }
                .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .navigationTitle("Settings")
            .toolbar { SyncItems() }
        }
        .sheet(isPresented: $isConnecting) { ConnectView() }
        .sheet(isPresented: $showingStatus) { SyncStatusView(isSheet: true) }
    }
}
