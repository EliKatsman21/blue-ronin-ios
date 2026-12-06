import Foundation
import UIKit
import CoreLocation
import WebKit
import Capacitor

/// "BRNNative": what the web app (site/native.js) needs from the phone and the web view cannot give.
///
/// Location. In WKWebView, navigator.geolocation asks "blueronin.app would like to use your location" again on every
/// launch and stops when the screen locks. site/native.js replaces navigator.geolocation in the shell with these calls,
/// so iOS asks once per app (NSLocationWhenInUseUsageDescription) and a ride keeps its position with the screen
/// locked: setRide({on:true}) turns on background updates (UIBackgroundModes "location", the blue status-bar pill),
/// setRide({on:false}) turns them off. Only "When In Use" is ever requested; never "Always".
///
/// Methods
///   info() -> { shell: "ios", version, build }
///   locationState() -> { state: "granted" | "denied" | "prompt" }   (also an event "locationState" on every change)
///   getCurrentPosition({ enableHighAccuracy }) -> Position           (the next fix; timeouts are kept in JS)
///   watchPosition({ enableHighAccuracy }, cb) -> callbackId          (cb(Position) or cb(null, { code, message }))
///   clearWatch({ id })
///   setRide({ on })                                                 (renewed every 60 s by the page while riding)
///   reset()                                                         (no ride, no watches: the page calls it at start)
///   openSettings()                                                  (this app's page in Settings)
///   openOutside({ url })                                            (an https page in Safari or its own app; a tapped
///                                                                    SOS notification's live map, a maps link)
///   shareFile({ name, data, mime, text }) -> { completed }          (a file from the page, base64, to the iOS share
///                                                                    sheet: "Save to Files", Photos, WhatsApp...;
///                                                                    completed = the rider finished an action)
/// Position = { timestamp, coords: { latitude, longitude, accuracy, altitude, altitudeAccuracy, heading, speed } },
/// with null for what the phone does not know (speed and heading < 0, vertical accuracy < 0).
/// Error codes follow the web: 1 permission denied, 2 position unavailable.
///
/// Background location can never outlive ride mode (security review 2026-12-05, H1):
/// - the page calls reset() at every start, so a ride left on by a page that went away ends;
/// - the view controller calls resetAll() when the main frame starts loading another document and when the web
///   content process dies (BRNBridgeViewController);
/// - heartbeat: while riding, the page renews setRide({on:true}) every 60 s; after rideHeartbeatLimit (5 min) without
///   one, ride mode ends here by itself (background updates off). Missed renewals count only while the app is on screen
///   (N1, security review 2026-12-06): iOS throttles or suspends a page's timers in the background, so a ride with the
///   screen locked would otherwise lose its location exactly when it is needed. A page that went away in the
///   background is covered by the two resets above.
///
/// Fall detection stays in the web app (devicemotion) in 1.0: see ios/README.md "Fall detection".
@objc(BRNNativePlugin)
public class BRNNativePlugin: CAPPlugin, CAPBridgedPlugin, CLLocationManagerDelegate {
    public let identifier = "BRNNativePlugin"
    public let jsName = "BRNNative"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "info", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "locationState", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getCurrentPosition", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "watchPosition", returnType: CAPPluginReturnCallback),
        CAPPluginMethod(name: "clearWatch", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setRide", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "reset", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "openSettings", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "openOutside", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "shareFile", returnType: CAPPluginReturnPromise)
    ]

    // All state below is touched on the main thread only (the location manager delivers there).
    private var manager: CLLocationManager?
    private var watches: [String: (call: CAPPluginCall, high: Bool)] = [:]
    private var pending: [(call: CAPPluginCall, high: Bool)] = []
    private var riding = false
    private var updating = false
    private var lastBeat = Date.distantPast
    private var rideStart = Date.distantPast
    /// set when the 12-hour backstop ended a ride: renewals are ignored until the page ends the ride or resets
    private var rideCapped = false
    private var cleanedShares = false
    private var beatTimer: Timer?
    private var appStateObservers: [NSObjectProtocol] = []
    static let rideHeartbeatLimit: TimeInterval = 5 * 60
    /// a backstop: no ride keeps background location longer than this, heartbeat or not (security review 2026-12-06)
    static let rideMaxLength: TimeInterval = 12 * 60 * 60
    /// the largest file shareFile takes: about 15 MB of file, as base64 (UTF-8 bytes)
    static let shareMaxBase64 = 20 * 1024 * 1024
    /// the only files the page can hand to the share sheet: MIME type (without parameters) -> the one extension allowed
    static let shareTypes: [String: String] = [
        "application/json": "json", "image/jpeg": "jpg", "image/png": "png",
        "audio/mp4": "m4a", "audio/x-m4a": "m4a", "audio/webm": "webm", "audio/ogg": "ogg"
    ]
    /// N-6: with no MIME type at all, these extensions (recordings) are still accepted
    static let shareAudioExts: Set<String> = ["m4a", "ogg", "webm"]

