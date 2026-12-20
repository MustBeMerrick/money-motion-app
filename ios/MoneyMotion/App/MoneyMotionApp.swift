import SwiftUI

@main
struct MoneyMotionApp: App {
    @State private var launch = Result { try AppModel() }

    var body: some Scene {
        WindowGroup {
            Group {
                switch launch {
                case .success(let model): RootView().environment(model)
                case .failure(let error):
                    ContentUnavailableView(
                        "MoneyMotion couldn't start",
                        systemImage: "exclamationmark.triangle",
                        description: Text(error.localizedDescription)
                    )
                }
            }
            .preferredColorScheme(.dark)
            .tint(Theme.lime)
        }
    }
}
