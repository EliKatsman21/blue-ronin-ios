import UIKit
import WebKit
import Capacitor

/// The Capacitor view controller with the Blue Ronin additions. It is the app's only bridge view controller: the scene
/// delegate creates it in code, and Info.plist names no storyboard (security review 2026-12-05, L10).
/// - registers the app's own plugin (BRNNativePlugin: location, ride mode, the exact-origin navigation rule);
/// - a thin UI delegate in front of Capacitor's: camera and microphone without a second web prompt only for the app's
///   page (https://blueronin.app/, main frame), motion for that origin's main frame; Hebrew alert buttons;
/// - a thin navigation delegate in front of Capacitor's: when another document replaces the page in the main frame
///   (didCommit), when a main-frame load fails before it commits, or when the web content process dies, the plugin's
///   ride mode and watches are reset, so background location never outlives the page that asked for it (H1).
///   Everything else is forwarded to Capacitor's delegates unchanged.
class BRNBridgeViewController: CAPBridgeViewController {
    private var uiDelegateProxy: BRNUIDelegate?
    private var navDelegateProxy: BRNNavigationDelegate?
    private let nativePlugin = BRNNativePlugin()

    override open func capacitorDidLoad() {
        bridge?.registerPluginInstance(nativePlugin)
        guard let webView = webView else { return }
        if let capUI = webView.uiDelegate as? NSObject {
            let proxy = BRNUIDelegate(inner: capUI)
            uiDelegateProxy = proxy // WKWebView keeps its delegates weakly
            webView.uiDelegate = proxy
        }
        if let capNav = webView.navigationDelegate as? NSObject {
            let proxy = BRNNavigationDelegate(inner: capNav, plugin: nativePlugin)
            navDelegateProxy = proxy
            webView.navigationDelegate = proxy
        }
    }
}

/// The one origin the shell trusts, compared exactly: scheme, host and port, no user info. Capacitor's own check is a
/// string prefix ("https://blueronin.app" also matches https://blueronin.app.evil.example); BRNNativePlugin's
/// shouldOverrideLoad applies this rule first (L1). App-Bound Domains are a second wall.
enum BRNOrigin {
    static let host = "blueronin.app"
    static let localScheme = "capacitor"   // capacitor.config.json ios.scheme default; server.hostname not set
    static let localHost = "localhost"

    static func isOurs(_ origin: WKSecurityOrigin) -> Bool {
        return origin.protocol == "https" && origin.host == host && (origin.port == 0 || origin.port == 443)
    }

    static func isOurs(_ url: URL?) -> Bool {
        guard let url = url, let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return c.scheme?.lowercased() == "https" && c.host?.lowercased() == host
            && c.user == nil && c.password == nil && (c.port == nil || c.port == 443)
    }

    /// the shell's bundled pages (the offline screen)
    static func isLocal(_ url: URL?) -> Bool {
        guard let url = url, let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return c.scheme?.lowercased() == localScheme && c.host?.lowercased() == localHost && c.user == nil && c.password == nil
    }

    /// the app's own page: https://blueronin.app/ in the main frame (L2: camera and microphone only there)
    static func isAppPage(_ frame: WKFrameInfo) -> Bool {
        guard frame.isMainFrame, isOurs(frame.securityOrigin), isOurs(frame.request.url) else { return false }
        let path = frame.request.url?.path ?? ""
        return path == "/" || path.isEmpty
    }
}

/// Forwards every delegate method it does not implement to Capacitor's handler.
class BRNForwarder: NSObject {
    weak var inner: NSObject?

    init(inner: NSObject) {
        self.inner = inner
        super.init()
    }

    override func responds(to aSelector: Selector!) -> Bool {
        return super.responds(to: aSelector) || (inner?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let inner = inner, inner.responds(to: aSelector) { return inner }
        return super.forwardingTarget(for: aSelector)
    }
}

final class BRNNavigationDelegate: BRNForwarder, WKNavigationDelegate {
    private weak var plugin: BRNNativePlugin?

    init(inner: NSObject, plugin: BRNNativePlugin) {
        self.plugin = plugin
        super.init(inner: inner)
    }

    // A new document replaced the page in the main frame (a reload, another page, the offline screen): the page that
    // asked for ride mode is gone (N2, security review 2026-12-06: at commit, not at the start of the load, so a load
    // that never replaces the page, such as a download, does not end a ride the page still holds). Same-document
    // changes (#hash, history.pushState) do not commit a new document, so a ride is not reset by them. Subframes never
    // reach this delegate method.
    // swiftlint:disable:next implicitly_unwrapped_optional
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        plugin?.resetAll()
        (inner as? WKNavigationDelegate)?.webView?(webView, didCommit: navigation)
    }

    // A main-frame load that failed before it committed (no network, a refused host). Reset too: the page may stay,
    // but Capacitor goes on to load the offline screen, and a page that stays renews its ride within 60 s.
    // swiftlint:disable:next implicitly_unwrapped_optional
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        // A load that was only cancelled (another one replaced it: NSURLErrorCancelled -999) or handed to the system
        // (WebKitErrorDomain 102, "frame load interrupted": a link opened outside the app) leaves the page as it was:
        // no reset, and nothing for Capacitor's error screen.
        let e = error as NSError
        if (e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled) || (e.domain == "WebKitErrorDomain" && e.code == 102) { return }
        plugin?.resetAll()
        (inner as? WKNavigationDelegate)?.webView?(webView, didFailProvisionalNavigation: navigation, withError: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        plugin?.resetAll()
        (inner as? WKNavigationDelegate)?.webViewWebContentProcessDidTerminate?(webView)
    }
}

final class BRNUIDelegate: BRNForwarder, WKUIDelegate {
    // Camera and microphone: iOS asks once per app (Info.plist purpose strings). After that grant, the app's page gets
    // them without the per-visit web prompt. Anything else gets the standard prompt.
    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(BRNOrigin.isOurs(origin) && BRNOrigin.isAppPage(frame) ? .grant : .prompt)
    }

    // Motion and orientation (fall detection, the compass): DeviceMotionEvent.requestPermission() resolves "granted"
    // for our own site's main frame without a web prompt.
    func webView(_ webView: WKWebView,
                 requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(BRNOrigin.isOurs(origin) && frame.isMainFrame ? .grant : .prompt)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        guard let vc = BRNUIDelegate.presenter(for: webView) else { completionHandler(); return }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "אישור", style: .default) { _ in completionHandler() })
        vc.present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        guard let vc = BRNUIDelegate.presenter(for: webView) else { completionHandler(false); return }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "ביטול", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "אישור", style: .default) { _ in completionHandler(true) })
        vc.present(alert, animated: true)
    }

    private static func presenter(for webView: WKWebView) -> UIViewController? {
        var vc = webView.window?.rootViewController
        while let presented = vc?.presentedViewController, !presented.isBeingDismissed { vc = presented }
        return vc
    }
}
