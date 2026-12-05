# Blue Ronin: the iPhone app shell

A Capacitor 8 iOS app that opens https://blueronin.app full screen, like the Android TWA does: every web release
reaches iPhone riders with no new store build. The shell adds what the web cannot do on an iPhone. Issue #15.

This folder is self-contained: its own `package.json`, no file outside it is used at build time, no secret in it.
It can be copied alone into its own repo (the Codemagic repo `EliKatsman21/blue-ronin-ios`), where it is the root.

## How it works

| Part | Where | What |
|---|---|---|
| Loading | `capacitor.config.json` | `server.url` = https://blueronin.app. The site's own origin, storage, service worker and `/api` calls (no CORS). |
| Offline screen | `www/offline.html` (`server.errorPath`) | Hebrew, RTL, brand colours, "לנסות שוב", emergency numbers. Shown when the site cannot load (the first start without a connection; later starts are served by the site's service worker). |
| Allowed origins | `Info.plist` `WKAppBoundDomains` + `limitsNavigationsToAppBoundDomains` | Only blueronin.app (and `localhost`, the bundled pages) load inside the app; every other link opens outside it. App-Bound Domains are also what lets the service worker run in WKWebView. |
| Bridge | `site/native.js` in the main repo (served by the site) | Detects the shell (`window.Capacitor.isNativePlatform()` and platform `ios`) and sets `window.BRN_NATIVE`; in a browser it is `null` and nothing changes. |
| Location | `BRNNativePlugin.swift` | `navigator.geolocation` is replaced by one `CLLocationManager`: iOS asks once per app ("When In Use" only, never "Always"). In ride mode (`setRide`) updates continue with the screen locked (`UIBackgroundModes` location, blue status-bar pill); off again when the ride ends. |
| Camera, microphone, motion | `BRNBridgeViewController.swift` | After iOS's one app-level question, https://blueronin.app gets them without the per-visit web prompt. Any other origin gets the normal prompt. |
| Universal Links | `App.entitlements` `applinks:blueronin.app` + `@capacitor/app` | A tapped `https://blueronin.app/#group=…` (also `#xfer=`, `#guard=`, `#to=`, `?c=`, `?r=`) opens the app on that address, so the web app's own handlers run. During a ride the link waits for the stop. The site serves `/.well-known/apple-app-site-association`. |
| Push | `@capacitor/push-notifications` + `AppDelegate.swift` | Registers with APNs only after the rider taps "הפעלת התראות" in the web app; the token goes to `/api/apns`. The server sends only when its `APNS_*` env vars are set. |
| Payments | `BRN_NATIVE.noOutsidePay` | Inside the app the web paywall shows no trial, founder-price reservation or code (App Store 3.1.1 / 3.1.3). Pro through In-App Purchase is a later step. |
| Icon, launch | `Assets.xcassets`, `scripts/make_icon.py` | 1024 px icon without alpha and the launch image, drawn from the brand vectors. |

Settings: bundle ID `app.blueronin.navigator`, name "Blue Ronin", Team ID `5L68QR9WG8`, iPhone only
(`TARGETED_DEVICE_FAMILY = 1`), iOS 16+, development region `he`, Swift Package Manager (no CocoaPods),
`ITSAppUsesNonExemptEncryption` = false, `PrivacyInfo.xcprivacy` (no tracking; no required-reason API is used).

## Changing it

- `npm ci`, then `npx cap sync ios` after any change to `capacitor.config.json`, `www/` or the packages. Sync rewrites
  `native/App/CapApp-SPM/Package.swift` and the ignored generated files; never edit those by hand.
- `npm test`: the shell's checks (Info.plist keys, project settings, icon, no secrets). The main repo runs them too.
- `python3 scripts/make_icon.py` redraws the icon and the launch image (needs `rsvg-convert` and Pillow).
- The web side of the bridge is `site/native.js` in the main repo; its tests are `tests/unit/native-bridge.test.mjs`.

## Building on Codemagic (no Mac needed)

`codemagic.yaml` (in this folder, so at the root of the shell repo) has one workflow, `ios-testflight`: Mac mini M2,
`npm ci`, `cap sync`, automatic signing through the App Store Connect integration, build number = latest TestFlight
build + 1, IPA uploaded to App Store Connect. It goes to internal testers only: no Beta App Review, no external group,
no App Store submission. It runs on every push to `main` (Markdown-only changes skipped) and by hand.

### What Eli sets up once

In the Apple Developer site (developer.apple.com → Certificates, Identifiers & Profiles):
1. Identifiers → `+` → App IDs → App: description "Blue Ronin", Bundle ID **explicit** `app.blueronin.navigator`.
   Capabilities: tick **Associated Domains** and **Push Notifications**. Save.

In App Store Connect (appstoreconnect.apple.com):
2. Apps → `+` → New App: platform iOS, name "Blue Ronin · ניווט לרוכבים" (or another, 30 characters at most),
   primary language Hebrew, bundle ID `app.blueronin.navigator`, SKU e.g. `blueronin-ios`, full access.
3. App Information → copy the **Apple ID** (a number). It goes into `codemagic.yaml` → `APP_STORE_APPLE_ID`
   (not a secret; Shogun can put it in).
4. Users and Access → Integrations → App Store Connect API → Team Keys → `+`: name "Codemagic", access
   **App Manager**. Download the `.p8` file (only once), and note the **Issuer ID** and the **Key ID**. The file stays
   with Eli and in Codemagic only: never in git, chat or a note.
5. TestFlight → Internal Testing → `+` group "Eli": add his own Apple account, and keep "Enable automatic
   distribution" on, so every uploaded build reaches his iPhone.

In Codemagic (codemagic.io):
6. Sign up with GitHub and add the repo `EliKatsman21/blue-ronin-ios` (the public shell repo only).
7. Team settings → Integrations → Developer Portal → Connect: **App Store Connect API key name `BRN ASC key`**
   (exactly this, it is what `codemagic.yaml` names), Issuer ID, Key ID, and the `.p8` file.
8. Team settings → codemagic.yaml settings → Code signing identities:
   - iOS certificates → Generate certificate → type **Apple Distribution**, using the `BRN ASC key` integration
     (or upload an existing one with its password). Give it a reference name, e.g. `brn-distribution`.
   - iOS provisioning profiles → Fetch profiles → choose the **App Store** profile for `app.blueronin.navigator`
     (create it in the Developer site first if the list is empty: Profiles → `+` → App Store Connect → the App ID →
     the distribution certificate).
9. Start the workflow `ios-testflight` by hand the first time (Start new build → branch `main`). About 10–15 minutes.
10. On the iPhone: install **TestFlight** from the App Store, sign in with the same Apple account, and install
    Blue Ronin when the build appears (Apple's processing takes a few minutes to an hour). The export-compliance
    question does not come up (`ITSAppUsesNonExemptEncryption` = false).

Push (later, when Eli says so): Apple Developer → Keys → `+` → **Apple Push Notifications service (APNs)** →
download the `.p8`. Netlify env vars (production rebuild after): `APNS_KEY_ID` (the key's ID), `APNS_TEAM_ID`
= `5L68QR9WG8`, `APNS_KEY_P8` (the file's whole text), `APNS_TOPIC` = `app.blueronin.navigator`. Leave `APNS_ENV`
unset (production: TestFlight and the App Store use it).

## What has not been checked without a Mac and an iPhone

Nothing in this folder has been compiled or run. The project was generated by the Capacitor 8.6.3 CLI on Linux and
edited by hand; its files parse (pbxproj, plists) and its settings are tested, but the first Codemagic build is the
first compile. To check on the first TestFlight build:
- it builds and signs (Swift: `BRNNativePlugin`, `BRNBridgeViewController`; the entitlements against the profile);
- the site loads; airplane mode on a fresh install shows the offline screen and "לנסות שוב" works;
- the second start offline opens the app from the service worker (App-Bound Domains);
- location is asked once, by iOS, in Hebrew; not again after a restart; ride mode keeps the fix with the screen
  locked (the blue pill) and stops it after the ride;
- the camera and microphone in reports and memories, and the motion question for fall detection, ask once;
- a WhatsApp group link (`https://blueronin.app/#group=…`) opens the app and the join sheet (needs the AASA file
  live, which ships with the next web release; Apple's CDN can take up to a day);
- notifications: "הפעלת התראות" shows the iOS prompt; `/api/apns` answers 503 until the `APNS_*` env vars are set;
- the paywall shows no trial, reservation or code.

## Fall detection

Fall detection stays in the web app in 1.0 (`devicemotion`, armed in ride mode). It works while the app is on screen,
as today. A native CoreMotion detector that keeps working with the screen locked needs the SOS send in native code too
(the countdown and `/api/sos/alert` run in JavaScript, which iOS may suspend in the background), and it cannot be tested
without a device. It is the first native item for 1.1, with the Live Activity.

## Known gaps for later

- Emergency contacts (guardians) still subscribe with web push, which a WKWebView is not expected to have, so in the
  app the "קיבלתי הזמנה מרוכב" confirm will most likely say notifications are not supported (check on the device).
  Needs an APNs path in `/api/sos/join`. Riders' own SOS sending is not affected.
- The "send a test notification" button is not shown in the app (the test endpoint knows web subscriptions only).
- Moving a rider's data from Safari / the home-screen web app into the app uses the existing transfer code
  (`#xfer=`); the texts still speak of Safari.
- Pro through In-App Purchase (plan section 5).
- Capacitor 9.0 was released on 2026-11-30; this shell stays on 8.6.3 (the plan's version, mature) until 9 has a
  few point releases.
