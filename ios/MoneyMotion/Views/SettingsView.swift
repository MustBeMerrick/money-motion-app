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
                    } else {
                        Text("This version only reads from the server. Nothing you do here changes your data.")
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
