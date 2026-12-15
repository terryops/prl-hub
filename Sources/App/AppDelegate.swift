import SwiftUI
import UserNotifications
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// App delegate for the few things SwiftUI's App lifecycle doesn't cover:
// APNs token callbacks (price alerts and 掉线提醒, see PriceAlerts.swift /
// OfflineAlerts.swift), foreground notification banners, and — on iPhone — the
// 锁定竖屏 orientation lock.

final class PushDelegate: NSObject, UNUserNotificationCenterDelegate {
    /// Show alerts (price, 掉线提醒) as banners even while the app is open.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
        // A price alert that just arrived has switched itself off server-side.
        Task { @MainActor in await PriceAlertStore.shared.refresh() }
    }

    /// A tapped 到账提醒 opens the wallet.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let payment = response.notification.request.content.userInfo["income"] != nil
        if payment { Task { @MainActor in PushRoute.open(tab: RootView.walletTab) } }
        completionHandler()
    }
}

/// Where a tapped notification asks the app to go: held until RootView takes it, so a tap that
/// launches the app still lands there.
@MainActor
enum PushRoute {
    static let didChange = Notification.Name("pushRouteDidChange")
    private static var pendingTab: Int?

    static func open(tab: Int) {
        pendingTab = tab
        NotificationCenter.default.post(name: didChange, object: nil)
    }

    static func take() -> Int? {
        defer { pendingTab = nil }
        return pendingTab
    }
}

#if os(iOS)
final class AppDelegate: NSObject, UIApplicationDelegate {
    private let push = PushDelegate()

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = push
        Task { @MainActor in
            // Start StoreKit's Transaction.updates listener at launch, not whenever
            // something first happens to touch ProStore.
            _ = ProStore.shared
            _ = WebLinkStore.shared   // recover identity before reading alert caches
            PriceAlertStore.shared.launch()
            // 锁屏盯盘: the push-to-start token and the activities the worker starts.
            PriceLiveActivity.shared.launch()
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in PriceAlertStore.shared.didRegister(tokenData: deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in PriceAlertStore.shared.didFailToRegister(error) }
    }

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationLock.mask
    }
}

/// 设置 → 外观 → 锁定竖屏 (iPhone only, ON by default). The Info.plist still
/// declares the landscape orientations so turning the lock off lets the app rotate.
/// iPad keeps every orientation — multitasking requires it.
enum OrientationLock {
    static let key = "ui.lockPortrait"

    static var isOn: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    /// The full-screen K-line is open: landscape only, whatever the lock says.
    @MainActor private static var chartOpen = false
    /// Whether the app stood upright when the full-screen K-line opened, to go back to.
    @MainActor private static var portraitBeforeChart = true

    @MainActor static var mask: UIInterfaceOrientationMask {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return .all }
        if chartOpen { return .landscape }
        return isOn ? .portrait : .allButUpsideDown
    }

    /// Re-query the mask right away; rotate back to portrait if the lock was just
    /// switched on while the phone is held sideways.
    @MainActor static func apply() {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            requery(scene)
            if isOn, UIDevice.current.userInterfaceIdiom == .phone {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
            }
        }
    }

    /// Turn the phone's screen sideways for the full-screen K-line (CandleFullScreen),
    /// and back when it closes: upright under the lock, or if it was upright before.
    @MainActor static func chart(open: Bool) {
        guard UIDevice.current.userInterfaceIdiom == .phone, open != chartOpen else { return }
        chartOpen = open
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            if open { portraitBeforeChart = !scene.interfaceOrientation.isLandscape }
            requery(scene)
            if open, !scene.interfaceOrientation.isLandscape {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
            } else if !open, isOn || portraitBeforeChart {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
            }
        }
    }

    @MainActor private static func requery(_ scene: UIWindowScene) {
        for window in scene.windows {
            var vc = window.rootViewController
            while let v = vc {
                v.setNeedsUpdateOfSupportedInterfaceOrientations()
                vc = v.presentedViewController
            }
        }
    }
}
#else
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let push = PushDelegate()

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = push
        Task { @MainActor in
            _ = ProStore.shared   // start StoreKit's Transaction.updates listener at launch
            _ = WebLinkStore.shared   // recover identity before reading alert caches
            PriceAlertStore.shared.launch()
        }
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in PriceAlertStore.shared.didRegister(tokenData: deviceToken) }
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in PriceAlertStore.shared.didFailToRegister(error) }
    }
}
#endif
