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
/// Position = { timestamp, coords: { latitude, longitude, accuracy, altitude, altitudeAccuracy, heading, speed } },
/// with null for what the phone does not know (speed and heading < 0, vertical accuracy < 0).
/// Error codes follow the web: 1 permission denied, 2 position unavailable.
///
/// Background location can never outlive ride mode (security review 2026-12-05, H1):
/// - the page calls reset() at every start, so a ride left on by a page that went away ends;
/// - the view controller calls resetAll() when the main frame starts loading another document and when the web
///   content process dies (BRNBridgeViewController);
/// - heartbeat: while riding, the page renews setRide({on:true}) every 60 s; after rideHeartbeatLimit (5 min) without
///   one, ride mode ends here by itself (background updates off).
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
        CAPPluginMethod(name: "openSettings", returnType: CAPPluginReturnPromise)
    ]

    // All state below is touched on the main thread only (the location manager delivers there).
    private var manager: CLLocationManager?
    private var watches: [String: (call: CAPPluginCall, high: Bool)] = [:]
    private var pending: [(call: CAPPluginCall, high: Bool)] = []
    private var riding = false
    private var updating = false
    private var lastBeat = Date.distantPast
    private var beatTimer: Timer?
    static let rideHeartbeatLimit: TimeInterval = 5 * 60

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
        riding = on
        let m = ensureManager()
        // Background updates need UIBackgroundModes "location" (Info.plist) and a fix started in the foreground.
        m.allowsBackgroundLocationUpdates = on
        m.showsBackgroundLocationIndicator = on
        m.pausesLocationUpdatesAutomatically = !on
        beatTimer?.invalidate()
        beatTimer = nil
        if on {
            let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in self?.checkBeat() }
            RunLoop.main.add(t, forMode: .common)
            beatTimer = t
        }
        refresh()
    }

    /// The page stopped renewing ride mode (closed, crashed, frozen): end it here.
    private func checkBeat() {
        if riding && Date().timeIntervalSince(lastBeat) > BRNNativePlugin.rideHeartbeatLimit { applyRide(false) }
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
