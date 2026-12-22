import SwiftUI

@main
struct ShelfApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .tint(Theme.accent)
                .task { await model.restore() }
                #if os(macOS)
                .frame(minWidth: 760, minHeight: 520)
                #endif
        }
    }
}
