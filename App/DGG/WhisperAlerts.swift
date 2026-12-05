import UIKit
import UserNotifications
import BackgroundTasks

/// Notifications for whispers. While chat is connected in the background
/// (playing audio, say), a whisper alerts as it comes. Otherwise iOS wakes the
/// app now and then to check the site's inbox; how often is up to iOS, so
/// those can come late. Needs the site sign-in for the inbox.
@MainActor
final class WhisperAlerts: NSObject, UNUserNotificationCenterDelegate {
    static let shared = WhisperAlerts()
    static let checkTask = "com.murdrd.DGG.whispers"
    /// Sent with the nick when a notification is tapped.
    static let opened = Notification.Name("WhisperAlerts.opened")

    static var on: Bool {
        get { UserDefaults.standard.bool(forKey: "whisperAlerts") }
        set { UserDefaults.standard.set(newValue, forKey: "whisperAlerts") }
    }

    /// Called once at launch, before the app finishes starting.
    func setUp() {
        UNUserNotificationCenter.current().delegate = self
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.checkTask, using: nil) { task in
            Task { @MainActor in
                let found = await Self.checkInbox()
                Self.scheduleCheck()
                task.setTaskCompleted(success: found != nil)
            }
        }
    }

    static func askPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    static func scheduleCheck() {
        guard on else { return }
        let r = BGAppRefreshTaskRequest(identifier: checkTask)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(r)
    }

    /// A whisper, unless one this new was already shown for this person.
    static func post(from nick: String, _ text: String, at: Date) {
        guard on, at > lastAlert(nick).addingTimeInterval(5) else { return }
        seen(nick, at: at)
        let c = UNMutableNotificationContent()
        c.title = nick
        c.body = text
        c.sound = .default
        c.threadIdentifier = nick.lowercased()
        c.userInfo = ["nick": nick]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    /// Seen in the app, so the inbox check doesn't alert it again.
    static func seen(_ nick: String, at: Date) {
        var all = UserDefaults.standard.dictionary(forKey: "whisperAlerted") as? [String: Double] ?? [:]
        all[nick.lowercased()] = max(all[nick.lowercased()] ?? 0, at.timeIntervalSince1970)
        UserDefaults.standard.set(all, forKey: "whisperAlerted")
    }

    private static func lastAlert(_ nick: String) -> Date {
        let all = UserDefaults.standard.dictionary(forKey: "whisperAlerted") as? [String: Double] ?? [:]
        return Date(timeIntervalSince1970: all[nick.lowercased()] ?? 0)
    }

    static func setBadge(_ n: Int) {
        UNUserNotificationCenter.current().setBadgeCount(on ? n : 0)
    }

    /// The inbox, in the background: alerts what's unread and new. The
    /// unread total, or nil if the site couldn't be asked.
    static func checkInbox() async -> Int? {
        guard on else { return nil }
        let site = SiteSession()
        let (data, _) = await site.get("/api/messages/inbox?s=0")
        guard let data else { return nil }
        let rows = SiteInbox.rows(data)
        for r in rows where r.unread > 0 {
            post(from: r.nick, r.last ?? "New whisper", at: r.at ?? Date())
        }
        let total = rows.reduce(0) { $0 + $1.unread }
        setBadge(total)
        return total
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        // In the app, the envelope's count says it already.
        []
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let nick = response.notification.request.content.userInfo["nick"] as? String
        await MainActor.run {
            NotificationCenter.default.post(name: Self.opened, object: nick)
        }
    }
}
