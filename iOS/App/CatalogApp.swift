import SwiftUI
import CatalogCore

@main
struct CatalogApp: App {
    @State private var model: AppModel

    init() {
        AppTheme.applyNavigationBarFonts()
        let model = AppModel()
        model.start()
        _model = State(initialValue: model)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
        }
    }
}
