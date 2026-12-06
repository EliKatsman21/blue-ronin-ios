// The iPhone shell's own checks (node:test, no packages): run with `npm test` in this folder; the main repo runs them
// too (tests/unit/ios-shell.test.mjs). They pin what review, signing and the web app depend on.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync, readdirSync, statSync, existsSync } from "node:fs";
import { join, dirname, resolve, relative, sep } from "node:path";
import { fileURLToPath } from "node:url";

const DIR = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const read = p => readFileSync(join(DIR, p), "utf8");
const APP = "native/App/App/";
/* the value element right after <key>k</key> (string, array or true/false), as text; null when the key is absent */
const plistKey = (xml, k) => {
  const i = xml.indexOf(`<key>${k}</key>`); if (i < 0) return null;
  const rest = xml.slice(i + k.length + 11).trimStart();
  const m = rest.match(/^<(true|false)\/>/) || rest.match(/^<string>[\s\S]*?<\/string>/) || rest.match(/^<array>[\s\S]*?<\/array>/) || rest.match(/^<array\/>/);
  return m ? m[0] : null;
};

test("self-contained: only Capacitor packages, and no path leaves this folder", () => {
  const pkg = JSON.parse(read("package.json"));
  for (const d of [...Object.keys(pkg.dependencies || {}), ...Object.keys(pkg.devDependencies || {})]) assert.match(d, /^@capacitor\//, d);
  for (const v of Object.values({ ...pkg.dependencies, ...pkg.devDependencies })) assert.match(v, /^8\.\d+\.\d+$/, "Capacitor 8, exact versions");
  const spm = read("native/App/CapApp-SPM/Package.swift");
  for (const [, p] of spm.matchAll(/path: "([^"]+)"/g)) {
    const abs = resolve(DIR, "native/App/CapApp-SPM", p);
    assert.ok(!relative(DIR, abs).startsWith(".."), `${p} stays inside the shell folder`);
  }
  assert.doesNotMatch(read("codemagic.yaml") + read("capacitor.config.json"), /\.\.\/(site|netlify|tests|media)\b/);
});

test("loads https://blueronin.app with the bundled offline screen, inside App-Bound Domains", () => {
  const c = JSON.parse(read("capacitor.config.json"));
  assert.equal(c.appId, "app.blueronin.navigator"); assert.equal(c.appName, "Blue Ronin");
  assert.equal(c.server.url, "https://blueronin.app"); assert.equal(c.server.errorPath, "offline.html");
  assert.equal(c.server.cleartext, undefined); assert.equal(c.server.allowNavigation, undefined);
  assert.equal(c.ios.limitsNavigationsToAppBoundDomains, true);
  const plist = read(APP + "Info.plist");
  assert.match(plistKey(plist, "WKAppBoundDomains"), /<string>blueronin\.app<\/string>\s*<string>localhost<\/string>/);
  const off = read("www/" + c.server.errorPath);
  assert.match(off, /<html lang="he" dir="rtl">/); assert.match(off, /אין חיבור/); assert.match(off, /tel:101/);
  for (const [, u] of off.matchAll(/(?:src|href)="([^"]+)"/g)) assert.match(u, /^tel:\d+$/, `offline page loads nothing: ${u}`);
  assert.match(off, /location\.replace\(HOME\)/);
});

test("Info.plist: Hebrew, encryption exempt, background modes, purpose strings", () => {
  const plist = read(APP + "Info.plist");
  assert.match(plistKey(plist, "CFBundleDevelopmentRegion"), /<string>he<\/string>/);
  assert.match(plistKey(plist, "ITSAppUsesNonExemptEncryption"), /<false\/>/);
  const modes = plistKey(plist, "UIBackgroundModes");
  assert.equal(modes.replace(/\s+/g, ""), "<array><string>location</string></array>", "location only (M3: no silent-push mode)");
  assert.equal(plistKey(plist, "NSLocationAlwaysAndWhenInUseUsageDescription"), null, "never Always");
  const he = read(APP + "he.lproj/InfoPlist.strings");
  /* NSSpeechRecognitionUsageDescription: the web app's voice search uses webkitSpeechRecognition, which WKWebView runs
     on iOS speech recognition; without the purpose string iOS ends the app the moment the rider taps the microphone */
  for (const k of ["NSLocationWhenInUseUsageDescription", "NSCameraUsageDescription", "NSMicrophoneUsageDescription", "NSMotionUsageDescription", "NSPhotoLibraryAddUsageDescription", "NSSpeechRecognitionUsageDescription"]) {
    assert.ok(plistKey(plist, k), `${k} in Info.plist`);
    assert.match(he, new RegExp(`"${k}" = "[^"]*[\\u0590-\\u05FF][^"]*";`), `${k} in Hebrew`);
  }
  assert.match(he, /"NSLocationWhenInUseUsageDescription" = "[^"]*רק במצב רכיבה[^"]*כשהמסך נעול[^"]*";/, "M3: says the locked-screen use is ride mode only");
});