    override public func load() {
        BRNNativePlugin.removeShareFolders()
        cleanedShares = true
    }

    // MARK: - JS methods

    @objc func info(_ call: CAPPluginCall) {
        let info = Bundle.main.infoDictionary ?? [:]
        call.resolve([
            "shell": "ios",
            "version": info["CFBundleShortVersionString"] as? String ?? "",
            "build": info["CFBundleVersion"] as? String ?? ""
        ])
    }

    @objc func locationState(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            call.resolve(["state": self.stateWord(self.ensureManager().authorizationStatus)])
        }
    }

    @objc func getCurrentPosition(_ call: CAPPluginCall) {
        let high = call.getBool("enableHighAccuracy", false)
        DispatchQueue.main.async {
            self.pending.append((call, high))
            self.refresh()
        }
    }

    @objc func watchPosition(_ call: CAPPluginCall) {
        let high = call.getBool("enableHighAccuracy", false)
        call.keepAlive = true
        DispatchQueue.main.async {
            self.watches[call.callbackId] = (call, high)
            self.refresh()
        }
    }

    @objc func clearWatch(_ call: CAPPluginCall) {
        guard let id = call.getString("id") else { call.reject("missing id"); return }
        DispatchQueue.main.async {
            if let w = self.watches.removeValue(forKey: id) { self.bridge?.releaseCall(w.call) }
            self.refresh()
            call.resolve()
        }
    }

    @objc func setRide(_ call: CAPPluginCall) {
        let on = call.getBool("on", false)
        DispatchQueue.main.async {
            if !on { self.rideCapped = false }
            // a page that renews forever cannot undo the backstop; it hears why (N-5: site/native.js tells app.js)
            if on && self.rideCapped { call.resolve(["on": false, "capped": true]); return }
            if on { self.lastBeat = Date() }
            self.applyRide(on)
            call.resolve(["on": on])
        }
    }

    @objc func reset(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            self.resetAll()
            call.resolve()
        }
    }

    /// No ride, no background updates, no pending request, no watch. Main thread.
    func resetAll() {
        rideCapped = false
        applyRide(false)
        let err: [String: Any] = ["code": 2, "message": "reset"]
        for p in pending { p.call.reject("reset", "2", nil, err) }
        pending.removeAll()
        for w in watches.values { bridge?.releaseCall(w.call) }
        watches.removeAll()
        stop()
    }

    /// Ride mode on or off: background updates only while on, and the heartbeat watch with it. Main thread.
    private func applyRide(_ on: Bool) {
        if on && !riding { rideStart = Date() }
        riding = on
        let m = ensureManager()
        // Background updates need UIBackgroundModes "location" (Info.plist) and a fix started in the foreground.
        m.allowsBackgroundLocationUpdates = on
        m.showsBackgroundLocationIndicator = on
        m.pausesLocationUpdatesAutomatically = !on
        beatTimer?.invalidate()
        beatTimer = nil
        if on {
            watchAppState()
            let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in self?.checkBeat() }
            RunLoop.main.add(t, forMode: .common)
            beatTimer = t
        }
        refresh()
    }

    /// The page stopped renewing ride mode (closed, crashed, frozen): end it here. Only while the app is on screen
    /// (N1): in the background or locked, iOS may hold the page's timers, and that is not a dead page.
    private func checkBeat() {
        if riding && Date().timeIntervalSince(rideStart) > BRNNativePlugin.rideMaxLength {
            rideCapped = true
            applyRide(false)
            notifyListeners("rideEnded", data: ["reason": "max"]) // N-5: the page shows the rider that ride mode ended
            return
        }
        guard UIApplication.shared.applicationState == .active else { return }
        if riding && Date().timeIntervalSince(lastBeat) > BRNNativePlugin.rideHeartbeatLimit { applyRide(false) }
    }

    /// N1: the heartbeat count starts again when the app comes on screen and when it leaves, so time in the background
    /// is never counted as missed renewals; the page gets a full rideHeartbeatLimit to beat after it wakes. Main thread.
    private func watchAppState() {
        guard appStateObservers.isEmpty else { return }
        let nc = NotificationCenter.default
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.didEnterBackgroundNotification] {
            appStateObservers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.lastBeat = Date()
            })
        }
    }

    // MARK: - Navigation (L1)

    /// Capacitor asks plugins first about every navigation. A main-frame navigation stays in the app only for exactly
    /// https://blueronin.app or the shell's own bundled pages; anything else (including look-alikes such as
    /// https://blueronin.app.evil.example or https://blueronin.app@evil.example, which Capacitor's prefix check would
    /// let in) opens outside the app, like Capacitor does for every other external link. nil = Capacitor decides.
    override public func shouldOverrideLoad(_ navigationAction: WKNavigationAction) -> NSNumber? {
        let mainFrame = navigationAction.targetFrame == nil || navigationAction.targetFrame?.isMainFrame == true
        guard mainFrame, let url = navigationAction.request.url else { return nil }
        if BRNOrigin.isOurs(url) || BRNOrigin.isLocal(url) || url.absoluteString == "about:blank" { return nil }
        DispatchQueue.main.async {
            if UIApplication.shared.applicationState == .active { UIApplication.shared.open(url) }
        }
        return true
    }

    @objc func openSettings(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
            call.resolve()
        }
    }

    /// An https page outside the app's web view (Safari, or the app that owns the link): only while the app is on screen
    /// (a tap on a notification), and only the pages the server's notifications link to (outsideAllowed).
    @objc func openOutside(_ call: CAPPluginCall) {
        guard let s = call.getString("url"), let url = URL(string: s), BRNNativePlugin.outsideAllowed(url) else {
            call.reject("bad url"); return
        }
        DispatchQueue.main.async {
            guard UIApplication.shared.applicationState == .active else { call.reject("not active"); return }
            UIApplication.shared.open(url)
            call.resolve()
        }
    }

    /// https, no user info, no port; blueronin.app pages other than the app's own "/" (the live map), Google Maps,
    /// Apple Maps: the pages the server's notifications link to. site/native.js openTapped applies the same list.
    /// (No other navigation app: the site never names or links one, tests/unit/nav-inside.test.mjs.)
    static func outsideAllowed(_ url: URL) -> Bool {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false), c.scheme?.lowercased() == "https",
              c.user == nil, c.password == nil, c.port == nil, let host = c.host?.lowercased() else { return false }
        let path = c.path
        switch host {
        case "blueronin.app": return !path.isEmpty && path != "/"
        case "maps.google.com", "maps.apple.com": return true
        case "www.google.com": return path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().first == "maps"
        default: return false
        }
    }

    // MARK: - Files (saving a backup or a photo)

    /// WKWebView cancels <a download> with a blob: URL, so "save" in the web app would save nothing. The page sends the
    /// file here (base64); it is written to a fresh temporary folder under a safe name and offered in the iOS share
    /// sheet ("Save to Files", "Save Image", WhatsApp...). The folder is deleted when the sheet closes.
    /// Resolves { completed } (false = the rider closed the sheet without an action); rejects when nothing could be offered.
    @objc func shareFile(_ call: CAPPluginCall) {
        guard let b64 = call.getString("data"), !b64.isEmpty, b64.utf8.count <= BRNNativePlugin.shareMaxBase64,
              let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), !data.isEmpty else {
            call.reject("bad file"); return
        }
        let mime = (call.getString("mime") ?? "").split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        let name = BRNNativePlugin.safeFileName(call.getString("name") ?? "")
        let nameExt = (name as NSString).pathExtension.lowercased()
        // N-6: a recording whose blob has no type (some WebKit versions) is judged by its extension, audio only
        let fallback = mime.isEmpty && BRNNativePlugin.shareAudioExts.contains(nameExt) ? nameExt : nil
        guard let ext = fallback ?? BRNNativePlugin.shareTypes[mime], nameExt == ext else {
            call.reject("type not allowed"); return
        }
        let text = String((call.getString("text") ?? "").prefix(1000))
        DispatchQueue.main.async {
            if !self.cleanedShares { BRNNativePlugin.removeShareFolders(); self.cleanedShares = true }
            guard var top = self.bridge?.viewController else { call.reject("no view"); return }
            while let p = top.presentedViewController, !p.isBeingDismissed { top = p }
            let fm = FileManager.default
            let dir = fm.temporaryDirectory.appendingPathComponent("brn-share-" + UUID().uuidString, isDirectory: true)
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let file = dir.appendingPathComponent(name, isDirectory: false)
                try data.write(to: file, options: [.atomic, .completeFileProtection])
                var items: [Any] = [file]
                if !text.isEmpty { items.append(text) }
                let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
                var answered = false
                sheet.completionWithItemsHandler = { _, completed, _, _ in
                    try? fm.removeItem(at: dir)
                    if answered { return }
                    answered = true
                    call.resolve(["completed": completed])
                }
                if let pop = sheet.popoverPresentationController { // iPad (the app runs there in iPhone mode)
                    pop.sourceView = top.view
                    pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 1, width: 1, height: 1)
                }
                top.present(sheet, animated: true)
            } catch {
                try? fm.removeItem(at: dir)
                call.reject("write failed")
            }
        }
    }

    /// Folders a sheet left behind (the app was ended while a sheet was open): removed at load.
    static func removeShareFolders() {
        let fm = FileManager.default, tmp = fm.temporaryDirectory
        guard let names = try? fm.contentsOfDirectory(atPath: tmp.path) else { return }
        for n in names where n.count > 10 && n.prefix(10) == "brn-share-" {
            try? fm.removeItem(at: tmp.appendingPathComponent(n, isDirectory: true))
        }
    }

    /// The last path part only, Latin letters, digits, "-", "_" and "." (anything else becomes "-"), no leading dot,
    /// at most 80 characters; "blue-ronin" when nothing is left. The page cannot write outside the temporary folder.
    static func safeFileName(_ raw: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        let last = raw.split(separator: "/").last.map(String.init) ?? ""
        let dash: Unicode.Scalar = "-"
        var s = String(String.UnicodeScalarView(last.unicodeScalars.map { allowed.contains($0) ? $0 : dash }))
        while s.first == "." { s.removeFirst() }
        s = String(s.prefix(80))
        return s.isEmpty ? "blue-ronin" : s
    }

    // MARK: - Location manager

    private func ensureManager() -> CLLocationManager {
        if let m = manager { return m }
        let m = CLLocationManager()
        m.delegate = self
        m.activityType = .otherNavigation
        m.distanceFilter = kCLDistanceFilterNone
        manager = m
        return m
    }

    /// Start, retune or stop updates for what is wanted now: one-shot requests, watches, a ride.
    private func refresh() {
        let m = ensureManager()
        let wanted = riding || !watches.isEmpty || !pending.isEmpty
        switch m.authorizationStatus {
        case .notDetermined:
            if wanted { m.requestWhenInUseAuthorization() } // the answer arrives in locationManagerDidChangeAuthorization
            return
        case .denied, .restricted:
            failAll(code: 1, message: "Location permission denied")
            stop()
            return
        default:
            break
        }
        if !wanted { stop(); return }
        let high = riding || watches.values.contains { $0.high } || pending.contains { $0.high }
        m.desiredAccuracy = riding ? kCLLocationAccuracyBestForNavigation : (high ? kCLLocationAccuracyBest : kCLLocationAccuracyHundredMeters)
        if !updating {
            m.startUpdatingLocation()
            updating = true
        }
    }

    private func stop() {
        guard updating, let m = manager else { return }
        m.stopUpdatingLocation()
        updating = false
    }

    private func failAll(code: Int, message: String) {
        let err: [String: Any] = ["code": code, "message": message]
        for p in pending { p.call.reject(message, String(code), nil, err) }
        pending.removeAll()
        // A watch stays registered, like on the web: it reports the error and resumes if the rider allows location.
        for w in watches.values { w.call.reject(message, String(code), nil, err) }
    }

    public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        notifyListeners("locationState", data: ["state": stateWord(manager.authorizationStatus)])
        refresh()
    }

    public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        let pos = position(loc)
        for p in pending { p.call.resolve(pos) }
        pending.removeAll()
        for w in watches.values { w.call.resolve(pos) }
        if !riding && watches.isEmpty { stop() }
    }

    public func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if let e = error as? CLError {
            if e.code == .locationUnknown { return } // transient: Core Location keeps trying
            if e.code == .denied { failAll(code: 1, message: "Location permission denied"); stop(); return }
        }
        failAll(code: 2, message: "Position unavailable")
    }

    private func position(_ l: CLLocation) -> [String: Any] {
        let none = NSNull()
        let coords: [String: Any] = [
            "latitude": l.coordinate.latitude,
            "longitude": l.coordinate.longitude,
            "accuracy": l.horizontalAccuracy,
            "altitude": l.verticalAccuracy >= 0 ? l.altitude : none,
            "altitudeAccuracy": l.verticalAccuracy >= 0 ? l.verticalAccuracy : none,
            "heading": l.course >= 0 ? l.course : none,
            "speed": l.speed >= 0 ? l.speed : none
        ]
        return ["timestamp": (l.timestamp.timeIntervalSince1970 * 1000).rounded(), "coords": coords]
    }

    private func stateWord(_ s: CLAuthorizationStatus) -> String {
        switch s {
        case .authorizedWhenInUse, .authorizedAlways: return "granted"
        case .denied, .restricted: return "denied"
        default: return "prompt"
        }
    }
}
