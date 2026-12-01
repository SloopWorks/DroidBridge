import AppKit
import UserNotifications

struct MacNotificationPermissionSnapshot {
    let authorization: UNAuthorizationStatus
    var alerts: UNNotificationSetting = .enabled
    var style: UNAlertStyle = .banner

    static func current() async throws -> Self {
        // UserNotifications can raise an Objective-C exception for an
        // unbundled development executable instead of reporting an error.
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            throw CocoaError(.featureUnsupported)
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return .init(authorization: settings.authorizationStatus, alerts: settings.alertSetting, style: settings.alertStyle)
    }

    var message: String {
        switch authorization {
        case .notDetermined:
            return "Mac notifications: Not requested. Choose Allow Mac Notifications to ask macOS for permission."
        case .denied:
            return "Mac notifications: Denied. Open Mac Notification Settings, select DroidAlly and turn on Allow Notifications. Phone notifications can still appear inside DroidAlly."
        case .authorized:
            if alerts != .enabled || style == .none {
                return "Mac notifications: Allowed, but banners and alerts are off. Open Mac Notification Settings and choose a notification style for DroidAlly."
            }
            return "Mac notifications: Allowed. Android notification access, mirroring and app filters still apply. Focus may silence banners."
        case .provisional:
            return "Mac notifications: Delivered quietly. Open Mac Notification Settings to review banners and sounds."
        case .ephemeral:
            return "Mac notifications: Temporarily allowed. Open Mac Notification Settings to review availability."
        @unknown default:
            return "Mac notifications: Status unknown. Open System Settings → Notifications and select DroidAlly to review permission."
        }
    }
}

/// Mac-wide permission is independent of phone trust and in-flight phone actions.
/// Merely checking or opening Settings never requests or changes permission.
@MainActor final class MacNotificationPermissionView: NSStackView {
    private let status = NSTextField(wrappingLabelWithString: "Mac notification permission has not been checked.")
    private var checkButton: NSButton!, allowButton: NSButton!
    private let readSettings: @MainActor () async throws -> MacNotificationPermissionSnapshot
    private let requestAuthorization: @MainActor () async throws -> Bool
    private let openSettings: @MainActor () -> Bool
    private let readTimeout: UInt64
    private var operation: Task<Void, Never>?, timeout: Task<Void, Never>?
    private var authorizationTask: Task<Void, Never>?
    private var generation = UUID()
    private var activationObserver: NSObjectProtocol?
    private var active = false, stopped = false

