import UIKit
import WebKit
import Capacitor

/// The Capacitor view controller with the Blue Ronin additions:
/// - registers the app's own plugin (BRNNativePlugin: location that survives a locked screen in ride mode);
/// - puts a thin UI delegate in front of Capacitor's: camera, microphone and motion are granted without a second
///   web prompt only for https://blueronin.app (Capacitor's default grants them to every origin), and the JavaScript
///   alert/confirm buttons are in Hebrew. Everything else is forwarded to Capacitor's delegate unchanged.
class BRNBridgeViewController: CAPBridgeViewController {
    private var uiDelegateProxy: BRNUIDelegate?

    override open func capacitorDidLoad() {
        bridge?.registerPluginInstance(BRNNativePlugin())
        if let webView = webView, let capDelegate = webView.uiDelegate as? NSObject {
            let proxy = BRNUIDelegate(inner: capDelegate)
            uiDelegateProxy = proxy // WKWebView keeps its uiDelegate weakly
            webView.uiDelegate = proxy
        }
    }
}

/// The one origin the shell trusts. The web view cannot navigate anywhere else (WKAppBoundDomains +
/// limitsNavigationsToAppBoundDomains); this is the second line.
enum BRNOrigin {
    static let host = "blueronin.app"
    static func isOurs(_ origin: WKSecurityOrigin) -> Bool {
        return origin.protocol == "https" && origin.host == host && (origin.port == 0 || origin.port == 443)
    }
}

final class BRNUIDelegate: NSObject, WKUIDelegate {
    private weak var inner: NSObject?

    init(inner: NSObject) {
        self.inner = inner
        super.init()
    }

    // Anything we do not implement goes to Capacitor's delegate (new windows, file inputs, text prompts...).
    override func responds(to aSelector: Selector!) -> Bool {
        return super.responds(to: aSelector) || (inner?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let inner = inner, inner.responds(to: aSelector) { return inner }
        return super.forwardingTarget(for: aSelector)
    }

    // Camera and microphone: iOS asks once per app (Info.plist purpose strings). After that grant, our own site gets
    // them without the per-visit web prompt. Any other origin gets the standard prompt.
    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(BRNOrigin.isOurs(origin) && frame.isMainFrame ? .grant : .prompt)
    }

    // Motion and orientation (fall detection, the compass): DeviceMotionEvent.requestPermission() resolves "granted"
    // for our own site without a web prompt.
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