test("Xcode project: bundle ID, team, iPhone only, iOS 16, entitlements, Hebrew region, our Swift files", () => {
  const p = read("native/App/App.xcodeproj/project.pbxproj");
  const all = k => [...p.matchAll(new RegExp(`${k} = ([^;]+);`, "g"))].map(m => m[1]);
  assert.deepEqual([...new Set(all("PRODUCT_BUNDLE_IDENTIFIER"))], ["app.blueronin.navigator"]);
  assert.deepEqual([...new Set(all("DEVELOPMENT_TEAM"))], ["5L68QR9WG8"]);
  assert.deepEqual([...new Set(all("TARGETED_DEVICE_FAMILY"))], ["1"]);
  assert.deepEqual([...new Set(all("IPHONEOS_DEPLOYMENT_TARGET"))], ["16.0"]);
  assert.deepEqual([...new Set(all("CODE_SIGN_ENTITLEMENTS"))], ["App/App.entitlements"]);
  assert.match(p, /developmentRegion = he;/);
  for (const f of ["BRNBridgeViewController.swift in Sources", "BRNNativePlugin.swift in Sources", "PrivacyInfo.xcprivacy in Resources", "InfoPlist.strings in Resources"])
    assert.ok(p.split(f).length - 1 >= 2, `${f} is a build file and in its phase`);
  const ent = read(APP + "App.entitlements");
  assert.match(ent, /<string>applinks:blueronin\.app<\/string>/); assert.match(ent, /<key>aps-environment<\/key>/);
  // L10: one bridge view controller, made in code by the scene delegate; no storyboard makes a second one
  assert.match(read(APP + "SceneDelegate.swift"), /window\?\.rootViewController = BRNBridgeViewController\(\)/);
  const plist = read(APP + "Info.plist");
  assert.equal(plistKey(plist, "UISceneStoryboardFile"), null); assert.equal(plistKey(plist, "UIMainStoryboardFile"), null);
  assert.doesNotMatch(p, /Main\.storyboard/); assert.ok(!existsSync(join(DIR, APP, "Base.lproj/Main.storyboard")));
  assert.match(plistKey(plist, "UILaunchStoryboardName"), /LaunchScreen/, "the launch screen is not a view controller of the app");
  assert.match(read(APP + "PrivacyInfo.xcprivacy"), /<key>NSPrivacyTracking<\/key>\s*<false\/>/);
});

test("Swift: the plugin's JS name and methods are the ones site/native.js calls", () => {
  const sw = read(APP + "BRNNativePlugin.swift");
  assert.match(sw, /jsName = "BRNNative"/);
  for (const m of ["getCurrentPosition", "watchPosition", "clearWatch", "setRide", "reset", "locationState", "openSettings", "openOutside", "shareFile"]) {
    assert.match(sw, new RegExp(`name: "${m}"`), m); assert.match(sw, new RegExp(`@objc func ${m}\\(_ call: CAPPluginCall\\)`), m + " is implemented");
  }
  assert.match(sw, /name: "watchPosition", returnType: CAPPluginReturnCallback/);
  assert.doesNotMatch(sw, /requestAlwaysAuthorization/, "When In Use only");
});

