// Recipe: a licence in a SwiftUI app. https://sesamekeys.dev/docs/recettes
// Compiled with the SDK's tests, so it stays in step with the API of the package.
import Sesame
import SwiftUI

enum Licensing {
    // From the dashboard (product page) or `GET /v1/products/{id}/integration_guide`.
    static let shared = Sesame(
        productID: "prod_…",
        publicKey: "pk_live_…",
        verificationKeys: ["k_…": "<x of the JWKS>"]
    )
    static let buyURL = URL(string: "https://api.sesamekeys.dev/pay/…")!
}

/// Shows the app once licensed (or in trial), the licence window otherwise.
struct LicenseGate<Content: View>: View {
    @StateObject private var model: LicenseModel
    let content: () -> Content

    init(sesame: Sesame = Licensing.shared, @ViewBuilder content: @escaping () -> Content) {
        _model = StateObject(wrappedValue: LicenseModel(sesame: sesame))
        self.content = content
    }

    var body: some View {
        switch model.status {
        case .licensed, .trial:
            content()
        case .unlicensed:
            LicenseView(sesame: model.sesame, buyURL: Licensing.buyURL, offersTrial: true) { _ in
                Task { await model.refresh() } // unlocks the app right after activation
            }
        case nil:
            ProgressView().task { await model.refresh() }
        }
    }
}

// The app (mark it @main in your project): gate the window, licence tab in Settings.
struct RecipeApp: App {
    var body: some Scene {
        WindowGroup {
            LicenseGate { Text("Pro features") }
        }
        Settings {
            LicenseView(sesame: Licensing.shared, buyURL: Licensing.buyURL)
        }
    }
}
