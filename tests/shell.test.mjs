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
  assert.match(modes, /<string>location<\/string>/); assert.match(modes, /<string>remote-notification<\/string>/);
  assert.equal(plistKey(plist, "NSLocationAlwaysAndWhenInUseUsageDescription"), null, "never Always");
  const he = read(APP + "he.lproj/InfoPlist.strings");
  for (const k of ["NSLocationWhenInUseUsageDescription", "NSCameraUsageDescription", "NSMicrophoneUsageDescription", "NSMotionUsageDescription", "NSPhotoLibraryAddUsageDescription"]) {
    assert.ok(plistKey(plist, k), `${k} in Info.plist`);
    assert.match(he, new RegExp(`"${k}" = "[^"]*[\\u0590-\\u05FF][^"]*";`), `${k} in Hebrew`);
  }
  assert.match(he, /"NSLocationWhenInUseUsageDescription" = "המיקום משמש לניווט, למצב רכיבה ולשליחת מיקום במצב חירום\.";/);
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
  assert.match(read(APP + "SceneDelegate.swift"), /BRNBridgeViewController\(\)/);
  assert.match(read(APP + "PrivacyInfo.xcprivacy"), /<key>NSPrivacyTracking<\/key>\s*<false\/>/);
});

test("Swift: the plugin's JS name and methods are the ones site/native.js calls; permissions only for our origin", () => {
  const sw = read(APP + "BRNNativePlugin.swift");
  assert.match(sw, /jsName = "BRNNative"/);
  for (const m of ["getCurrentPosition", "watchPosition", "clearWatch", "setRide", "locationState", "openSettings"]) assert.match(sw, new RegExp(`name: "${m}"`), m);
  assert.match(sw, /name: "watchPosition", returnType: CAPPluginReturnCallback/);
  assert.doesNotMatch(sw, /requestAlwaysAuthorization/, "When In Use only");
  assert.match(sw, /allowsBackgroundLocationUpdates = on/);
  const vc = read(APP + "BRNBridgeViewController.swift");
  assert.match(vc, /origin\.protocol == "https" && origin\.host == host/);
  assert.equal((vc.match(/BRNOrigin\.isOurs\(origin\) && frame\.isMainFrame \? \.grant : \.prompt/g) || []).length, 2);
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