test("H1: background location ends with ride mode: reset, heartbeat, new document, dead web process", () => {
  const sw = read(APP + "BRNNativePlugin.swift"), vc = read(APP + "BRNBridgeViewController.swift");
  const fn = (src, sig) => { const i = src.indexOf(sig); assert.ok(i >= 0, sig); return src.slice(i, src.indexOf("\n    }\n", i)); };
  const apply = fn(sw, "private func applyRide(_ on: Bool)");
  assert.match(apply, /allowsBackgroundLocationUpdates = on/); assert.match(apply, /showsBackgroundLocationIndicator = on/);
  assert.equal((sw.match(/allowsBackgroundLocationUpdates = /g) || []).length, 1, "set in one place only");
  const reset = fn(sw, "func resetAll()");
  assert.match(reset, /applyRide\(false\)/); assert.match(reset, /pending\.removeAll\(\)/); assert.match(reset, /watches\.removeAll\(\)/); assert.match(reset, /releaseCall/); assert.match(reset, /stop\(\)/);
  assert.match(sw, /static let rideHeartbeatLimit: TimeInterval = 5 \* 60/);
  assert.match(fn(sw, "private func checkBeat()"), /riding && Date\(\)\.timeIntervalSince\(lastBeat\) > BRNNativePlugin\.rideHeartbeatLimit \{ applyRide\(false\) \}/);
  assert.match(fn(sw, "@objc func setRide("), /if on \{ self\.lastBeat = Date\(\) \}/);
  // N2: a new document resets at commit; a main-frame load that fails before committing resets too
  assert.match(fn(vc, "didCommit navigation: WKNavigation!) {"), /plugin\?\.resetAll\(\)/);
  assert.match(fn(vc, "didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {"), /plugin\?\.resetAll\(\)[\s\S]*didFailProvisionalNavigation: navigation, withError: error/);
  assert.doesNotMatch(vc, /func webView\(_ webView: WKWebView, didStartProvisionalNavigation/, "N2: not at the start of a load");
  // a cancelled load (-999) or one handed to the system (WebKit 102) keeps the page: no reset, no error screen
  const fail = fn(vc, "didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {");
  assert.match(fail, /if \(e\.domain == NSURLErrorDomain && e\.code == NSURLErrorCancelled\) \|\| \(e\.domain == "WebKitErrorDomain" && e\.code == 102\) \{ return \}/);
  assert.ok(fail.indexOf("{ return }") < fail.indexOf("plugin?.resetAll()"));
  assert.match(fn(vc, "func webViewWebContentProcessDidTerminate("), /plugin\?\.resetAll\(\)/);
  assert.match(vc, /webView\.navigationDelegate = proxy/);
});

test("L1 and L2: exact origin for navigation; camera and microphone only on the app's page", () => {
  const sw = read(APP + "BRNNativePlugin.swift"), vc = read(APP + "BRNBridgeViewController.swift");
  assert.match(vc, /c\.scheme\?\.lowercased\(\) == "https" && c\.host\?\.lowercased\(\) == host\s*&& c\.user == nil && c\.password == nil && \(c\.port == nil \|\| c\.port == 443\)/);
  assert.doesNotMatch(vc + sw, /hasPrefix|starts\(with/, "no prefix comparison of origins");
  assert.match(sw, /override public func shouldOverrideLoad\(_ navigationAction: WKNavigationAction\) -> NSNumber\?/);
  assert.match(sw, /if BRNOrigin\.isOurs\(url\) \|\| BRNOrigin\.isLocal\(url\) \|\| url\.absoluteString == "about:blank" \{ return nil \}/);
  assert.match(sw, /return true\n    \}/, "anything else is cancelled here");
  assert.match(vc, /origin\.protocol == "https" && origin\.host == host/);
  assert.match(vc, /requestMediaCapturePermissionFor[\s\S]*?decisionHandler\(BRNOrigin\.isOurs\(origin\) && BRNOrigin\.isAppPage\(frame\) \? \.grant : \.prompt\)/);
  assert.match(vc, /static func isAppPage[\s\S]*?frame\.isMainFrame[\s\S]*?path == "\/" \|\| path\.isEmpty/);
  assert.match(vc, /requestDeviceOrientationAndMotionPermissionFor[\s\S]*?BRNOrigin\.isOurs\(origin\) && frame\.isMainFrame \? \.grant : \.prompt/);
  // the look-alikes the rule is for: their host is never blueronin.app (WHATWG URL here; Foundation's URLComponents
  // splits user info and host the same way)
  for (const u of ["https://blueronin.app.evil.example/", "https://blueronin.app@evil.example/", "https://evil.example/?u=https://blueronin.app", "https://blueronin.app:8443/"]) {
    const x = new URL(u); assert.ok(!(x.protocol === "https:" && x.hostname === "blueronin.app" && !x.username && !x.password && !x.port), u);
  }
});

test("L8: the Capacitor CLI uses tar 8 or later", () => {
  const pkg = JSON.parse(read("package.json"));
  assert.match(pkg.overrides && pkg.overrides.tar || "", /^\^?8\./);
  const lock = JSON.parse(read("package-lock.json")), t = lock.packages["node_modules/tar"];
  assert.ok(t && +t.version.split(".")[0] >= 8, "lock has tar " + (t && t.version));
});

test("App Store icon: 1024x1024 PNG without alpha; launch image is ours, not Capacitor's", () => {
  const png = readFileSync(join(DIR, APP, "Assets.xcassets/AppIcon.appiconset/AppIcon-512@2x.png"));
  assert.equal(png.toString("latin1", 1, 4), "PNG");
  assert.equal(png.readUInt32BE(16), 1024); assert.equal(png.readUInt32BE(20), 1024);
  assert.equal(png[25], 2, "colour type 2 = RGB, no alpha channel");
  const splash = readFileSync(join(DIR, APP, "Assets.xcassets/Splash.imageset/splash-2732x2732.png"));
  assert.equal(splash.readUInt32BE(16), 2732); assert.equal(splash[25], 2);
});

test("no secrets and no signing files in the shell", () => {
  const walk = d => readdirSync(d).flatMap(n => { if (n === "node_modules" || n === ".git") return []; const f = join(d, n); return statSync(f).isDirectory() ? walk(f) : [f]; });
  for (const f of walk(DIR)) {
    assert.doesNotMatch(f, /\.(p8|p12|mobileprovision|cer|jks)$/, f);
    if (/\.(png|jpg)$/.test(f)) continue;
    const t = readFileSync(f, "utf8");
    assert.doesNotMatch(t, /-----BEGIN (EC |RSA )?PRIVATE KEY-----/, relative(DIR, f));
  }
  assert.ok(existsSync(join(DIR, "codemagic.yaml")));
});

test("N1: missed ride renewals count only while the app is on screen; the count restarts on active and background", () => {
  const sw = read(APP + "BRNNativePlugin.swift");
  const fn = sig => { const i = sw.indexOf(sig); assert.ok(i >= 0, sig); return sw.slice(i, sw.indexOf("\n    }\n", i)); };
  const beat = fn("private func checkBeat()");
  assert.match(beat, /^[^]*guard UIApplication\.shared\.applicationState == \.active else \{ return \}[^]*applyRide\(false\)/, "the state check comes before the cut");
  const watch = fn("private func watchAppState()");
  assert.match(watch, /UIApplication\.didBecomeActiveNotification/); assert.match(watch, /UIApplication\.didEnterBackgroundNotification/);
  assert.match(watch, /self\?\.lastBeat = Date\(\)/); assert.match(watch, /guard appStateObservers\.isEmpty/, "observed once");
  assert.match(fn("private func applyRide(_ on: Bool)"), /if on \{\s*watchAppState\(\)/);
});

test("shareFile: a safe name in a fresh temporary folder, bounded size, the folder removed, one answer", () => {
  const sw = read(APP + "BRNNativePlugin.swift");
  const i = sw.indexOf("@objc func shareFile("), share = sw.slice(i, sw.indexOf("static func safeFileName", i));
  assert.match(share, /b64\.utf8\.count <= BRNNativePlugin\.shareMaxBase64/);
  assert.match(sw, /static let shareMaxBase64 = 20 \* 1024 \* 1024/, "about 15 MB of file");
  assert.match(share, /let nameExt = \(name as NSString\)\.pathExtension\.lowercased\(\)/);
  assert.match(share, /guard let ext = fallback \?\? BRNNativePlugin\.shareTypes\[mime\], nameExt == ext else \{\s*call\.reject/);
  // N-6: no MIME type at all: a recording by its extension, audio only
  assert.match(share, /let fallback = mime\.isEmpty && BRNNativePlugin\.shareAudioExts\.contains\(nameExt\) \? nameExt : nil/);
  assert.match(sw, /static let shareAudioExts: Set<String> = \["m4a", "ogg", "webm"\]/);
  const types = sw.slice(sw.indexOf("static let shareTypes"), sw.indexOf("\n    ]", sw.indexOf("static let shareTypes")));
  assert.deepEqual([...types.matchAll(/"([a-z0-9/-]+)": "([a-z0-9]+)"/g)].map(m => m[2]).sort(), ["jpg", "json", "m4a", "m4a", "ogg", "png", "webm"]);
  assert.match(share, /options: \[\.atomic, \.completeFileProtection\]/);
  assert.match(sw, /override public func load\(\) \{\s*BRNNativePlugin\.removeShareFolders\(\)/, "leftovers removed at load");
  assert.match(sw, /static func removeShareFolders\(\)[\s\S]*?n\.prefix\(10\) == "brn-share-"/);
  assert.match(share, /BRNNativePlugin\.safeFileName\(/);
  assert.match(share, /temporaryDirectory\.appendingPathComponent\("brn-share-" \+ UUID\(\)\.uuidString/);
  assert.match(share, /completionWithItemsHandler = \{[\s\S]*?removeItem\(at: dir\)[\s\S]*?if answered \{ return \}/);
  assert.match(share, /popoverPresentationController/, "iPad: a source view, or UIKit throws");
  const safe = sw.slice(sw.indexOf("static func safeFileName"));
  assert.match(safe, /split\(separator: "\/"\)\.last/); assert.match(safe, /while s\.first == "\."/); assert.match(safe, /prefix\(80\)/);
  assert.match(safe, /CharacterSet\(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_\."\)/);
  const out = sw.slice(sw.indexOf("@objc func openOutside("), sw.indexOf("// MARK: - Files"));
  assert.match(out, /BRNNativePlugin\.outsideAllowed\(url\)/);
  assert.match(out, /guard UIApplication\.shared\.applicationState == \.active else \{ call\.reject/, "only from a tap, with the app on screen");
  const allowed = sw.slice(sw.indexOf("static func outsideAllowed"), sw.indexOf("// MARK: - Files"));
  assert.match(allowed, /c\.scheme\?\.lowercased\(\) == "https",\s*c\.user == nil, c\.password == nil, c\.port == nil/);
  assert.match(allowed, /case "blueronin\.app": return !path\.isEmpty && path != "\/"/);
  assert.match(allowed, /case "maps\.google\.com", "maps\.apple\.com": return true/);
  assert.match(allowed, /case "www\.google\.com": return path\.split\(separator: "\/", omittingEmptySubsequences: false\)\.dropFirst\(\)\.first == "maps"/);
  assert.match(allowed, /default: return false/);
});

test("a 12-hour backstop on ride mode, counted from when the ride started, on screen or not", () => {
  const sw = read(APP + "BRNNativePlugin.swift");
  assert.match(sw, /static let rideMaxLength: TimeInterval = 12 \* 60 \* 60/);
  assert.match(sw, /if on && !riding \{ rideStart = Date\(\) \}/, "a renewal does not move the start");
  const beat = sw.slice(sw.indexOf("private func checkBeat()"));
  assert.ok(beat.indexOf("rideMaxLength") < beat.indexOf("applicationState == .active"), "the backstop also runs in the background");
  assert.match(beat, /rideMaxLength \{\s*rideCapped = true\s*applyRide\(false\)\s*notifyListeners\("rideEnded", data: \["reason": "max"\]\)/, "N-5: the page is told");
  assert.match(sw, /if on && self\.rideCapped \{ call\.resolve\(\["on": false, "capped": true\]\); return \}/, "renewals cannot undo it, and hear why");
  assert.match(sw, /if !on \{ self\.rideCapped = false \}/); assert.match(sw, /func resetAll\(\) \{\s*rideCapped = false/, "a new ride after a stop or a reset works");
});

test("M-2: Time Sensitive notifications for SOS alerts", () => {
  const ent = read(APP + "App.entitlements");
  assert.match(ent, /<key>com\.apple\.developer\.usernotifications\.time-sensitive<\/key>\s*<true\/>/);
});
