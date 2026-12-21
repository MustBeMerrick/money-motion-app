import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var isConnecting = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Server", value: URL(string: model.server)?.host() ?? model.server)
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
                    } else if model.pendingCount > 0 {
                        Text("\(model.pendingCount) \(model.pendingCount == 1 ? "change" : "changes") made on this phone \(model.pendingCount == 1 ? "isn't" : "aren't") on the server yet. Syncing keeps them, but sending them to the server comes in the next version.")
                    } else {
                        Text("Changes you make on this phone stay here until the next version can send them to the server.")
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
        }
        .sheet(isPresented: $isConnecting) { ConnectView() }
    }
}
