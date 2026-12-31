import BurnAppSupport
import BurnCore
import Foundation
import UserNotifications

/// Burn's alerts through macOS while this app runs. A click opens the sign-in the alert names, or Burn's window.
@MainActor
final class AppNotifications: NSObject, UNUserNotificationCenterDelegate {
    var onSignIn: (String?, String?) -> Void = { _, _ in }
    let poster: AppAlertPoster

    init(file: URL) {
        // macOS notifications need a bundled app. Unbundled (swift run), report refused so the service uses osascript.
        let bundled = Bundle.main.bundleIdentifier != nil
        poster = AppAlertPoster(file: file, center: .init(
            permission: {
                guard bundled else { return .refused }
                let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
                let permission: AppAlertPoster.Permission = switch status {
                case .authorized, .provisional: .allowed
                case .denied: .refused
                default: .notAsked
                }
                return permission
            },
            ask: {
                (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
            },
            post: { alert in
                let content = UNMutableNotificationContent()
                content.title = alert.title
                content.body = alert.body
                content.sound = .default
                content.userInfo = ["tool": alert.tool.rawValue, "account": alert.signIn ?? ""]
                let request = UNNotificationRequest(identifier: alert.id, content: content, trigger: nil)
                return (try? await UNUserNotificationCenter.current().add(request)) != nil
            }
        ))
        super.init()
        if bundled { UNUserNotificationCenter.current().delegate = self }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let tool = info["tool"] as? String
        let account = (info["account"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        await MainActor.run { onSignIn(tool, account) }
    }

    /// Shows alerts even while Burn is the front app.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
