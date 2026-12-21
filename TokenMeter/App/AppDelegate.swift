import SwiftUI
import AppKit
import Observation
import UserNotifications

/// Sends the notifications decided in Core (seam B) and owns the permission request: the
/// system asks only when the Notifications switch is first enabled.
@MainActor
final class NotificationSender {
    static let shared = NotificationSender()

    private let center = UNUserNotificationCenter.current()

    /// Permission was granted (or already determined) for the current setting state.
    private(set) var permissionDenied = false

    func start(store: AccountStore) {
        observeDecisions(store: store)
        observeSwitch(store: store)
        // Permission is requested only when the switch is first enabled (Settings).
    }

    private func observeDecisions(store: AccountStore) {
        NotificationCenter.default.addObserver(
            forName: .tokenMeterNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let sent = note.object as? [OutgoingNotification] else { return }
            Task { @MainActor in self.send(sent) }
        }
    }

    private func observeSwitch(store: AccountStore) {
        NotificationCenter.default.addObserver(
            forName: .tokenMeterNotificationsSwitch, object: nil, queue: .main) { [weak self] note in
            guard let self, note.userInfo?["enabled"] as? Bool == true else { return }
            Task { @MainActor in self.requestPermission() }
        }
    }

    /// Asks the system for notification permission; a denial is remembered so sends stay quiet.
    func requestPermission() {
        center.getNotificationSettings { [weak self] settings in
            guard let self else { return }
            if settings.authorizationStatus == .notDetermined {
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    Task { @MainActor in self.permissionDenied = !granted }
                }
            } else {
                Task { @MainActor in self.permissionDenied = settings.authorizationStatus == .denied }
            }
        }
    }

    /// Posts one `UNMutableNotificationContent` per decided notification.
    private func send(_ notifications: [OutgoingNotification]) {
        guard !permissionDenied else {
            appLog.info("Notifications denied; dropping \(notifications.count, privacy: .public)")
            return
        }
        for notification in notifications {
            let content = UNMutableNotificationContent()
            content.title = notification.title
            content.body = notification.body
            // Identifying per reset period: a re-sent id replaces rather than duplicates.
            let request = UNNotificationRequest(identifier: notification.id, content: content, trigger: nil)
            center.add(request) { error in
                if let error {
                    appLog.error("Posting notification failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        appLog.info("Sent \(notifications.count, privacy: .public) notification(s)")
    }
}

/// Owns the status item, its popover, and the cached Settings window.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var settingsWindow: NSWindow?
    private let store = AccountStore()
    private let router = SettingsRouter()
    private var menuBarExpirationTask: Task<Void, Never>?

    /// Keep the original cloud/usage mark when there is no confirmed warning.
    private static let normalIcon: NSImage? = {
        let image = NSImage(named: "StatusIcon")
        image?.isTemplate = true
        image?.accessibilityDescription = "TokenMeter"
        return image
    }()

    private static let loginIcon = warningIcon(withLoginBadge: true)
    private static let limitIcon = warningIcon(withLoginBadge: false)

    /// Draw both variants on the normal asset's 18-point canvas, in template alpha.
    private static func warningIcon(withLoginBadge: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let cloud = CGMutablePath()
            cloud.move(to: CGPoint(x: 5, y: 5))
            cloud.addCurve(to: CGPoint(x: 5, y: 12.5),
                           control1: CGPoint(x: 0.1, y: 5), control2: CGPoint(x: 0.1, y: 12.5))
            cloud.addCurve(to: CGPoint(x: 14.1, y: 11.6),
                           control1: CGPoint(x: 6.7, y: 17.4), control2: CGPoint(x: 13.9, y: 16.8))
            cloud.addCurve(to: CGPoint(x: 13.4, y: 5),
                           control1: CGPoint(x: 18.4, y: 11.2), control2: CGPoint(x: 17.7, y: 5))
            cloud.closeSubpath()

            context.setFillColor(gray: 0, alpha: 1)
            context.setStrokeColor(gray: 0, alpha: 1)
            context.setLineWidth(1.5)
            context.setLineJoin(.round)
            context.saveGState()
            if withLoginBadge {
                // Leave a transparent gutter so the badge doesn't merge with the cloud.
                context.addRect(bounds)
                context.addEllipse(in: CGRect(x: 8.5, y: 0.5, width: 9.5, height: 9.5))
                context.clip(using: .evenOdd)
            } else {
                context.saveGState()
                context.clip(to: CGRect(x: 0, y: 0, width: 18, height: 10))
                context.addPath(cloud)
                context.fillPath()
                context.restoreGState()
            }
            context.addPath(cloud)
            context.strokePath()
            context.restoreGState()

            if withLoginBadge {
                context.addEllipse(in: CGRect(x: 9.5, y: 1.5, width: 7.5, height: 7.5))
                // Punch the stem and dot out of the badge for contrast in either appearance.
                context.addRect(CGRect(x: 12.5, y: 5, width: 1.5, height: 2.5))
                context.addEllipse(in: CGRect(x: 12.5, y: 2.9, width: 1.5, height: 1.5))
                context.fillPath(using: .evenOdd)
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        router.showWindow = { [weak self] in self?.openSettings() }
        setupStatusItem()
        UpdateChecker.shared.start()
        NotificationSender.shared.start(store: store)
        appLog.info("TokenMeter launched")
        Task { await store.refreshAll(.launch) }
        store.startPolling()
    }

    /// Keep the app alive when the Settings window is closed (it's a menu bar app).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        menuBarExpirationTask?.cancel()
        appLog.info("TokenMeter terminating")
    }

    // MARK: - Status item and popover

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(togglePopover(_:))
        statusItem = item
        observeMenuBarStatus()

        let popover = NSPopover()
        // `.transient` closes on outside clicks; NSPopover closes on Escape itself.
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(rootView: PopoverView(
            store: store,
            onOpenSettings: { [weak self] in self?.openSettings() },
            onQuit: { NSApplication.shared.terminate(nil) }
        ).environment(router))
        self.popover = popover
    }

    private func observeMenuBarStatus() {
        let status = withObservationTracking {
            store.menuBarStatus
        } onChange: { [weak self] in
            // Observation fires before the mutation and tracks only one change.
            Task { @MainActor in self?.observeMenuBarStatus() }
        }
        updateMenuBarStatus(status)
    }

    private func updateMenuBarStatus(_ status: MenuBarStatus) {
        guard let button = statusItem.button else { return }
        let image: NSImage?
        let name: String
        switch status.mode {
        case .normal:
            image = Self.normalIcon
            name = "TokenMeter"
        case .loginNeedsAttention:
            image = Self.loginIcon
            name = "Login needs attention: \(status.accounts.map(\.label).joined(separator: ", "))"
        case .limitReached:
            image = Self.limitIcon
            name = "Limit reached: \(status.accounts.map(\.label).joined(separator: ", "))"
        }
        button.image = image
        button.toolTip = name
        button.setAccessibilityLabel(name)

        menuBarExpirationTask?.cancel()
        menuBarExpirationTask = nil
        guard let delay = status.expirationDelay else { return }
        menuBarExpirationTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            // Time changed, not the store. Leave the existing one-shot observer armed.
            self.updateMenuBarStatus(self.store.menuBarStatus)
        }
    }

    @objc private func togglePopover(_ sender: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(sender)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            appLog.debug("Popover opened")
            Task { await store.refreshAll(.popoverOpened) }
        }
    }

    private func openSettings() {
        popover.close()
        showSettings()
    }

    // MARK: - Settings window (AppKit-hosted SwiftUI)

    private func showSettings() {
        NSApp.activate(ignoringOtherApps: true)
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(
                rootView: SettingsView(store: store).environment(router)))
            window.title = "TokenMeter Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
            appLog.info("Settings window created")
        } else {
            appLog.info("Settings window reused")
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}
