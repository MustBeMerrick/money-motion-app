import SwiftUI

/// Server and password. Shown on first run, and from Settings to sign in again.
struct ConnectView: View {
    var isFirstRun = false

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var server = ""
    @State private var password = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                if isFirstRun {
                    Section {
                        VStack(spacing: 10) {
                            Image("Mark")
                            Text("MoneyMotion").font(.title2.bold())
                            Text("Connect once to copy your budget to this phone. After that it works offline.")
                                .font(.subheadline)
                                .foregroundStyle(Theme.ink2)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .listRowBackground(Color.clear)
                }
                Section {
                    TextField("Server", text: $server)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Password", text: $password)
                        .textContentType(.password)
                        .submitLabel(.go)
                        .onSubmit(connect)
                } header: {
                    Text("Server")
                } footer: {
                    if let error {
                        Text(error).foregroundStyle(Theme.neg)
                    } else if switchesServer, model.pendingCount > 0 {
                        Text("Connecting to a different server throws away the \(model.pendingCount) unsent \(model.pendingCount == 1 ? "change" : "changes") made on this phone.")
                            .foregroundStyle(Theme.warn)
                    } else {
                        Text("The same password as the website. It isn't stored, only a sign-in token is.")
                    }
                }
                .listRowBackground(Theme.surface)
                Section {
                    Button(action: connect) {
                        HStack {
                            Text(model.isSyncing ? "Connecting…" : "Connect").fontWeight(.semibold)
                            if model.isSyncing { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(model.isSyncing || server.isEmpty)
                }
                .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .navigationTitle(isFirstRun ? "" : "Sign In")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !isFirstRun {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                }
            }
        }
        .onAppear { if server.isEmpty { server = model.server } }
    }

    /// Unsent changes belong to the server they were made against.
    private var switchesServer: Bool {
        guard model.syncState != nil, let url = try? SyncAPI.serverURL(from: server) else { return false }
        return url.absoluteString != model.server
    }

    private func connect() {
        error = nil
        Task {
            do {
                try await model.connect(to: server, password: password)
                password = ""
                dismiss()
            } catch SyncError.signInNeeded {
                error = password.isEmpty ? "Enter your password." : SyncError.signInNeeded.localizedDescription
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
