import AppKit
import Foundation
import UserNotifications

/// macOS notifications for what the 15-minute inbox check finds (never for a
/// refresh you started). Clicking one opens that note in the inbox.
@MainActor
enum InboxNotifier {
    static var enabled: Bool {
        get { Demo.defaults.object(forKey: "notifyInbox") as? Bool ?? true }
        set { Demo.defaults.set(newValue, forKey: "notifyInbox") }
    }

    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Notes that are new since the last check and unread: one notification
    /// each, or one summary when there are more than three.
    static func announce(_ fresh: [NoteItem]) {
        guard enabled, !fresh.isEmpty, !Demo.enabled else { return }
        let center = UNUserNotificationCenter.current()
        if fresh.count > 3 {
            let content = UNMutableNotificationContent()
            content.title = "\(fresh.count) new in your inbox"
            content.body = fresh.prefix(4).map { "\(name($0)): \(who($0))" }.joined(separator: "\n")
            content.userInfo = ["note": fresh[0].id]
            center.add(UNNotificationRequest(identifier: "inbox-\(fresh[0].id)", content: content, trigger: nil))
            return
        }
        for note in fresh {
            let content = UNMutableNotificationContent()
            content.title = "\(who(note)) · \(name(note))"
            content.body = note.lastReply?.content ?? (note.isNote ? note.content : "\(note.subject): \(note.content)")
            content.userInfo = ["note": note.id]
            center.add(UNNotificationRequest(identifier: "inbox-\(note.id)", content: content, trigger: nil))
        }
    }

    private static func name(_ note: NoteItem) -> String { note.entity?.name ?? note.links.first ?? "Inbox" }
    private static func who(_ note: NoteItem) -> String { note.lastReply?.author ?? note.author ?? "Someone" }
}

/// Opens the clicked notification's note in the inbox.
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate {
    weak var store: DashboardStore?

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["note"] as? Int
        Task { @MainActor in
            OverlayMode.bringToFront()
            self.store?.requestInbox(note: id)
        }
        completionHandler()
    }

    // Show them even while the app is in front (the check runs in the background).
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
