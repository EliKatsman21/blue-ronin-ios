import Foundation
import UIKit
import CoreLocation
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
///   setRide({ on })
///   openSettings()                                                  (this app's page in Settings)
/// Position = { timestamp, coords: { latitude, longitude, accuracy, altitude, altitudeAccuracy, heading, speed } },
/// with null for what the phone does not know (speed and heading < 0, vertical accuracy < 0).
/// Error codes follow the web: 1 permission denied, 2 position unavailable.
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
        CAPPluginMethod(name: "openSettings", returnType: CAPPluginReturnPromise)
    ]

    // All state below is touched on the main thread only (the location manager delivers there).
    private var manager: CLLocationManager?
    private var watches: [String: (call: CAPPluginCall, high: Bool)] = [:]
    private var pending: [(call: CAPPluginCall, high: Bool)] = []
    private var riding = false
    private var updating = false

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
            self.riding = on
            let m = self.ensureManager()
            // Background updates need UIBackgroundModes "location" (Info.plist) and a fix started in the foreground.
            m.allowsBackgroundLocationUpdates = on
            m.showsBackgroundLocationIndicator = on
            m.pausesLocationUpdatesAutomatically = !on
            self.refresh()
            call.resolve(["on": on])
        }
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
