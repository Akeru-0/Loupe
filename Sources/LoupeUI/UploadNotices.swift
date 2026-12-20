import AppKit
import UserNotifications

/// What a cloud upload notice opens when it is clicked.
enum UploadNoticeTarget: String, Sendable {
    case cloudActivity, unableToUpload
}

/// Posts the cloud upload's notices to Notification Center. Tests use a fake one.
@MainActor protocol UploadNotifier: AnyObject {
    /// `onClick` gets the target when the notice is clicked.
    func post(_ text: String, opens target: UploadNoticeTarget, onClick: @escaping @MainActor @Sendable (UploadNoticeTarget) -> Void)
}

/// macOS notifications. Permission is asked the first time one is posted; macOS remembers the answer. Nothing is posted
/// by a build that isn't an app bundle, where Notification Center can't be used.
@MainActor final class SystemUploadNotifier: NSObject, UploadNotifier, UNUserNotificationCenterDelegate {
    private var onClick: (@MainActor @Sendable (UploadNoticeTarget) -> Void)?

    func post(_ text: String, opens target: UploadNoticeTarget, onClick: @escaping @MainActor @Sendable (UploadNoticeTarget) -> Void) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        self.onClick = onClick
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let content = UNMutableNotificationContent()
        content.body = text
        content.userInfo = ["target": target.rawValue]
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            try? await center.add(request)
        }
    }

    /// Also while Loupe is in front.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions { [.banner, .list] }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let raw = response.notification.request.content.userInfo["target"] as? String,
            let target = UploadNoticeTarget(rawValue: raw)
        else { return }
        await MainActor.run { onClick?(target) }
    }
}

/// At most one notice of each kind per pass: when files first get stuck while Loupe is in the background, and when
/// files are given up on.
extension AppModel {
    enum UploadNotice: Hashable {
        case stuck, givenUp
    }

    func postUploadNotice(_ notice: UploadNotice, _ text: String, opens target: UploadNoticeTarget) {
        guard uploadNoticesPosted.insert(notice).inserted else { return }
        uploadNotifier.post(text, opens: target) { [weak self] in self?.openUploadNotice($0) }
    }

    /// A clicked notice: Cloud Activity, or Unable to Upload if it is in the sidebar.
    func openUploadNotice(_ target: UploadNoticeTarget) {
        NSApp?.activate()
        if target == .unableToUpload,
            let failed = sidebarGroups.flatMap(\.items).first(where: { $0.scope == .unableToUpload }) {
            selectedItemID = failed.id
        } else {
            cloudActivityRequests += 1
        }
    }
}
