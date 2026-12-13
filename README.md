# Sésame — Swift SDK for macOS app licensing

Add license keys, free trials and offline verification to a Mac app with Swift or SwiftUI. [Sésame](https://sesamekeys.dev/en) hosts the license server and customer portal. To sell directly from your website, you can use Sésame’s checkout with [your own Stripe account](https://sesamekeys.dev/en/docs/payments).

**[Run Palette, the SwiftUI example app](https://github.com/Dacryoserum/sesame-swiftui-example).** Try a two-device limit with three simulated Macs on one computer, turn off the network and replace a broken Mac. The simulator needs no account. You can also use your own test license.

## How a lifetime license for two Macs works

1. Set a two-device limit. The buyer activates each Mac online with the same key. A third activation is blocked while both slots are taken.
2. The SDK stores a signed token in the Keychain and checks its Ed25519 signature on the Mac. The [offline grace period](https://sesamekeys.dev/en/guides/offline-license-verification) defaults to 14 days from activation or the last successful refresh. You can configure it per license policy.
3. If a Mac breaks, the buyer signs in to the customer portal by email, removes that device and activates the replacement. The old Mac can still work offline until its current token expires.

[Swift SDK reference](https://sesamekeys.dev/en/docs/swift) · [SwiftUI example](https://github.com/Dacryoserum/sesame-swift/blob/main/Tests/SesameTests/Recipes/SwiftUIRecipe.swift) · [Activation walkthrough](https://sesamekeys.dev/en/guides/license-keys-macos-swiftui-app) · [Pricing](https://sesamekeys.dev/en#pricing)

## Install

Requires macOS 13+ and Swift 6. No external dependencies. In Xcode, choose **File → Add Package Dependencies…**, paste `https://github.com/Dacryoserum/sesame-swift` and add the `Sesame` product. For Swift Package Manager, add this dependency in `Package.swift`.

```swift
.package(url: "https://github.com/Dacryoserum/sesame-swift", from: "0.1.2")
```

The [MIT license](LICENSE) covers the SDK. The hosted service has a free plan for one app and up to 100 active licenses.

## Try a key without Stripe

1. [Sign up](https://app.sesamekeys.dev/signup), select test mode and [create a product](https://app.sesamekeys.dev/products). Leave the price blank.
2. Under [Licenses](https://app.sesamekeys.dev/licenses), select the product’s license policy, enter your email and create a license. Copy the `TEST-…` key.
3. On the product page, copy the integration prompt. Use the `Sesame(…)` initializer from that prompt to replace the sample values below. Keep secret `sk_…` keys out of the app.
4. Open this view in a Debug build, enter the test key while online, then disconnect and relaunch. You should still see the activated license.

```swift
import Sesame
import SwiftUI

struct LicenseSettings: View {
    let sesame = Sesame(
        productID: "prod_…",
        publicKey: "pk_test_…",
        verificationKeys: ["k_…": "<public key>"]
    )

    var body: some View {
        LicenseView(sesame: sesame)
    }
}
```

In a sandboxed app, enable **Outgoing Connections (Client)**. Before shipping, replace the test product ID, publishable key and verification keys with the live values.

## Check access at launch

Use the same `Sesame` instance throughout the app. Connect the three cases to your own UI.

```swift
switch await sesame.status() {
case .licensed(let lic): unlockPro(lic.entitlements)   // lic.paymentIssue: subscription payment failed
case .trial(let daysLeft, _): showTrialBanner(daysLeft)
case .unlicensed(let reason): showLicenseWindow(reason)
}
```

For a custom UI, call `try await sesame.activate(key: key)` when the user enters a key, `try await sesame.startTrial()` to start a trial, or `try await sesame.deactivate()` to free this Mac.

- `status()` works offline. Online, it renews the token once a day (`refreshInterval`) or when its offline period is over.
- API errors come as `SesameError.api(status:code:detail:fix:)`: `code` is stable, `fix` says what to do.
- The SDK only trusts the **signed token**, never the JSON around it: signature, product, issuer and machine are checked.
- A clock set back by more than an hour gives `.unlicensed(.clockTampered)` until it is right again.
- Test mode: `TEST-…` keys and `pk_test_…` are refused in a Release build (`allowTestLicenses`, true in Debug only).
- Without `verificationKeys`, the keys are downloaded once over HTTPS, then kept in the Keychain (and reloaded after a rotation).

## Ready-made license window (SwiftUI)

```swift
LicenseView(
    sesame: sesame,
    buyURL: URL(string: "https://api.sesamekeys.dev/pay/<org>/<product>?plan=plan_…"),
    offersTrial: true,
    onChange: { status in /* unlock or lock the app */ }
)
```

Key field, activation, trial, deactivation and readable errors. `texts: .french` for French, or your own `LicenseView.Texts`. `LicenseModel` holds the same state and actions if you build your own window.

## Updates (Sparkle)

Sésame serves the Sparkle feed of your releases (published with `sesame release publish`). A license whose updates have ended doesn't see versions released after that date: the app keeps working.

```swift
import Sparkle

final class UpdaterDelegate: NSObject, SPUUpdaterDelegate {
    let sesame: Sesame
    init(sesame: Sesame) { self.sesame = sesame }
    func feedURLString(for updater: SPUUpdater) -> String? { sesame.appcastURL().absoluteString }
}

// Before each check (the token changes when it is renewed):
updaterController.updater.httpHeaders = sesame.updateHeaders()
```

In `Info.plist`, set Sparkle's public key (`SUPublicEDKey`, from `generate_keys`): Sparkle checks the EdDSA signature the CLI computed on your machine. Beta channel: `sesame.appcastURL(channel: "beta")`. Without Sparkle, `checkForUpdate()` reads the JSON feed.

## Machine fingerprint

`SHA-256("sesame:<productID>:<IOPlatformUUID>")`: the hardware id never leaves the machine, and two products see different fingerprints.

## With a coding agent

Use the [Sésame MCP server](https://github.com/Dacryoserum/sesame-mcp) with a scoped test key. Ask your assistant to check the mode with `whoami`, create a macOS product with a two-device limit in test mode and fetch its Swift configuration with `get_integration_guide`. [Full MCP guide](https://sesamekeys.dev/en/docs/agents)

## Tests

```sh
./test.sh      # unit tests (Swift Testing, no Xcode needed)
```

The end-to-end tests (`EndToEndTests`) only run when `SESAME_E2E_API`, `SESAME_E2E_PRODUCT`, `SESAME_E2E_PK` and `SESAME_E2E_KEY` point to a Sésame API and a test license.
