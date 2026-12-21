import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var screen: CGSize = .zero

    var body: some View {
        Group {
            if !model.isLoaded {
                Theme.bg.ignoresSafeArea()
            } else if model.syncState == nil {
                ConnectView(isFirstRun: true)
            } else {
                TabView {
                    Tab("Dashboard", systemImage: "square.grid.2x2") { DashboardView() }
                    Tab("Transactions", systemImage: "list.bullet.rectangle") { TransactionsView() }
                    Tab("Settings", systemImage: "gearshape") { SettingsView() }
                }
                .tabViewStyle(.sidebarAdaptable)
            }
        }
        .onGeometryChange(for: CGSize.self) { g in
            CGSize(
                width: g.size.width + g.safeAreaInsets.leading + g.safeAreaInsets.trailing,
                height: g.size.height + g.safeAreaInsets.top + g.safeAreaInsets.bottom
            )
        } action: { screen = $0 }
        .environment(\.posture, Posture(screen: screen))
        .task {
            #if DEBUG
            // `-devServer http://localhost:3000` in the scheme's launch
            // arguments connects to the dev server without any typing
            if let dev = UserDefaults.standard.string(forKey: "devServer") {
                do { try await model.connect(to: dev, password: "") } catch { model.problem = error.localizedDescription }
            }
            #endif
            await model.reload()
            await model.checkBehind()
        }
        // the budget depends on the date, so recompute when the app comes back
        // or midnight passes
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task {
                    await model.reload()
                    await model.checkBehind()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in
            Task { await model.reload() }
        }
    }
}
