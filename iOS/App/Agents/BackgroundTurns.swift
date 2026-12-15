import UIKit
import UserNotifications
import CatalogCore

/// Keeps agent turns alive across brief trips to the background, and tells
/// the user when one finishes while they're away.
///
/// - Leaving the app with a turn running takes a background task assertion
///   (`beginBackgroundTask`, about 30 seconds), released as soon as no chat
///   is responding. If the time runs out first, running turns are cut off
///   cleanly (`ChatSession.suspendRunningTurns`): the partial reply and the
///   API history are kept and saved, and the chat shows "Interrupted — tap
///   to continue". A connection lost while backgrounded counts the same.
/// - A reply (or an approval card) in a chat that isn't on screen marks it
///   unread; while the app is in the background it also posts a local
///   notification and updates the badge. Permission to notify is asked the
///   first time the user sends a message, not at launch.
@MainActor
final class BackgroundTurns {
    private weak var chats: ChatStore?
    private var task: UIBackgroundTaskIdentifier = .invalid
    private var watcher: Task<Void, Never>?
    let notificationsEnabled: Bool
    private var askedForNotifications = false

    init(notificationsEnabled: Bool) {
        self.notificationsEnabled = notificationsEnabled
    }

    func attach(_ chats: ChatStore) {
        self.chats = chats
        chats.onAttention = { [weak self] session, event in self?.attention(session, event) }
    }

    func enteredBackground() {
        guard let chats else { return }
        chats.enteredBackground()
        guard chats.isAnyResponding, task == .invalid else { return }
        task = UIApplication.shared.beginBackgroundTask(withName: "Agent turn") { [weak self] in
            MainActor.assumeIsolated { self?.expired() }
        }
        // Release the assertion as soon as every turn is done.
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, let chats = self.chats else { return }
                if !chats.isAnyResponding { self.endTask(); return }
            }
        }
    }

    func enteredForeground() {
        endTask()
        chats?.enteredForeground()
        if notificationsEnabled { UNUserNotificationCenter.current().setBadgeCount(0) }
    }

    private func expired() {
        chats?.suspendRunningTurns()
        endTask()
    }

    private func endTask() {
        watcher?.cancel()
        watcher = nil
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }

    // MARK: Notifications

    /// Asks once, when the user first sends a message (the moment a reply
    /// might arrive while they're away).
    func requestNotificationsIfNeeded() {
        guard notificationsEnabled, !askedForNotifications else { return }
        askedForNotifications = true
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .notDetermined else { return }
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }
    }

    private func attention(_ session: ChatSession, _ event: ChatSession.ChatEvent) {
        guard notificationsEnabled, let chats, !chats.appActive else { return }
        let roster = chats.agents
        let content = UNMutableNotificationContent()
        switch event {
        case .replied(let author, let text):
            content.title = author.flatMap { chats.agent($0)?.name } ?? session.title(roster: roster)
            content.body = ChatSummary.truncate(ChatSummary.plainText(text), to: 180)
        case .needsApproval(let author, let title):
            content.title = (author.flatMap { chats.agent($0)?.name } ?? "Claude") + " needs your approval"
            content.body = title
        }
        content.sound = .default
        content.threadIdentifier = session.id.uuidString
        content.userInfo = ["chat": session.id.uuidString]
        content.badge = NSNumber(value: chats.unreadCount)
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

/// Opens the chat a tapped notification is about.
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    private let open: @MainActor (UUID) -> Void

    init(open: @escaping @MainActor (UUID) -> Void) {
        self.open = open
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let id = (response.notification.request.content.userInfo["chat"] as? String).flatMap(UUID.init(uuidString:)) else { return }
        await open(id)
    }

    /// In the foreground the chat list's unread dot says it; no banner.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.list]
    }
}
