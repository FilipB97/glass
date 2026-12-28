@preconcurrency import UserNotifications

/// Opens a notification before it's shown: until then it only says to open Glass. The computer
/// encrypted it for this device, so neither glassdesk.dev nor Apple could read it on its way.
nonisolated final class NotificationService: UNNotificationServiceExtension {
    private var give: ((UNNotificationContent) -> Void)?
    private var content: UNMutableNotificationContent?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler give: @escaping (UNNotificationContent) -> Void) {
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else { return give(request.content) }
        (self.give, self.content) = (give, content)
        let message = (content.userInfo["m"] as? String).flatMap { Data(web: $0) }
        content.userInfo = [:]
        guard let message, let (from, letter) = Mailbox.open(message, from: Mailbox.all()) else { return done() }
        fill(content, from, letter)

        // One about the same thing takes the place of the one before. (Its own id was given by Apple.)
        let center = UNUserNotificationCenter.current()
        let tag = letter.notification.tag
        nonisolated(unsafe) let me = self
        center.getDeliveredNotifications { shown in
            let old = shown.map(\.request).filter { tag != nil && $0.content.userInfo[Slip.tag] as? String == tag && $0.content.userInfo[Slip.computer] as? String == from.host }
            center.removeDeliveredNotifications(withIdentifiers: old.map(\.identifier))
            if old.isEmpty { Mailbox.unread += 1 }
            me.content?.badge = Mailbox.unread as NSNumber
            me.done()
        }
    }

    /// Out of time: as it is.
    override func serviceExtensionTimeWillExpire() { done() }

    private func done() {
        guard let give, let content else { return }
        (self.give, self.content) = (nil, nil)
        give(content)
    }
}
