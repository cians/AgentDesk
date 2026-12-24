import AgentCore
import UserNotifications

/// Tells the user about finished turns and pending approvals while they are looking elsewhere.
enum Notifications {
    static func requestAuthorization() {
        guard isAvailable else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(for conversation: Conversation, body: String, isVisible: Bool) {
        guard isAvailable, !isVisible, let key = conversation.key else { return }
        let content = UNMutableNotificationContent()
        content.title = conversation.title
        content.body = body
        content.sound = .default
        content.userInfo = ["provider": key.provider.rawValue, "session": key.id]
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: key.description, content: content, trigger: nil)
        )
    }

    nonisolated static func sessionKey(from response: UNNotificationResponse) -> SessionKey? {
        let info = response.notification.request.content.userInfo
        guard let provider = (info["provider"] as? String).flatMap(ProviderID.init(rawValue:)),
              let session = info["session"] as? String
        else { return nil }
        return SessionKey(provider, session)
    }

    /// The notification centre traps when the process is not running from an app bundle.
    static let isAvailable = Bundle.main.bundleURL.pathExtension == "app"
}
