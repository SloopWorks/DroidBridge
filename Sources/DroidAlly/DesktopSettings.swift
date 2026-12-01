import AppKit
import AnonymousUsage
import DroidAllyCore

@MainActor private final class DesktopSettingsTabs: NSTabViewController {
    var selectionChanged: ((Int) -> Void)?
    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        selectionChanged?(selectedTabViewItemIndex)
    }
}

/// Application defaults live here; the main device context owns phone policies.
@MainActor final class DesktopSettingsWindowController: NSWindowController {
    private weak var launcher: LauncherController?
    private let tabs = DesktopSettingsTabs()
    private let quickEnabled = NSButton(checkboxWithTitle: "Open automatically when my device connects", target: nil, action: nil)
    private let quickTarget = NSPopUpButton()
    private let quickSummary = NSTextField(wrappingLabelWithString: "")
    private let quickStatus = NSTextField(wrappingLabelWithString: "")
    private let quickShortcutIssue = LauncherUI.label("", secondary: true)
    private var quickNow: ClosureButton!
    private var quickChoose: ClosureButton!
    private var quickRetry: ClosureButton!
    private let usageStatus = NSTextField(wrappingLabelWithString: "")
    private var retryUsageWithdrawal: NSButton?
    private let deviceNote = NSTextField(wrappingLabelWithString: "")
    private let generalPreferenceFeedback = LauncherUI.label("", size: 12, secondary: true)
    private let integrationPreferenceFeedback = LauncherUI.label("", size: 12, secondary: true)
    static var defaults: UserDefaults {
        if let scope = CompanionQAScope.current,
           let scoped = UserDefaults(suiteName: "com.sloopworks.droidally.desktop.qa.\(scope.serviceSuffix)") { return scoped }
        return .standard
    }
    static func applyDefaults(to launcher: LauncherController) {
        launcher.backendPicker.selectItem(at: defaults.string(forKey: "desktop.defaultBackend") == "scrcpy" ? 1 : 0)
        launcher.reconnect.state = defaults.object(forKey: "desktop.reconnect") == nil || defaults.bool(forKey: "desktop.reconnect") ? .on : .off
    }
    init(launcher: LauncherController) {
        self.launcher = launcher
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 610, height: 470), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "DroidAlly Settings"; window.isReleasedWhenClosed = false
        super.init(window: window)
        tabs.tabStyle = .toolbar
        quickTarget.addItems(withTitles: QuickAccessController.Target.allCases.map(\.title))
        quickTarget.setAccessibilityLabel("Quick Access target")
        quickEnabled.target = self; quickEnabled.action = #selector(saveQuickAccess)
        quickTarget.target = self; quickTarget.action = #selector(saveQuickAccess)
        quickChoose = ClosureButton(title: "Use Selected Device and App") { [weak self, weak launcher] in
            launcher?.quickAccess.saveSelection(); self?.refresh()
        }
        quickNow = ClosureButton(title: "Open Now") { [weak launcher] in launcher?.quickAccess.open() }
        quickRetry = ClosureButton(title: "Retry Saving Automatic Opening") { [weak launcher] in launcher?.quickAccess.persist() }
        tabs.addTabViewItem(page("General", symbol: "gearshape", views: [
            heading("Quick Access"), quickEnabled,
            note("Bring your chosen window to the front once the saved device is connected and ready. This does not unlock your phone."),
            label("Bring to front"), quickTarget, quickSummary, quickChoose, quickStatus, quickRetry, quickShortcutIssue,
            quickNow,
            heading("New app windows"), note("These defaults apply to newly opened Android app windows. Running windows keep their current configuration."),
            label("Rendering backend"), launcher.backendPicker, launcher.decorationsPreference, generalPreferenceFeedback,
            heading("Recovery"), launcher.reconnect,
            note("Reconnect restores interrupted sessions when their device is ready. It does not replay an uncertain phone action."),
            heading("Device settings"), deviceNote,
            ClosureButton(title: "Open Device Settings…") { [weak launcher] in launcher?.showWorkspace(.deviceSettings) }
        ]))
        var integrations: [NSView] = [
            heading("Android apps in Spotlight"), launcher.bulkPreference, integrationPreferenceFeedback,
            note("This enables managed Android app launchers on this Mac. Per-app availability is chosen in Apps; device-wide creation and results are in Device Settings. Existing running apps remain protected."),
            ClosureButton(title: "Manage Device Apps…") { [weak launcher] in launcher?.showWorkspace(.deviceSettings) },
            heading("Pairing and permissions"),
            note("Android debugging authorization and optional Android-app pairing are separate. Review saved pairings in Devices and notification permissions in Notifications."),
            ClosureButton(title: "Manage Devices…") { [weak launcher] in launcher?.showWorkspace(.devices) }
        ]
        if !launcher.isWrapper, let meter = DesktopUsage.shared.meter {
            let local = DesktopUsage.shared.isLocalVerification
            let consent = NSButton(checkboxWithTitle: local ? "Share local usage summary" : "Share usage totals with SloopWorks", target: self, action: #selector(updateUsageConsent(_:)))
            consent.isEnabled = false
            let retry = ClosureButton(title: "Retry Turning Off Usage Statistics") { [weak self, weak consent] in
                guard let self, let consent else { return }
                self.changeUsageConsent(false, button: consent)
            }
            retry.isHidden = true
            retryUsageWithdrawal = retry
            usageStatus.isHidden = true
            meter.readConsentStatus { [weak self] result in
                self?.showUsageConsent(result, button: consent)
            }
            integrations.append(contentsOf: [
                heading(local ? "Local usage verification" : "Usage statistics"), consent,
                note(local ? "Send foreground session counts, foreground minutes and native video starts to the receiver on this Mac. Turn this off to stop reporting and clear pending counts." : "Send at most one summary per day with foreground session counts, active minutes and native video starts. Reports omit identifiers. The receiving network sees your IP address. Turn this off to stop reporting and clear pending counts.")
            ])
            integrations.append(contentsOf: [usageStatus, retry])
            if local {
                integrations.append(ClosureButton(title: "Send Usage Summary") { DesktopUsage.shared.meter?.sendPending() })
            }
        } else if !launcher.isWrapper, let withdrawalMeter = DesktopUsage.shared.withdrawalMeter {
            let withdraw = ClosureButton(title: "Turn Off Saved Usage Reporting") { [weak self] in
                self?.withdrawSavedUsageConsent()
            }
            withdraw.isHidden = true
            retryUsageWithdrawal = withdraw
            usageStatus.isHidden = true
            withdrawalMeter.readStoredConsentStatus { [weak self] result in
                self?.showSavedUsageConsent(result)
            }
            integrations.append(contentsOf: [
                heading("Usage statistics"), note("Usage reporting is off in this build."), usageStatus, withdraw
            ])
        }
        tabs.addTabViewItem(page("Integration", symbol: "magnifyingglass", views: integrations))
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let identity = version.map { "Version \($0) · Build \(build ?? "unknown")" } ?? "Development build"
        tabs.addTabViewItem(page("About", symbol: "info.circle", views: [
            heading("DroidAlly"), label(identity), note("Android apps run on your Android device and appear in Mac windows. Pairing is local device trust; no online account is required."),
            ClosureButton(title: "Privacy Notice…") { Self.openResource("PRIVACY", extension: "md") },
            ClosureButton(title: "Third-Party Notices…") { Self.openNotices() },
            ClosureButton(title: "Support…") { Self.openSupport() },
            ClosureButton(title: "Release Information…") { [weak launcher] in launcher?.showWorkspace(.delivery) },
            note(launcher.isWrapper
                 ? "Open the main DroidAlly app to check for updates."
                 : "Choose Check for Updates from the DroidAlly menu to find a newer installer. Installation is manual.")
        ]))
        window.contentViewController = tabs; window.center()
        tabs.selectionChanged = { [weak self] index in
            guard let self, self.tabs.tabViewItems.indices.contains(index) else { return }
            Self.defaults.set(index, forKey: "desktop.settingsPane")
            self.window?.title = "\(self.tabs.tabViewItems[index].label) — DroidAlly Settings"
        }
        tabs.selectedTabViewItemIndex = max(0, min(tabs.tabViewItems.count - 1, Self.defaults.integer(forKey: "desktop.settingsPane")))
        tabs.selectionChanged?(tabs.selectedTabViewItemIndex)
        launcher.backendPicker.target = self; launcher.backendPicker.action = #selector(saveDefaults)
        launcher.reconnect.target = self; launcher.reconnect.action = #selector(saveDefaults)
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    @objc private func updateUsageConsent(_ sender: NSButton) {
        changeUsageConsent(sender.state == .on, button: sender)
    }

    private func changeUsageConsent(_ enabled: Bool, button: NSButton) {
        button.isEnabled = false
        retryUsageWithdrawal?.isEnabled = false
        DesktopUsage.shared.setConsent(enabled) { [weak self] result in
            self?.showUsageConsent(result, button: button)
        }
    }

    private func showUsageConsent(_ result: UsageConsentResult, button: NSButton) {
        let unavailable = result.status == .unavailable
        button.allowsMixedState = unavailable
        switch result.status {
        case .enabled: button.state = .on
        case .disabled: button.state = .off
        case .unavailable: button.state = .mixed
        }
        button.isEnabled = !unavailable && !result.purgePending
        retryUsageWithdrawal?.isHidden = button.isEnabled
        retryUsageWithdrawal?.isEnabled = true
        usageStatus.isHidden = button.isEnabled
        usageStatus.stringValue = unavailable
            ? "DroidAlly could not confirm the saved permission. Retry turning off usage statistics."
            : "Reporting is off. Retry to clear the remaining local counters."
    }

    private func withdrawSavedUsageConsent() {
        retryUsageWithdrawal?.isEnabled = false
        DesktopUsage.shared.setConsent(false) { [weak self] result in
            self?.showSavedUsageConsent(result, afterWithdrawal: true)
        }
    }

    private func showSavedUsageConsent(_ result: UsageConsentResult, afterWithdrawal: Bool = false) {
        guard let button = retryUsageWithdrawal else { return }
        button.isEnabled = true
        button.isHidden = false
        usageStatus.isHidden = false
        switch result.status {
        case .enabled:
            button.title = "Turn Off Saved Usage Reporting"
            usageStatus.stringValue = "Older Android app windows may still use saved reporting permission. Turn it off for those windows and clear pending counts."
        case .unavailable:
            button.title = "Retry Turning Off Usage Reporting"
            usageStatus.stringValue = "DroidAlly could not confirm saved reporting permission."
        case .disabled where result.purgePending:
            button.title = "Clear Pending Usage Counts"
            usageStatus.stringValue = "Saved reporting is off. Some local counts still need to be cleared."
        case .disabled:
            button.isHidden = true
            usageStatus.isHidden = !afterWithdrawal
            usageStatus.stringValue = "Saved reporting is off and pending counts were cleared."
        }
    }

    @objc private func saveDefaults() {
        guard let launcher else { return }
        Self.defaults.set(launcher.backend.rawValue, forKey: "desktop.defaultBackend")
        Self.defaults.set(launcher.reconnect.state == .on, forKey: "desktop.reconnect")
        launcher.updateLauncherPresentation()
    }
    @objc private func saveQuickAccess() {
        guard let quick = launcher?.quickAccess else { return }
        quick.enabled = quickEnabled.state == .on
        quick.target = QuickAccessController.Target.allCases[max(0, quickTarget.indexOfSelectedItem)]
        quick.configure(); quick.persist(); refresh()
    }
    func refresh() {
        let preferenceFeedback = launcher?.sharedPreferenceFeedback
        for field in [generalPreferenceFeedback, integrationPreferenceFeedback] {
            field.stringValue = preferenceFeedback ?? ""
            field.isHidden = preferenceFeedback == nil
        }
        if let quick = launcher?.quickAccess {
            let supported = launcher?.isWrapper == false
            let controlAppGuidance = "Configure automatic opening in the DroidAlly control app’s Settings."
            let quickAccessIssue = !supported ? controlAppGuidance : (!quick.enabled ? "Turn on automatic opening to use Quick Access." : nil)
            let isAppTarget = quick.target == .app
            let saveTitle = isAppTarget ? "Use Selected Device and App" : "Use Selected Device"
            let targetSelection = isAppTarget ? "Select a connected device in DroidAlly and select an app in Apps." : "Select a connected device in DroidAlly."
            let savedTargetIssue = quick.target != .control && (quick.serial == nil || (isAppTarget && quick.package == nil))
                ? "\(targetSelection) Then choose \(saveTitle)."
                : nil
            let unsavedSelectionIssue: String?
            if launcher?.selectedDevice?.state != "device" {
                unsavedSelectionIssue = "Select a connected Android device in DroidAlly."
            } else if isAppTarget, launcher?.canLaunchSelectedApp != true {
                unsavedSelectionIssue = "Wait for the selected Android device to be ready, then select an app in Apps."
            } else {
                unsavedSelectionIssue = nil
            }

            quickEnabled.isEnabled = supported
            quickEnabled.state = quick.enabled ? .on : .off
            quickTarget.selectItem(at: QuickAccessController.Target.allCases.firstIndex(of: quick.target) ?? 0)
            setQuickAvailability(quickTarget, issue: quickAccessIssue)
            let openingIssue = quick.isOpening ? QuickAccessController.openingMessage : nil
            setQuickAvailability(quickNow, issue: quickAccessIssue ?? savedTargetIssue ?? openingIssue)
            setQuickAvailability(quickChoose, issue: quickAccessIssue ?? unsavedSelectionIssue)
            quickChoose.title = saveTitle
            quickSummary.stringValue = quick.target == .control ? "DroidAlly control app · \(quick.deviceName)" : (quick.target == .app ? "\(quick.appName) · \(quick.deviceName)" : "Current screen · \(quick.deviceName)")
            let waitingForDevice = quick.enabled && quick.serial == nil
            if !supported { quickStatus.stringValue = controlAppGuidance }
            else if waitingForDevice { quickStatus.stringValue = "\(targetSelection) Then choose \(saveTitle) to finish turning on automatic opening." }
            else if let issue = quick.persistenceIssue ?? (quick.enabled ? savedTargetIssue : nil) { quickStatus.stringValue = issue }
            else if quick.enabled, let openingIssue { quickStatus.stringValue = openingIssue }
            else if quick.isSaving { quickStatus.stringValue = "Saving automatic opening settings…" }
            else if quick.checkingBackgroundService { quickStatus.stringValue = "Checking automatic opening after quit…" }
            else { quickStatus.stringValue = quick.message }
            quickRetry.isHidden = !supported || quick.persistenceIssue == nil || waitingForDevice
            quickShortcutIssue.stringValue = supported ? quick.shortcutIssue ?? "" : ""
            quickShortcutIssue.isHidden = quickShortcutIssue.stringValue.isEmpty
        }
        deviceNote.stringValue = launcher?.selectedDevice.map { "Selected device: \($0.model.replacingOccurrences(of: "_", with: " "))\nAudio, phone-screen policy and performance profile belong to this device." } ?? "Select a device in the main window to configure audio, phone-screen policy and performance."
    }
    private func setQuickAvailability(_ control: NSControl, issue: String?) {
        control.isEnabled = issue == nil
        control.toolTip = issue
        control.setAccessibilityHelp(issue)
    }
    private func heading(_ text: String) -> NSTextField { LauncherUI.label(text, size: 15, weight: .semibold) }
    private func label(_ text: String) -> NSTextField { LauncherUI.label(text, size: 13) }
    private func note(_ text: String) -> NSTextField { LauncherUI.label(text, size: 12, secondary: true) }
    private func page(_ title: String, symbol: String, views: [NSView]) -> NSTabViewItem {
        let controller = NSViewController(); let scroll = NSScrollView()
        LauncherUI.document(LauncherUI.column(views, spacing: 14), in: scroll, padding: 24)
        controller.view = scroll
        let item = NSTabViewItem(viewController: controller); item.label = title; item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        return item
    }
    private static var sourceRoot: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    static func openResource(_ name: String, extension ext: String) {
        let bundle = Bundle.main
        var url = bundle.url(forResource: name, withExtension: ext)
        if url == nil, bundle.bundleURL.pathExtension != "app" {
            let developmentFile = sourceRoot.appendingPathComponent("\(name).\(ext)")
            if FileManager.default.isReadableFile(atPath: developmentFile.path) { url = developmentFile }
        }
        if let url, NSWorkspace.shared.open(url) { return }

        let topic = name == "PRIVACY" ? "Privacy Notice" : "DroidAlly Help"
        let guidance: String
        if url != nil {
            guidance = "Find this app in Finder, Control-click it, and choose Show Package Contents. Open Contents → Resources → \(name).\(ext) in a text editor."
        } else if bundle.url(forResource: "launch", withExtension: "json") != nil {
            guidance = "Use the Help menu in the main DroidAlly app. Create or update this Android app launcher from DroidAlly to refresh its documents."
        } else {
            guidance = "Reinstall DroidAlly to restore its bundled documents."
        }
        openFailureAlert(topic: topic, guidance: guidance).runModal()
    }

    static func openNotices(
        bundle: Bundle = .main,
        openURL: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) },
        present: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    ) {
        let installed = bundle.bundleURL.pathExtension == "app"
        let bundled = bundle.resourceURL?.appendingPathComponent("licenses", isDirectory: true)
        let development = installed ? nil : sourceRoot.appendingPathComponent("Resources/licenses", isDirectory: true)
        let folder = [bundled, development].compactMap { $0 }.first { url in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
        let guidance: String
        if let folder {
            if openURL(folder) { return }
            guidance = "In Finder, choose Go → Go to Folder and enter this path.\n\n\(folder.path)"
        } else if bundle.url(forResource: "launch", withExtension: "json") != nil {
            guidance = "Choose Help → Third-Party Notices in the main DroidAlly app. Create or update this Android app launcher from DroidAlly to restore its notices."
        } else if installed {
            guidance = "Reinstall DroidAlly to restore its bundled notices."
        } else {
            guidance = "Run DroidAlly from a checkout that includes the Resources/licenses folder."
        }
        _ = present(openFailureAlert(topic: "Third-Party Notices", guidance: guidance))
    }

    static func openSupport(
        openURL: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) },
        present: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() },
        copy: @MainActor (String) -> Void = { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    ) {
        let url = URL(string: "https://github.com/SloopWorks/DroidBridge/issues")!
        guard !openURL(url) else { return }
        let alert = openFailureAlert(topic: "DroidAlly Support",
                                     guidance: "Copy the link and paste it into your browser.\n\n\(url.absoluteString)")
        alert.addButton(withTitle: "Copy Support Link")
        alert.addButton(withTitle: "Close")
        if present(alert) == .alertFirstButtonReturn { copy(url.absoluteString) }
    }

    private static func openFailureAlert(topic: String, guidance: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Couldn’t open \(topic)."
        alert.informativeText = guidance
        return alert
    }
}