    init(readSettings: @escaping @MainActor () async throws -> MacNotificationPermissionSnapshot = {
        try await MacNotificationPermissionSnapshot.current()
    }, requestAuthorization: @escaping @MainActor () async throws -> Bool = {
        try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }, openSettings: @escaping @MainActor () -> Bool = {
        // The pane URL is best-effort; retain manual directions for OS changes.
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
    }, readTimeout: UInt64 = 8_000_000_000) {
        self.readSettings = readSettings; self.requestAuthorization = requestAuthorization
        self.openSettings = openSettings; self.readTimeout = readTimeout
        super.init(frame: .zero)
        orientation = .vertical; alignment = .leading; spacing = 8
        let heading = NSTextField(labelWithString: "Mac notification permission")
        heading.font = .systemFont(ofSize: 14, weight: .semibold)
        status.font = .systemFont(ofSize: 12)
        status.setAccessibilityLabel("Mac notification permission status")
        checkButton = ClosureButton(title: "Check Mac Notification Permission") { [weak self] in self?.check(announce: true) }
        allowButton = ClosureButton(title: "Allow Mac Notifications…") { [weak self] in self?.allow() }
        allowButton.isHidden = true
        let settingsButton = ClosureButton(title: "Open Mac Notification Settings…") { [weak self] in self?.open() }
        let note = NSTextField(wrappingLabelWithString: "Checking only reads permission. Opening Settings lets you change it. Android notification access is managed separately on your phone.")
        note.font = .systemFont(ofSize: 12); note.textColor = .secondaryLabelColor
        for view in [heading, status, checkButton!, allowButton!, settingsButton, note] {
            addArrangedSubview(view); view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        activationObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.active else { return }
                self.check()
            }
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    deinit { if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) } }

    func setActive(_ value: Bool) {
        guard !stopped, active != value else { return }
        active = value
        if value { check() } else { cancelCheck() }
    }

    func shutdown() {
        stopped = true; active = false
        authorizationTask?.cancel(); authorizationTask = nil
        cancelCheck()
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        activationObserver = nil
    }

    private func cancelCheck() {
        generation = UUID(); operation?.cancel(); operation = nil; timeout?.cancel(); timeout = nil
        updateButtons()
    }

    private func updateButtons() {
        checkButton.isEnabled = !stopped && operation == nil
        allowButton.isEnabled = checkButton.isEnabled && authorizationTask == nil
    }

    private func show(_ message: String, announce: Bool = false) {
        status.stringValue = message
        if announce {
            NSAccessibility.post(element: status, notification: .announcementRequested, userInfo: [
                .announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ])
        }
    }

    private func check(announce: Bool = false, authorizationFailed: Bool = false) {
        guard !stopped else { return }
        cancelCheck()
        let token = generation, read = readSettings
        show("Checking Mac notification permission…")
        operation = Task { [weak self] in
            do {
                let snapshot = try await read()
                guard !Task.isCancelled, let self, !self.stopped, self.generation == token else { return }
                self.cancelCheck()
                self.allowButton.isHidden = snapshot.authorization != .notDetermined
                let message: String
                if snapshot.authorization == .notDetermined, self.authorizationTask != nil {
                    message = "Waiting for macOS notification permission. Respond to the system prompt if it appears. You can check permission again or review it in System Settings."
                } else if authorizationFailed && snapshot.authorization == .notDetermined {
                    message = "Couldn’t request Mac notification permission. Open System Settings → Notifications and select DroidAlly, or try again."
                } else {
                    message = snapshot.message
                }
                self.show(message + "\nLast checked: " + Date().formatted(date: .omitted, time: .standard), announce: announce)
            } catch {
                guard !Task.isCancelled, let self, !self.stopped, self.generation == token else { return }
                self.cancelCheck(); self.allowButton.isHidden = true
                self.show("Couldn’t check Mac notification permission. Try again or open System Settings → Notifications and select DroidAlly.", announce: announce)
            }
        }
        timeout = Task { [weak self, readTimeout] in
            do { try await Task.sleep(nanoseconds: readTimeout) } catch { return }
            guard let self, !self.stopped, self.generation == token else { return }
            self.cancelCheck(); self.allowButton.isHidden = true
            self.show("The Mac notification permission check timed out. Try again or open System Settings → Notifications and select DroidAlly.", announce: announce)
        }
        updateButtons()
    }

    private func allow() {
        guard !stopped, active, !allowButton.isHidden, allowButton.isEnabled else { return }
        let authorize = requestAuthorization
        show("Waiting for macOS notification permission. Respond to the system prompt if it appears. You can check permission again or review it in System Settings.")
        // A permission prompt belongs to macOS and can remain outstanding
        // when this pane is hidden or the user opens System Settings.
        authorizationTask = Task { [weak self] in
            let failed: Bool
            do {
                _ = try await authorize()
                failed = false
            } catch {
                failed = true
            }
            guard !Task.isCancelled, let self, !self.stopped else { return }
            self.authorizationTask = nil
            self.updateButtons()
            // The request can report denial as an error. Read the system's
            // authoritative state before offering another initial request.
            if self.active { self.check(announce: true, authorizationFailed: failed) }
        }
        updateButtons()
    }

    private func open() {
        guard !stopped else { return }
        // A completed background read must not overwrite these directions.
        cancelCheck()
        if openSettings() {
            show("Opened System Settings → Notifications. Select DroidAlly to review Allow Notifications and the notification style. Return here to refresh the status.", announce: true)
        } else {
            show("Couldn’t open Mac Notification Settings. Open System Settings → Notifications manually, then select DroidAlly.", announce: true)
        }
    }
}
