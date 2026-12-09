# Sesame (Swift)

License keys for macOS apps, by [Sésame](https://sesamekeys.dev/en): activation, free trials, online validation and **offline** verification of signed tokens (Ed25519), cached in the Keychain. No dependencies (CryptoKit, IOKit, Security). Payments, the customer portal and update feeds are on the Sésame side: you add a few lines to your app, not a server.

[Docs](https://sesamekeys.dev/docs/swift) · [Guide: license keys in a SwiftUI app](https://sesamekeys.dev/en/guides/license-keys-macos-swiftui-app) · [Pricing](https://sesamekeys.dev/en#pricing)

## Install

Swift Package Manager, macOS 13+. In Xcode: File → Add Package Dependencies… → `https://github.com/Dacryoserum/sesame-swift`, product `Sesame`. Or in `Package.swift`:

```swift
.package(url: "https://github.com/Dacryoserum/sesame-swift", from: "0.1.0")
```

MIT license.

## Use

```swift
import Sesame

let sesame = Sesame(
    productID: "prod_…",
    publicKey: "pk_live_…",                       // the product's publishable key (dashboard or API)
    verificationKeys: ["k_…": "<x of the JWKS>"]   // recommended: GET /v1/public/products/{id}/keys
)

switch await sesame.status() {
case .licensed(let lic): unlockPro(lic.entitlements)   // lic.paymentIssue: subscription payment failed
case .trial(let daysLeft, _): showTrialBanner(daysLeft)
case .unlicensed(let reason): showLicenseWindow(reason)
}

try await sesame.activate(key: "NOTCH-7K2Q-M9XD-4TPA-B3VE-H8RW")
try await sesame.startTrial()
try await sesame.deactivate()                          // frees this machine's seat
```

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

Ask Claude Code, Cursor or Codex to "add paid licensing with Sésame": the [MCP server](https://sesamekeys.dev/docs/agents) creates the product and price, and the integration guide gives the exact values for your app.

## Tests

```sh
./test.sh      # unit tests (Swift Testing, no Xcode needed)
```

The end-to-end tests (`EndToEndTests`) only run when `SESAME_E2E_API`, `SESAME_E2E_PRODUCT`, `SESAME_E2E_PK` and `SESAME_E2E_KEY` point to a Sésame API and a test license.
