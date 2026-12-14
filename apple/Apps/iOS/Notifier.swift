import Observation
import UIKit
import UserNotifications

/// "Your recording is ready": its title and what it was about, once the
/// phone has finished with it; tapping one opens the transcript. With
/// jotto open it goes quietly into Notification Center: the timeline
/// already shows the recording turning ready.
@MainActor @Observable
final class Notifier: NSObject {
    static let shared = Notifier()

    /// A notice was tapped: Days opens this transcript, then clears it.
    var opening: String?

    /// Older recordings that get done again (after a repair, say) stay quiet.
    private static let freshFor: TimeInterval = 12 * 3600

    private var center: UNUserNotificationCenter { .current() }

    /// Set as the delegate at launch, so a tap that launched the app is seen.
    func start() {
        center.delegate = self
    }

    func canShowPauseAlerts() async -> Bool {
        let settings = await center.notificationSettings()
        return settings.authorizationStatus == .authorized && settings.alertSetting != .disabled
    }

    func enablePauseAlerts() async {
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        } else if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
            await UIApplication.shared.open(url)
        }
    }

    /// From the Settings switch: asks, or, after a "no" given earlier, opens
    /// iOS Settings, the only place it can be changed. The first-launch
    /// pages ask on their own page, so nothing else asks.
    func askIfNeeded(fromSwitch: Bool = false) async {
        guard AppConfig.shared.notifiesWhenReady, fromSwitch else { return }
        let settings = await center.notificationSettings()
        if fromSwitch, settings.authorizationStatus == .denied,
           let url = URL(string: UIApplication.openNotificationSettingsURLString) {
            await UIApplication.shared.open(url)
            return
        }
        guard settings.authorizationStatus == .notDetermined else { return }
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        PhoneLog.shared.note("notify_permission", granted ? "granted" : "denied")
    }

    func watchPaused(_ id: String) {
        let locale = InterfaceLanguage.current.locale
        let content = UNMutableNotificationContent()
        content.title = locale.ui("Watch recording paused")
        content.body = locale.ui("Open Jotto on your Apple Watch to resume recording.")
        content.userInfo = ["watchCapture": id]
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        let request = UNNotificationRequest(identifier: "watch-pause-\(id)", content: content, trigger: trigger)
        center.add(request) { @Sendable error in
            if let error { PhoneLog.shared.later("watch_notice_failed", error.localizedDescription) }
            Task { @MainActor in
                if !Inbox.shared.isWatchPaused(id) { Notifier.shared.clearWatchPause(id) }
            }
        }
    }

    func clearWatchPause(_ id: String) {
        let identifiers = ["watch-pause-\(id)"]
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    /// Posts the notice for a finished recording, once.
    func ready(_ id: String) {
        let store = LocalStore.shared
        guard AppConfig.shared.notifiesWhenReady, let r = store.recordings[id],
              r.notifiedAt == nil, r.imported == nil, r.estimatedEnd != true, let ended = r.endedAt else { return }
        store.update(id, startedAt: r.startedAt) { $0.notifiedAt = .now }
        guard Date.now.timeIntervalSince(ended) < Self.freshFor else { return }

        let content = UNMutableNotificationContent()
        content.title = r.title ?? InterfaceLanguage.current.locale.ui("Recording ready")
        content.subtitle = "\(Format.time(r.startedAt)) · \(Format.length(ended.timeIntervalSince(r.startedAt)))"
        content.body = Self.overview(r)
        content.sound = .default
        post(content, id: id)
        PhoneLog.shared.note("notified", "\(id) titled=\(r.title != nil)")
    }

    /// Time out of sight ran out with parts still to hear: says the
    /// recording is safe and that opening jotto finishes it, once. The
    /// "ready" notice takes its place when it comes, so there's never two.
    func askToOpen(_ id: String) {
        let store = LocalStore.shared
        guard AppConfig.shared.notifiesWhenReady, let r = store.recordings[id], r.notifiedAt == nil,
              r.askedToOpenAt == nil, r.imported == nil, r.estimatedEnd != true, let ended = r.endedAt,
              Date.now.timeIntervalSince(ended) < Self.freshFor else { return }
        store.update(id, startedAt: r.startedAt) { $0.askedToOpenAt = .now }

        let content = UNMutableNotificationContent()
        let locale = InterfaceLanguage.current.locale
        content.title = locale.ui("Recording saved")
        content.subtitle = "\(Format.time(r.startedAt)) · \(Format.length(ended.timeIntervalSince(r.startedAt)))"
        content.body = locale.ui("Open jotto to transcribe it. It keeps going if you lock your iPhone.")
        content.sound = .default
        post(content, id: id)
        PhoneLog.shared.note("asked_to_open", id)
    }

    /// One notice per recording: a later one replaces an earlier one.
    private func post(_ content: UNMutableNotificationContent, id: String) {
        content.threadIdentifier = "ready"
        content.userInfo = ["session": id]
        let request = UNNotificationRequest(identifier: "ready-\(id)", content: content, trigger: nil)
        center.add(request) { error in
            if let error { PhoneLog.shared.later("notify_failed", error.localizedDescription) }
        }
    }

    /// The summary when there is one, else how the recording begins.
    private static func overview(_ r: LocalRecording) -> String {
        if let summary = r.summary, !summary.isEmpty { return summary }
        let said = LocalStore.transcript(r).filter { $0.backchannel != true }.map { $0.clean ?? $0.text }
        let text = said.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return InterfaceLanguage.current.locale.ui("Nothing clear enough to write down. Check the language in Settings.")
        }
        return text.count > 160 ? String(text.prefix(160)) + "…" : text
    }
}

extension Notifier: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let request = response.notification.request
        guard let id = request.content.userInfo["session"] as? String, request.identifier == "ready-\(id)" else { return }
        await MainActor.run { Notifier.shared.opening = id }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let request = notification.request
        if let id = request.content.userInfo["watchCapture"] as? String {
            guard await Inbox.shared.isWatchPaused(id) else { return [] }
            return [.banner, .list, .sound]
        }
        if request.identifier.hasPrefix("capture-") { return [.banner, .list, .sound] }
        return [.list]
    }
}
