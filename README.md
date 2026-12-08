# Sesame (Swift)

Licences pour apps macOS : activation, essai, validation en ligne, vérification **hors ligne** des jetons signés (Ed25519), cache dans le Trousseau. Aucune dépendance (CryptoKit, IOKit, Security).

## Installation

Swift Package Manager, macOS 13+ : dans Xcode, File → Add Package Dependencies… → `https://github.com/Dacryoserum/sesame-swift`, produit `Sesame`. Ou dans `Package.swift` :

```swift
.package(url: "https://github.com/Dacryoserum/sesame-swift", from: "0.1.0")
```

Licence MIT.

## Utilisation

```swift
import Sesame

let sesame = Sesame(
    productID: "prod_…",
    publicKey: "pk_live_…",                       // clé publiable du produit (dashboard ou API)
    verificationKeys: ["k_…": "<x du JWKS>"]       // recommandé : GET /v1/public/products/{id}/keys
)

switch await sesame.status() {
case .licensed(let lic): unlockPro(lic.entitlements)   // lic.paymentIssue : abonnement en échec de paiement
case .trial(let daysLeft, _): showTrialBanner(daysLeft)
case .unlicensed(let reason): showLicenseWindow(reason)
}

try await sesame.activate(key: "NOTCH-7K2Q-M9XD-4TPA-B3VE-H8RW")
try await sesame.startTrial()
try await sesame.deactivate()                          // libère la place de cette machine
```

- `status()` marche hors ligne. En ligne, il renouvelle le jeton une fois par jour (`refreshInterval`) ou quand sa période hors ligne est finie.
- Les erreurs de l'API arrivent en `SesameError.api(status:code:detail:fix:)` : `code` est stable, `fix` dit quoi faire.
- Le SDK ne fait confiance qu'au **jeton signé**, jamais au JSON autour : signature, produit, émetteur et machine sont vérifiés.
- Une horloge reculée de plus d'une heure donne `.unlicensed(.clockTampered)` jusqu'à ce qu'elle soit remise à l'heure.
- Mode test : les clés `TEST-…` et `pk_test_…` sont refusées dans un build Release (`allowTestLicenses`, vrai en Debug seulement).
- Sans `verificationKeys`, les clés sont téléchargées une fois en HTTPS puis gardées dans le Trousseau (et rechargées après une rotation).

## Mises à jour (Sparkle)

Sésame sert le flux Sparkle de vos versions (publiées avec `sesame release publish`). Une licence dont les mises à jour sont terminées ne voit pas les versions sorties après : l'app continue de marcher.

```swift
import Sparkle

final class UpdaterDelegate: NSObject, SPUUpdaterDelegate {
    let sesame: Sesame
    init(sesame: Sesame) { self.sesame = sesame }
    func feedURLString(for updater: SPUUpdater) -> String? { sesame.appcastURL().absoluteString }
}

// Avant chaque vérification (le jeton change quand il est renouvelé) :
updaterController.updater.httpHeaders = sesame.updateHeaders()
```

Dans `Info.plist`, mettez la clé publique Sparkle (`SUPublicEDKey`, sortie de `generate_keys`) : Sparkle vérifie la signature EdDSA calculée par la CLI sur votre machine. Canal bêta : `sesame.appcastURL(channel: "beta")`.

## Empreinte de la machine

`SHA-256("sesame:<productID>:<IOPlatformUUID>")` : l'identifiant matériel ne quitte jamais la machine, et deux produits voient des empreintes différentes.

## Tests

```sh
./test.sh      # tests unitaires (Swift Testing, sans Xcode)
```

Les tests de bout en bout (`EndToEndTests`) ne tournent que si `SESAME_E2E_API`, `SESAME_E2E_PRODUCT`, `SESAME_E2E_PK` et `SESAME_E2E_KEY` désignent une API Sésame et une licence de test.
