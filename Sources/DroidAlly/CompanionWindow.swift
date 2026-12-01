import AppKit
import UserNotifications
import UniformTypeIdentifiers
import DroidAllyCore

enum CompanionPage: String, CaseIterable {
    case connection, apps, sessions, handoff, notifications, performance, diagnostics, delivery
}

enum CompanionTaskCommand: String, CaseIterable {
    case sendText, sendWebLink, sendClipboard, sendFile, refreshInbox, refreshNotifications, refreshDiagnostics, exportDiagnostics, refreshRelease
    var title: String {
        switch self {
        case .sendText: return "Send Text"
        case .sendWebLink: return "Send Web Link"
        case .sendClipboard: return "Send Clipboard"
        case .sendFile: return "Send File…"
        case .refreshInbox: return "Refresh Inbox"
        case .refreshNotifications: return "Refresh Notifications"
        case .refreshDiagnostics: return "Refresh Diagnostics"
        case .exportDiagnostics: return "Export Report…"
        case .refreshRelease: return "Refresh Release Details"
        }
    }
    var page: CompanionPage {
        switch self {
        case .sendText, .sendWebLink, .sendClipboard, .sendFile, .refreshInbox: return .handoff
        case .refreshNotifications: return .notifications
        case .refreshDiagnostics, .exportDiagnostics: return .diagnostics
        case .refreshRelease: return .delivery
        }
    }
}

struct CompanionAppPresentation {
    let exported: Bool
    let favorite: Bool
    let pending: Bool
    let updating: Bool
    let exportMessage: String?
}

@MainActor final class CompanionWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private enum SetupAction {
        case refreshDevices, selectDevice, wifi, install, open, pair, reconnect, checkSavedPairing, browseApps

        var title: String {
            switch self {
            case .refreshDevices: return "Refresh Devices"
            case .selectDevice: return "Choose Android Device…"
            case .wifi: return "Connect over Wi-Fi…"
            case .install: return "Install / Update Android Companion"
            case .open: return "Open Android Companion"
            case .pair: return "Pair Companion…"
            case .reconnect: return "Connect Companion"
            case .checkSavedPairing: return "Find Saved Pairing"
            case .browseApps: return "Browse Android Apps"
            }
        }
    }

    private enum CompanionInstallation: Equatable {
        case unchecked, checking, missing, installed, opened, unknown
    }

    private static let companionPackage = "com.sloopworks.droidally"
    private static let installCompanionInMain = "Open the main DroidAlly app on your Mac. In Devices, select this phone, then choose Install / Update Android Companion."
    private static let minimumCompanionAPI = 33
    private let adapter: CompanionDesktopAdapter
    private let embedded: Bool
    private let contentRoot = LauncherBackground()
    private weak var hostWindow: NSWindow?
    private var activePage: CompanionPage?
    private var hostSerial: String?
    private var managingSavedPairing = false
    private var setupProbeDevice: AndroidDevice?
    private var companionInstallation = CompanionInstallation.unchecked
    private var setupProbe: Task<Void, Never>?
    private var primarySetupAction: SetupAction?
    private var alternativeSetupButtons: [SetupAction: NSButton] = [:]
    private var alternativeSetupRows: [NSStackView] = []
    private lazy var primarySetupButton = button("") { [weak self] in
        guard let self, let action = self.primarySetupAction else { return }
        self.performSetupAction(action)
    }
    private lazy var setupHeading = label("", heading: true)
    private lazy var setupInstructions = label("")
    private lazy var trustInstructions = label("")
    private lazy var disconnectCompanionButton = button("Disconnect Companion") { [weak self] in self?.disconnectCompanion() }
    private lazy var forgetPairingButton = button("Forget Pairing on This Mac…") { [weak self] in self?.forgetPairing() }
    private lazy var refreshTrustsButton = button("Refresh Trusted Macs") { [weak self] in self?.loadTrusts() }
    private var deviceSettingsContent: NSStackView?
    private var taskButtons: [CompanionTaskCommand: NSButton] = [:]
    private weak var deviceSettingsHeader: NSView?
    var onCatalogChange: (() -> Void)?
    var favoriteAppPackages: Set<String> { favoritePackages }
    private let phones = NSPopUpButton(), adbDevices = NSPopUpButton()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let tabs = NSTabView()
    private let navigation = NSStackView()
    private var navigationButtons: [NSButton] = []
    private let appSearch = NSSearchField(), appTable = NSTableView()
    private lazy var refreshCatalogButton = button("Refresh Catalog") { [weak self] in self?.loadCatalog() }
    private let appStatus = NSTextField(wrappingLabelWithString: "Load the paired phone's app catalog. Cached icons appear as they arrive.")
    private let appContent = NSStackView(), trusts = NSStackView(), sessions = NSStackView(), inbox = NSStackView()
    private struct SessionStopTarget: Equatable {
        let deviceID: String
        let trustID: String
        let sessionID: UUID
        let owner: CompanionBrokerOwner
        let generation: Int64

        init?(_ value: [String: CompanionJSON], trustID: String?) {
            guard let trustID, let deviceID = value["device_id"]?.string,
                  let sessionID = value["session_id"]?.string.flatMap(UUID.init(uuidString:)),
                  let owner = value["owner"]?.object,
                  let pid = owner["pid"]?.number.flatMap({ Int32(exactly: $0) }), pid > 0,
                  let start = owner["start"]?.number.flatMap({ UInt64(exactly: $0) }), start > 0,
                  let generation = value["generation"]?.number.flatMap({ Int64(exactly: $0) }), generation > 0 else { return nil }
            self.deviceID = deviceID
            self.trustID = trustID
            self.sessionID = sessionID
            self.owner = CompanionBrokerOwner(pid: pid, start: start)
            self.generation = generation
        }

        var payload: [String: CompanionJSON] {
            ["device_id": .string(deviceID), "session_id": .string(sessionID.uuidString.lowercased()),
             "expected_owner": .object(["pid": .number(Double(owner.pid)), "start": .number(Double(owner.start))]),
             "expected_generation": .number(Double(generation)), "expected_trust_id": .string(trustID)]
        }
    }
    private struct SessionStopControl {
        let target: SessionStopTarget?
        let row: [String: CompanionJSON]
        let button: NSButton
        let guidance: NSTextField
    }
    private var sessionStopControls: [SessionStopControl] = []
    private var sessionStopActionToken: UUID?
    private let pendingPairings = NSStackView()
    private var savedPairingPickerRow: NSStackView?
    private var savedPairingActions: NSStackView?
    private let hostRegistration = NSTextField(wrappingLabelWithString: "")
    private lazy var retryHostButton = button("Retry Mac Launch Registration") { [weak self] in
        guard let self else { return }
        if adapter.showsBrokerSetup { adapter.retryBrokerSetup() }
        else { adapter.retryHostRegistration() }
    }
    private var presentedPendingPairings: [CompanionDesktopPendingPairing] = []
    private let transferStatus = NSTextField(wrappingLabelWithString: "Files are limited to 50 MiB and verified by SHA-256. Received content is never opened automatically.")
    private lazy var handoffAvailability = label("")
    private lazy var cancelTransferButton = button("Cancel Transfer") { [weak self] in self?.transfers.cancel() }
    private lazy var retryConfirmationButton = button("Retry File Confirmation") { [weak self] in
        guard let self else { return }
        self.transfers.retryConfirmation(for: self.phone)
    }
    private lazy var dismissConfirmationButton = button("Dismiss File Confirmation") { [weak self] in self?.transfers.dismissConfirmation() }
    private lazy var revealFileButton = button("Reveal Saved File") { [weak self] in self?.transfers.revealSavedFile() }
    private lazy var clearInboxButton = button("Clear Inbox…") { [weak self] in self?.clearInbox() }
    private let outgoing = HandoffDraftTextView()
    private let profile = NSPopUpButton()
    private lazy var performanceAvailability = label("")
    private lazy var applyProfileButton = button("Apply to New App Windows") { [weak self] in self?.setProfile() }
    private lazy var refreshHealthButton = button("Refresh Battery, Thermal and Network Status") { [weak self] in self?.loadDiagnostics() }
    private lazy var healthAvailability = label("")
    private let diagnostics = NSTextView()
    private lazy var diagnosticsAvailability = label("")
    private let diagnosticsScroll = NSScrollView()
    private static let unknownHealthStatus = "Battery, charging, thermal and network status: unknown."
    private let health = NSTextField(wrappingLabelWithString: CompanionWindowController.unknownHealthStatus)
    private let notificationOptIn = NSButton(checkboxWithTitle: "Mirror permitted phone notifications", target: nil, action: nil)
    private let notificationFilters = NSTextField(string: "")
    private let notificationSearch = NSSearchField(), notificationTable = CompanionNotificationAppTable()
    private var notificationSelection = Set<String>(), notificationApps: [CompanionApp] = []
    private let notificationStatus = NSTextField(wrappingLabelWithString: "")
    private lazy var reloadNotificationSettings = button("Reload Saved Settings") { [weak self] in self?.refreshNotificationPolicy(force: true) }
    private lazy var applyNotificationSettings = button("Apply Notification Settings") { [weak self] in self?.setNotifications() }
    private lazy var resetNotificationDraft = button("Discard Changes") { [weak self] in self?.discardNotificationDraft() }
    private var notificationEditor: NSStackView?
    private var notificationPolicy: CompanionNotificationPolicy?
    private var notificationDraftBase: CompanionNotificationPolicy?
    private var notificationDraftPackages: [String]? = []
    private var notificationPolicyTask: Task<Void, Never>?
    private var notificationOperation = UUID()
    private var notificationReadAfter = -Double.infinity
    private var notificationEvidenceReadAfter = -Double.infinity
    private var notificationReadFailed = false
    private var notificationIsSaving = false
    private var notificationSaveNotice: String?
    private let notificationItems = NSStackView()
    private lazy var offlineNotificationInbox = label("You can refresh notifications already saved on this Mac while the phone is offline.")
    private let notificationActionStatus = NSTextField(wrappingLabelWithString: "")
    private let macNotificationPermission: MacNotificationPermissionView
    private static let releasePrompt = "Refresh to see the current version, system requirements and installer details."
    private let delivery = NSTextField(wrappingLabelWithString: CompanionWindowController.releasePrompt)
    private let releaseActionStatus = NSTextField(wrappingLabelWithString: "")
    private let openReleaseURL: @MainActor (URL) -> Bool
    private let copyReleaseText: @MainActor (String) -> Bool
    private var releaseTask: Task<Void, Never>?
    private var downloadURL: URL?
    private var downloadButton: NSButton?, copyDownloadButton: NSButton?
    private let progress = NSProgressIndicator()
    private var selectedID: String?
    private var apps: [CompanionApp] = [], filtered: [CompanionApp] = []
    private var appsProjectionDirty = true
    private var notificationProjectionDirty = true
    private var selection: [String: Bool] = [:]
    private var pendingExports = Set<String>()
    private var lastExportUpdate: (package: String, message: String, running: Bool)?
    private var icons: [String: NSImage] = [:], iconTasks: [String: Task<Void, Never>] = [:]
    private var iconQueue: [(String, String)] = []
    private var action: Task<Void, Never>?, refresh: Task<Void, Never>?, catalogTask: Task<Void, Never>?, pairingTask: Task<Void, Never>?
    private var scanner: CompanionPairingScanner?, wireless: CompanionWirelessSetup?
    private var presentedCatalogOrigin: String?
    private var catalogToken = UUID(), changingPhone = false, stopped = false
    private var items: [[String: CompanionJSON]] = []
    private enum InboxRowKey: Hashable { case id(String), position(Int) }
    private struct InboxRow {
        let item: [String: CompanionJSON]
        let token: UUID
        let view: NSView
        var fileButton: NSButton?
        var localButtons: [NSButton] = []
        var notificationButtons: [(button: NSButton, package: String)] = []
    }
    private var inboxRows: [InboxRowKey: InboxRow] = [:]
    private lazy var emptyHandoff = label("No received items. Use Android's Share → DroidAlly or its explicit clipboard action.")
    private lazy var emptyNotifications = label("No mirrored notifications.")
    private var inboxToken = UUID()
    private var inboxLoadingToken: UUID?
    private var inboxReadToken: UUID?
    private enum InboxClearPhase: Equatable { case clearing, awaitingRefresh }
    private var inboxClear: (token: UUID, phase: InboxClearPhase)?
    private var mirrorShown = Set<String>()
    private var mirrorShownOldestFirst: [String] = []
    private var mirrorInFlight = Set<String>()
    private var lastInboxMS = -Double.infinity
    private var presentedDevices: [CompanionDesktopDevice] = []
    private var presentedBrokerUnavailable = false
    private var presentedADBDevices: [AndroidDevice] = []
    private var presentedSessions: [[String: CompanionJSON]] = []
    private var presentedSessionPhone: String?
    private var presentedProfile: CompanionPerformanceProfile?
    private var presentedNotificationTrust: String?
    private var favoritePackages = Set<String>()
    private lazy var transfers = CompanionTransfers(broker: adapter.broker)
    private var notificationIntent = UUID()
    private var actionToken = UUID(), windowClosed = false
    private let notificationsAuthorized: @MainActor () async -> Bool
    private let postNotification: @MainActor (UNNotificationRequest) async throws -> Void
    private let removeNotifications: @MainActor ([String]) -> Void

    init(adapter: CompanionDesktopAdapter, embedded: Bool = false, authorizeNotifications: @escaping @MainActor () async throws -> Bool = {
        try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }, notificationsAuthorized: @escaping @MainActor () async -> Bool = {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .authorized
    }, postNotification: @escaping @MainActor (UNNotificationRequest) async throws -> Void = {
        try await UNUserNotificationCenter.current().add($0)
    }, removeNotifications: @escaping @MainActor ([String]) -> Void = {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: $0)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: $0)
    }, openReleaseURL: @escaping @MainActor (URL) -> Bool = {
        NSWorkspace.shared.open($0)
    }, copyReleaseText: @escaping @MainActor (String) -> Bool = {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString($0, forType: .string)
    }) {
        self.adapter = adapter; self.embedded = embedded
        self.openReleaseURL = openReleaseURL; self.copyReleaseText = copyReleaseText
        self.macNotificationPermission = MacNotificationPermissionView(requestAuthorization: authorizeNotifications)
        self.notificationsAuthorized = notificationsAuthorized; self.postNotification = postNotification; self.removeNotifications = removeNotifications
        let window: NSWindow? = embedded ? nil : NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 760), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window?.title = "DroidAlly Companion"; window?.contentMinSize = NSSize(width: 700, height: 570); window?.isReleasedWhenClosed = false; window?.center()
        window?.contentView = contentRoot
        super.init(window: window)
        window?.delegate = self
        build()
        transfers.onChange = { [weak self] in
            guard let self else { return }
            self.transferStatus.stringValue = self.transfers.message
            self.updateTransferButtons()
        }
        adapter.onChange = { [weak self] in self?.refreshState() }
        refresh = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.stopped else { return }
                if self.surfaceVisible { self.refreshState(); if CompanionClock.nowMS() - self.lastInboxMS >= 3000 { await self.loadInbox() } }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        refreshState()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    override func showWindow(_ sender: Any?) {
        windowClosed = false; super.showWindow(sender); adapter.catalogVisibilityChanged()
        if !embedded { macNotificationPermission.setActive(tabs.selectedTabViewItem?.identifier as? String == "Notifications") }
        refreshState()
        refreshNotificationPolicy()
    }
    private var surfaceVisible: Bool {
        let owner = embedded ? hostWindow : window
        return !stopped && !windowClosed && owner?.isVisible == true && owner?.isMiniaturized != true && (!embedded || activePage != nil)
    }
    private var visibleCatalogTable: CompanionPage? {
        guard surfaceVisible else { return nil }
        // The embedded Apps workspace presents LauncherController's table.
        // This controller still supplies its model, but never draws a second table there.
        if embedded { return activePage == .notifications ? .notifications : nil }
        switch tabs.selectedTabViewItem?.identifier as? String {
        case "Apps": return .apps
        case "Notifications": return .notifications
        default: return nil
        }
    }
    var catalogDeviceID: String? {
        surfaceVisible && (!embedded || activePage == .apps || activePage == .notifications) ? selectedID : nil
    }
    var catalogReceivesPartialResults: Bool {
        guard surfaceVisible else { return false }
        // The embedded Apps route uses the launcher's own table. This
        // controller supplies its Favorites and Spotlight state at completion.
        if embedded { return activePage == .notifications }
        let tab = tabs.selectedTabViewItem?.identifier as? String
        return tab == "Apps" || tab == "Notifications"
    }
    /// Pages retain their action controllers while the workspace changes routes.
    /// Embedded mode never allocates or presents another NSWindow.
    func embeddedView(for page: CompanionPage) -> NSView {
        selectPage(CompanionPage.allCases.firstIndex(of: page) ?? 0)
        return contentRoot
    }
    func setHostContext(window: NSWindow?, activePage: CompanionPage?, selectedSerial: String?) {
        guard embedded else { return }
        let changedSelection = hostSerial != selectedSerial
        let leavingPage = self.activePage != activePage
        let leavingConnection = self.activePage == .connection && activePage != .connection
        hostWindow = window; self.activePage = activePage; hostSerial = selectedSerial
        windowClosed = false
        macNotificationPermission.setActive(activePage == .notifications && window?.isVisible == true)
        if changedSelection || leavingConnection {
            notificationIntent = UUID(); actionToken = UUID()
            action?.cancel(); action = nil; pairingTask?.cancel(); progress.stopAnimation(nil)
            status.stringValue = ""
        }
        if changedSelection || (managingSavedPairing && leavingConnection) {
            managingSavedPairing = false
            selectedID = selectedSerial.flatMap { adapter.device(for: $0)?.id }
            clearPhoneContent()
        }
        // The scanner stays pinned to its original serial through transport changes.
        if leavingPage {
            notificationIntent = UUID()
            if activePage == .notifications { notificationReadAfter = -.infinity }
            if activePage != .connection { scanner?.close() }
            resetSetupProbe()
            if activePage == .connection { status.stringValue = "" }
        }
        refreshState(); adapter.catalogVisibilityChanged()
    }
    func hostWindowClosed() {
        activePage = nil
        windowWillClose(Notification(name: NSWindow.willCloseNotification))
    }
    func appPresentation(package: String) -> CompanionAppPresentation? {
        guard let app = apps.first(where: { $0.packageName == package }) else { return nil }
        let update = lastExportUpdate?.package == package ? lastExportUpdate : nil
        return .init(exported: selection[package] ?? app.exportToMac ?? true, favorite: favoritePackages.contains(package),
                     pending: pendingExports.contains(package), updating: update?.running == true, exportMessage: update?.message)
    }
    func setAppExport(package: String, selected: Bool) {
        guard let app = apps.first(where: { $0.packageName == package }) else { return }
        setExport(app, selected: selected)
    }
    func toggleAppFavorite(package: String) {
        guard apps.contains(where: { $0.packageName == package }) else { return }
        toggleFavorite(package)
    }
    func setDeviceSettingsHeader(_ view: NSView) {
        guard deviceSettingsHeader !== view, let content = deviceSettingsContent else { return }
        if let previous = deviceSettingsHeader { content.removeArrangedSubview(previous); previous.removeFromSuperview() }
        deviceSettingsHeader = view
        content.insertArrangedSubview(view, at: 0)
        view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
    }
    func canPerform(_ command: CompanionTaskCommand) -> Bool {
        updateTaskButtonEnablement()
        let currentPage: CompanionPage?
        if embedded { currentPage = activePage }
        else if let selected = tabs.selectedTabViewItem, let index = tabs.tabViewItems.firstIndex(where: { $0 === selected }), CompanionPage.allCases.indices.contains(index) { currentPage = CompanionPage.allCases[index] }
        else { currentPage = nil }
        guard surfaceVisible, currentPage == command.page, let button = taskButtons[command] else { return false }
        return button.isEnabled && !button.isHiddenOrHasHiddenAncestor
    }
    func perform(_ command: CompanionTaskCommand) {
        guard canPerform(command) else { return }
        taskButtons[command]?.performClick(nil)
    }
    private func updateTaskButtonEnablement() {
        let idle = !stopped && action == nil
        renderDeviceSetup(idle: idle && pairingTask == nil)
        let unavailable = companionUnavailableMessage
        let brokerIssue = adapter.brokerUnavailableMessage
        let hasDiagnosticReport = !diagnostics.string.isEmpty
        let waitForAction = idle ? nil : "Wait for the current action to finish."
        let refreshDiagnosticsIssue = diagnosticsIssue ?? waitForAction
        let exportDiagnosticsIssue = hasDiagnosticReport ? waitForAction : (refreshDiagnosticsIssue ?? "Choose Refresh Diagnostics before exporting.")
        let hasSavedInbox = phone?.paired == true && phone?.trustID != nil
        let inboxRefreshIssue: String?
        if let brokerIssue { inboxRefreshIssue = brokerIssue }
        else if !hasSavedInbox { inboxRefreshIssue = "Pair the Android phone in Devices to refresh its saved items." }
        else if inboxLoadingToken == inboxToken { inboxRefreshIssue = "Refreshing saved items…" }
        else { inboxRefreshIssue = waitForAction }
        offlineNotificationInbox.isHidden = !hasSavedInbox || brokerIssue != nil || phone?.connected != false
        for (command, button) in taskButtons {
            switch command {
            case .refreshRelease: button.isEnabled = !stopped && releaseTask == nil
            case .refreshDiagnostics, .exportDiagnostics:
                let issue = command == .refreshDiagnostics ? refreshDiagnosticsIssue : exportDiagnosticsIssue
                button.isEnabled = issue == nil
                button.toolTip = issue
                button.setAccessibilityHelp(issue)
            case .refreshInbox, .refreshNotifications:
                button.isEnabled = inboxRefreshIssue == nil
                let offlineHelp = command == .refreshNotifications && !offlineNotificationInbox.isHidden
                    ? offlineNotificationInbox.stringValue : nil
                let help = inboxRefreshIssue ?? offlineHelp
                button.toolTip = help
                button.setAccessibilityHelp(help)
            case .sendText, .sendWebLink, .sendClipboard:
                let issue = handoffCapabilityIssue(command == .sendClipboard ? "clipboard" : "share")
                button.isEnabled = idle && issue == nil
                button.toolTip = issue
                button.setAccessibilityHelp(issue)
            case .sendFile: break
            }
        }
        let clearIssue = inboxActionBlocker ?? brokerIssue
        clearInboxButton.isEnabled = idle && clearIssue == nil && phone?.paired == true && phone?.trustID != nil && !items.isEmpty && inboxLoadingToken != inboxToken
        clearInboxButton.toolTip = clearIssue
        clearInboxButton.setAccessibilityHelp(clearIssue)
        refreshCatalogButton.isEnabled = idle && brokerIssue == nil
        refreshCatalogButton.toolTip = brokerIssue
        refreshCatalogButton.setAccessibilityHelp(brokerIssue)
        updateSessionStopButtons()
        updateNotificationActionButtons()
        updateTransferButtons()
        let diagnosticsMessage: String?
        if let diagnosticsIssue {
            diagnosticsMessage = hasDiagnosticReport ? diagnosticsIssue + " You can still export the last report from this pairing." : diagnosticsIssue
        } else {
            diagnosticsMessage = hasDiagnosticReport || !idle ? nil : "Choose Refresh Diagnostics to collect a report from the connected Android phone."
        }
        diagnosticsAvailability.stringValue = diagnosticsMessage ?? ""
        diagnosticsAvailability.isHidden = diagnosticsMessage == nil
        diagnosticsScroll.isHidden = !hasDiagnosticReport
        let handoffIssue: String?
        if phone?.paired == true, let unavailable {
            handoffIssue = unavailable + " You can still read items already received on this Mac."
        } else if let unavailable {
            handoffIssue = unavailable
        } else {
            let supportsHandoff = ["share", "clipboard", "files"].allSatisfy { phone?.capabilities.contains($0) == true }
            handoffIssue = supportsHandoff ? nil : "Update DroidAlly on your Android phone to use unavailable Handoff actions."
        }
        handoffAvailability.stringValue = handoffIssue ?? ""
        handoffAvailability.isHidden = handoffIssue == nil
        let profileIssue = unavailable ?? (phone?.capabilities.contains("profiles") == true ? nil : "Update DroidAlly on your Android phone to use quality and power profiles.")
        performanceAvailability.stringValue = profileIssue ?? ""
        performanceAvailability.isHidden = profileIssue == nil
        profile.isEnabled = idle && profileIssue == nil
        applyProfileButton.isEnabled = profile.isEnabled
        refreshHealthButton.isEnabled = refreshDiagnosticsIssue == nil
        refreshHealthButton.toolTip = refreshDiagnosticsIssue
        refreshHealthButton.setAccessibilityHelp(refreshDiagnosticsIssue)
        let healthIssue = profileIssue == nil ? diagnosticsIssue : nil
        healthAvailability.stringValue = healthIssue ?? ""
        healthAvailability.isHidden = healthIssue == nil
    }
    private var diagnosticsIssue: String? {
        companionUnavailableMessage ?? (phone?.capabilities.contains("diagnostics") == true ? nil : "Update DroidAlly on your Android phone to read diagnostics.")
    }
    private func handoffCapabilityIssue(_ capability: String) -> String? {
        companionUnavailableMessage ?? (phone?.capabilities.contains(capability) == true ? nil : "Update DroidAlly on the Android phone to use this Handoff action.")
    }
    private var fileTransferBlocker: String? {
        if let issue = handoffCapabilityIssue("files") { return issue }
        if action != nil || transfers.running { return "Wait for the current action to finish." }
        if transfers.confirmationPending { return "Retry or dismiss the pending file confirmation first." }
        return nil
    }
    private var canStartFileTransfer: Bool { !stopped && fileTransferBlocker == nil }
    private func updateTransferButtons() {
        func update(_ button: NSButton, blocker: String?) {
            button.isEnabled = !stopped && blocker == nil
            button.toolTip = blocker
            button.setAccessibilityHelp(blocker)
        }
        if let sendFile = taskButtons[.sendFile] { update(sendFile, blocker: fileTransferBlocker) }
        let inboxBlocker = inboxActionBlocker
        let saveBlocker = inboxBlocker ?? fileTransferBlocker
        for row in inboxRows.values {
            if let save = row.fileButton { update(save, blocker: saveBlocker) }
            for button in row.localButtons { update(button, blocker: inboxBlocker) }
        }
        cancelTransferButton.isEnabled = !stopped && transfers.canCancel
        let canResolve = !stopped && transfers.confirmationPending && !transfers.running
        let retryHelp = adapter.brokerUnavailableMessage ?? transfers.confirmationRetryHelp(for: phone)
        retryConfirmationButton.isEnabled = canResolve && retryHelp == nil
        retryConfirmationButton.toolTip = retryHelp
        retryConfirmationButton.setAccessibilityHelp(retryHelp)
        dismissConfirmationButton.isEnabled = canResolve
        dismissConfirmationButton.isHidden = !transfers.confirmationPending
        revealFileButton.isEnabled = !stopped && transfers.savedDestination != nil
    }
    func windowWillClose(_ notification: Notification) {
        windowClosed = true; notificationIntent = UUID(); actionToken = UUID(); inboxToken = UUID()
        inboxClear = nil
        resetNotificationPolicy(clearDraft: true)
        macNotificationPermission.setActive(false)
        resetSetupProbe()
        if lastExportUpdate?.running == true {
            lastExportUpdate = nil
            onCatalogChange?()
        }
        if releaseTask != nil {
            releaseTask?.cancel()
            releaseTask = nil
            delivery.stringValue = Self.releasePrompt
        }
        action?.cancel(); action = nil; pairingTask?.cancel(); scanner?.close(); progress.stopAnimation(nil); adapter.catalogVisibilityChanged()
    }
    private var phone: CompanionDesktopDevice? { adapter.devices.first { $0.id == selectedID } }
    private var companionUnavailableMessage: String? {
        if let issue = adapter.brokerUnavailableMessage { return issue }
        let section = embedded ? "Devices" : "Connection"
        guard let phone, phone.paired else { return "Pair your Android phone in \(section) to use its DroidAlly companion features." }
        guard phone.connected else { return "Open DroidAlly on your Android phone, then reconnect it in \(section)." }
        return nil
    }
    private var localDefaults: UserDefaults { CompanionQAScope.current.flatMap { UserDefaults(suiteName: "com.sloopworks.droidally.qa.\($0.serviceSuffix)") } ?? .standard }
    private var serial: String? { embedded ? hostSerial : adbDevices.selectedItem?.representedObject as? String ?? adapter.launcher?.selectedDevice?.serial }
    private var setupDiscoveryIssue: String? { adapter.launcher?.deviceDiscoveryIssue }
    private var setupDevice: AndroidDevice? {
        guard setupDiscoveryIssue == nil else { return nil }
        return adapter.launcher?.devices.first { $0.serial == serial }
    }
    private var readySetupDevice: AndroidDevice? {
        guard let setupDevice, setupDevice.state == "device",
              adapter.launcher?.readySerials.contains(setupDevice.serial) == true else { return nil }
        return setupDevice
    }
    private func setupUpgradeGuidance(for device: AndroidDevice) -> String? {
        guard let api = adapter.launcher?.knownAndroidAPI(for: device), api < Self.minimumCompanionAPI else { return nil }
        return "DroidAlly requires Android 13 or later. \(device.model) reports Android API \(api). Update Android and refresh Devices, or connect a supported device."
    }
    private func awaitingSetupAndroidAPI(for device: AndroidDevice) -> Bool {
        guard let launcher = adapter.launcher, launcher.selectedDevice == device else { return false }
        return !launcher.hasCheckedAndroidAPI(for: device)
    }
    private var setupPageVisible: Bool {
        surfaceVisible && (embedded ? activePage == .connection : tabs.selectedTabViewItem?.identifier as? String == "Connection")
    }
    private func label(_ text: String, heading: Bool = false) -> NSTextField { let field = NSTextField(wrappingLabelWithString: text); field.font = .systemFont(ofSize: heading ? 16 : 12, weight: heading ? .semibold : .regular); return field }
    private func column(_ views: [NSView]) -> NSStackView { let stack = NSStackView(views: views); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 14; return stack }
    private func row(_ views: [NSView]) -> NSStackView { let stack = NSStackView(views: views); stack.spacing = 8; stack.alignment = .centerY; return stack }
    private func button(_ title: String, _ handler: @escaping () -> Void) -> NSButton { ClosureButton(title: title, handler: handler) }
    private func brokerButton(_ title: String, _ handler: @escaping () -> Void) -> NSButton {
        let control = button(title, handler)
        let issue = adapter.brokerUnavailableMessage
        control.isEnabled = issue == nil
        control.toolTip = issue
        control.setAccessibilityHelp(issue)
        return control
    }
    private func taskButton(_ command: CompanionTaskCommand, title: String? = nil, _ handler: @escaping () -> Void) -> NSButton {
        let view = button(title ?? command.title, handler)
        taskButtons[command] = view
        return view
    }
    private func page(_ title: String, _ content: NSStackView) {
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        let document = LauncherDocumentView(); content.translatesAutoresizingMaskIntoConstraints = false; document.addSubview(content)
        NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 18), content.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -18), content.topAnchor.constraint(equalTo: document.topAnchor, constant: 18), content.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -18)])
        scroll.documentView = document; document.translatesAutoresizingMaskIntoConstraints = false
        document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
        for child in content.arrangedSubviews { child.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true }
        let item = NSTabViewItem(identifier: title); item.label = title; item.view = scroll; tabs.addTabViewItem(item)
        let short = ["Connection": "Connect", "Notifications": "Alerts", "Performance": "Power", "Diagnostics": "Reports", "Get Mac App": "Install"][title] ?? title
        let index = navigationButtons.count
        let nav = button(short) { [weak self] in self?.selectPage(index) }; nav.setButtonType(.pushOnPushOff); nav.state = index == 0 ? .on : .off; nav.setAccessibilityLabel("Companion section \(title)"); nav.toolTip = title
        navigationButtons.append(nav); navigation.addArrangedSubview(nav)
    }
    private func selectPage(_ index: Int) {
        tabs.selectTabViewItem(at: index)
        for (i, button) in navigationButtons.enumerated() { button.state = i == index ? .on : .off }
        let page = CompanionPage.allCases[index]
        detail.isHidden = page == .connection || (embedded && page == .delivery)
        status.isHidden = embedded && page == .delivery
        if !embedded {
            let notifications = page == .notifications
            macNotificationPermission.setActive(notifications && surfaceVisible)
            refreshCatalogProjection()
            if notifications { refreshNotificationPolicy(force: true) }
            updateSetupProbe()
        }
    }
    private func build() {
        tabs.tabViewType = .noTabsNoBorder
        navigation.spacing = 5; navigation.distribution = .fillEqually
        phones.target = self; phones.action = #selector(phoneChanged); phones.setAccessibilityLabel(embedded ? "Saved phone pairing to manage" : "Paired companion phone")
        adbDevices.setAccessibilityLabel("ADB device for companion setup")
        adbDevices.target = self; adbDevices.action = #selector(setupDeviceChanged)
        status.maximumNumberOfLines = 4; status.lineBreakMode = .byWordWrapping; status.isSelectable = true; status.setAccessibilityLabel("Companion action result")
        detail.maximumNumberOfLines = 3; detail.textColor = .secondaryLabelColor
        progress.isIndeterminate = true; progress.style = .spinning; progress.isDisplayedWhenStopped = false; progress.controlSize = .small
        let header = row(embedded ? [] : [label("Phone", heading: true), phones, progress])
        header.isHidden = embedded
        navigation.isHidden = embedded
        adbDevices.isHidden = embedded
        let content = column([header, detail, status, navigation, tabs]); content.translatesAutoresizingMaskIntoConstraints = false; contentRoot.addSubview(content)
        let view = contentRoot
        NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 18), content.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -18), content.topAnchor.constraint(equalTo: view.topAnchor, constant: 18), content.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -18), header.widthAnchor.constraint(equalTo: content.widthAnchor), detail.widthAnchor.constraint(equalTo: content.widthAnchor), status.widthAnchor.constraint(equalTo: content.widthAnchor), navigation.widthAnchor.constraint(equalTo: content.widthAnchor), tabs.widthAnchor.constraint(equalTo: content.widthAnchor)])
        buildConnection(); buildApps(); buildSessions(); buildHandoff(); buildNotifications(); buildPerformance(); buildDiagnostics(); buildDelivery()
    }
    private func buildConnection() {
        for action in [SetupAction.install, .open, .pair, .checkSavedPairing, .wifi] {
            alternativeSetupButtons[action] = button(action.title) { [weak self] in self?.performSetupAction(action) }
        }
        primarySetupButton.controlSize = .large
        primarySetupButton.bezelColor = .controlAccentColor
        primarySetupButton.setAccessibilityIdentifier("devices.setup.primary")
        setupInstructions.setAccessibilityIdentifier("devices.setup.instructions")
        trustInstructions.setAccessibilityIdentifier("devices.pairing.instructions")
        let separator = NSBox(); separator.boxType = .separator
        let registrationSeparator = NSBox(); registrationSeparator.boxType = .separator
        pendingPairings.orientation = .vertical; pendingPairings.alignment = .leading; pendingPairings.spacing = 10
        hostRegistration.setAccessibilityLabel("Mac phone-launch registration")
        alternativeSetupRows = [
            row([.install, .open, .pair].compactMap { alternativeSetupButtons[$0] }),
            row([.checkSavedPairing, .wifi].compactMap { alternativeSetupButtons[$0] })
        ]
        let pairingActions = row([refreshTrustsButton, disconnectCompanionButton, forgetPairingButton])
        savedPairingActions = pairingActions
        var views: [NSView] = [
            setupHeading, setupInstructions, adbDevices, row(embedded ? [primarySetupButton, progress] : [primarySetupButton]), pendingPairings
        ]
        views.append(contentsOf: alternativeSetupRows)
        views.append(contentsOf: [separator, label("Saved Pairings", heading: true)])
        if embedded {
            let pickerRow = row([label("Manage pairing"), phones])
            savedPairingPickerRow = pickerRow
            views.append(pickerRow)
        }
        views.append(contentsOf: [
            trustInstructions, pairingActions, trusts,
            registrationSeparator, label("Launch from Android", heading: true), hostRegistration, row([retryHostButton])
        ])
        page("Connection", column(views))
    }
    private func setupPresentation() -> (heading: String, instructions: String, primary: SetupAction?, alternatives: Set<SetupAction>) {
        let mainApp = adapter.launcher?.isWrapper == false
        let network: Set<SetupAction> = mainApp ? [.wifi] : []
        let install: Set<SetupAction> = mainApp ? [.install] : []
        let installGuidance = mainApp ? "" : " " + Self.installCompanionInMain
        if let issue = setupDiscoveryIssue {
            return ("Couldn’t check Android devices", issue, .refreshDevices, network)
        }
        guard let device = setupDevice else {
            if adapter.launcher?.devices.isEmpty == false {
                return ("Choose an Android device", "Select the phone or emulator you want to use. You can manage previously saved pairings below.", .selectDevice, network)
            }
            return ("Connect an Android device", "Enable USB debugging in Android Developer options, connect with a USB data cable, and unlock the phone. Approve the debugging prompt, then refresh. You can also connect with Android Wireless debugging.", .refreshDevices, network)
        }
        if device.state == "unauthorized" {
            return ("Approve USB debugging on Android", "Unlock \(device.model) and tap Allow in Android’s USB debugging prompt. If the prompt is missing, reconnect the USB cable, then refresh.", .refreshDevices, network)
        }
        if device.state != "device" {
            return ("Reconnect \(device.model)", "Reconnect the USB data cable or check Wireless debugging on Android, then refresh.", .refreshDevices, network)
        }
        if readySetupDevice == nil {
            return ("Waiting for Android to start", "When \(device.model) finishes starting, unlock it and refresh.", .refreshDevices, network)
        }
        if let guidance = setupUpgradeGuidance(for: device) {
            return ("Android update required", guidance, .refreshDevices, network)
        }
        if let issue = adapter.brokerUnavailableMessage {
            return ("Local companion service unavailable", issue + " You can still open Android apps from Apps.", .browseApps, network)
        }
        if awaitingSetupAndroidAPI(for: device) {
            return ("Checking Android compatibility", "Checking the Android version on \(device.model)…", nil, network)
        }
        let saved = adapter.device(for: device.serial)
        if saved?.paired == true, saved?.connected == true {
            return ("\(device.model) is connected", "Browse Android apps. The companion also enables Handoff, notifications, and launch requests from the phone." + installGuidance, .browseApps, network.union(install).union([.open]))
        }
        if adapter.pendingPairings.contains(where: { $0.serial == device.serial }) {
            return ("Finish the approved pairing", "Android already approved this Mac. Use Finish Approved Pairing below to complete setup.", nil, network)
        }
        switch companionInstallation {
        case .unchecked, .checking:
            return ("Checking for the Android companion", "You can launch apps in Apps once Android is ready. Pairing adds Handoff and notification sharing.", nil, network)
        case .missing:
            if !mainApp {
                return ("Install the Android companion", Self.installCompanionInMain + " You can already launch Android apps from Apps.", nil, network)
            }
            return ("Install the Android companion", "Install DroidAlly on \(device.model) for Handoff and notification sharing. You can already launch Android apps from Apps.", .install, network)
        case .installed, .opened, .unknown: break
        }
        if let saved, saved.paired {
            if let error = saved.error, ["re_pair_required", "credential_unavailable", "trust_changed", "identity_mismatch", "server_pin_mismatch"].contains(error) {
                return ("This pairing needs repair", "Under Saved Pairings choose \(saved.name), then choose Forget Pairing on This Mac. Remove this Mac from Trusted Macs on Android, then pair again.", nil, network.union([.open]))
            }
            return ("Reconnect the Android companion", "Open DroidAlly on \(device.model) and tap Start connection service if it’s shown. Then choose Connect Companion to use the saved pairing." + installGuidance, .reconnect, network.union(install).union([.open]))
        }
        let savedElsewhere: Set<SetupAction> = adapter.devices.contains(where: \.paired) ? [.checkSavedPairing] : []
        let alternatives = network.union(savedElsewhere).union(install)
        if companionInstallation == .opened {
            return ("Pair this Mac", "In DroidAlly on \(device.model), tap Start connection service if shown, then Pair a new Mac. Choose Pair Companion here to use the QR code or pairing link." + installGuidance, .pair, alternatives.union([.open]))
        }
        let check = mainApp ? "Try Open Android Companion to check, or choose Install / Update Android Companion." : "Try Open Android Companion to check."
        let instructions = companionInstallation == .unknown
            ? "The Mac couldn’t check whether DroidAlly is installed. \(check) If a pairing code is already displayed on Android, choose Pair Companion."
            : "Open DroidAlly on \(device.model), then tap Start connection service and Pair a new Mac. If a pairing code is already displayed, choose Pair Companion."
        return ("Open DroidAlly on Android", instructions + installGuidance, .open, alternatives.union([.pair]))
    }
    private func renderDeviceSetup(idle: Bool) {
        let state = setupPresentation()
        if setupHeading.stringValue != state.heading { setupHeading.stringValue = state.heading }
        if setupInstructions.stringValue != state.instructions { setupInstructions.stringValue = state.instructions }
        primarySetupAction = state.primary
        let title = state.primary?.title ?? ""
        if primarySetupButton.title != title { primarySetupButton.title = title }
        primarySetupButton.isHidden = state.primary == nil
        primarySetupButton.isEnabled = idle && state.primary != nil
        for (action, button) in alternativeSetupButtons {
            button.isHidden = !state.alternatives.contains(action)
            button.isEnabled = idle
        }
        for row in alternativeSetupRows { row.isHidden = row.arrangedSubviews.allSatisfy(\.isHidden) }
        let isPaired = phone?.paired == true
        let brokerIssue = adapter.brokerUnavailableMessage
        let isConnected = isPaired && phone?.connected == true && brokerIssue == nil
        let hasSavedPairings = adapter.devices.contains(where: \.paired)
        adbDevices.isEnabled = setupDiscoveryIssue == nil && adbDevices.numberOfItems > 0
        phones.isEnabled = idle && (embedded ? hasSavedPairings : phones.numberOfItems > 0)
        savedPairingPickerRow?.isHidden = !hasSavedPairings
        savedPairingActions?.isHidden = embedded && !isPaired
        refreshTrustsButton.isEnabled = idle && isConnected
        disconnectCompanionButton.isEnabled = idle && isConnected
        forgetPairingButton.isEnabled = idle && isPaired && brokerIssue == nil
        let setup = adapter.showsBrokerSetup
        let registering = adapter.hostRegistrationInProgress
        retryHostButton.title = setup ? "Retry Local Service Setup" : registering ? "Registering Mac Launch…" : "Retry Mac Launch Registration"
        retryHostButton.isHidden = !setup && adapter.hostRegistrationRequiresNewCopy
        retryHostButton.isEnabled = idle && (setup ? adapter.canRetryBrokerSetup : adapter.canRetryHostRegistration)
        let registrationHelp = retryHostButton.isEnabled ? nil : brokerIssue ?? (registering ? adapter.hostRegistrationMessage : nil)
        retryHostButton.toolTip = registrationHelp
        retryHostButton.setAccessibilityHelp(registrationHelp)
        trusts.isHidden = brokerIssue != nil || (embedded && !isPaired)
        let choosePairing = "Choose a saved pairing to manage it. Device setup uses the phone selected in the toolbar."
        let emptyPairings = "No saved pairings. Pair an Android device to review or forget its pairing here."
        let trustMessage = brokerIssue ?? phone.map { saved in
            if !saved.paired { return hasSavedPairings ? choosePairing : emptyPairings }
            if saved.connected { return "\(saved.name) is connected. Refresh Trusted Macs to review phone access." }
            if let serial, saved.aliases.contains(serial) {
                if let issue = setupDiscoveryIssue {
                    return "\(saved.name) is offline. \(issue) You can still choose Forget Pairing on This Mac."
                }
                if let device = setupDevice, setupUpgradeGuidance(for: device) != nil {
                    return "\(saved.name) is offline. Update it to Android 13 or later to reconnect, or choose Forget Pairing on This Mac."
                }
            }
            return "\(saved.name) is offline. Select it in the toolbar and connect its companion to review Trusted Macs. You can forget this Mac’s saved pairing while the phone is offline."
        } ?? (hasSavedPairings ? choosePairing : emptyPairings)
        if trustInstructions.stringValue != trustMessage { trustInstructions.stringValue = trustMessage }
    }
    private func performSetupAction(_ action: SetupAction) {
        guard setupPageVisible, self.action == nil, pairingTask == nil else { return }
        let state = setupPresentation()
        guard action == state.primary || state.alternatives.contains(action) else { return }
        switch action {
        case .refreshDevices: adapter.launcher?.refreshAction()
        case .selectDevice:
            if embedded { adapter.launcher?.devicePicker.performClick(nil) }
            else { adbDevices.performClick(nil) }
        case .wifi: showWireless()
        case .install: installCompanion()
        case .open: openAndroidCompanion()
        case .pair: showPairing()
        case .reconnect, .checkSavedPairing: connect()
        case .browseApps:
            if embedded { adapter.launcher?.showWorkspace(.apps) }
            else { selectPage(CompanionPage.allCases.firstIndex(of: .apps) ?? 1) }
        }
    }
    private func resetSetupProbe() {
        setupProbe?.cancel()
        setupProbe = nil
        setupProbeDevice = nil
        companionInstallation = .unchecked
    }
    func refreshSetupCompatibility() {
        if let scanner {
            scanner.connectionIssue = pairingConnectionIssue(for: scanner.serial)
        }
        wireless?.refreshUSBTarget()
        guard setupPageVisible else { return }
        updateSetupProbe()
        renderDeviceSetup(idle: action == nil && pairingTask == nil)
    }
    var setupRefreshSerial: String? {
        guard setupPageVisible, action == nil, pairingTask == nil, scanner?.window?.isVisible != true else { return nil }
        return readySetupDevice?.serial
    }
    func refreshSetupInstallState(for serial: String) {
        guard setupRefreshSerial == serial, setupProbeDevice == readySetupDevice,
              adapter.device(for: serial)?.connected != true else { return }
        let wasOpened = companionInstallation == .opened
        resetSetupProbe()
        updateSetupProbe(retainingOpened: wasOpened)
        updateTaskButtonEnablement()
    }
    private func updateSetupProbe(retainingOpened: Bool = false) {
        guard setupPageVisible, let device = readySetupDevice, let adb = adapter.launcher?.toolchain.adb,
              setupUpgradeGuidance(for: device) == nil, !awaitingSetupAndroidAPI(for: device) else {
            resetSetupProbe()
            return
        }
        if setupProbeDevice != device {
            resetSetupProbe()
            setupProbeDevice = device
        }
        let saved = adapter.device(for: device.serial)
        guard companionInstallation == .unchecked, saved?.connected != true else { return }
        companionInstallation = .checking
        let serial = device.serial
        setupProbe = Task { [weak self] in
            let availability: CompanionInstallation
            do {
                try AndroidDiscovery.validateSerial(serial)
                let result = try await ProcessRunner.run(adb, arguments: ["-s", serial, "shell", "cmd", "package", "list", "packages", "--user", "current", Self.companionPackage], timeout: 8)
                let packages = result.output.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("package:") }
                if packages.contains("package:\(Self.companionPackage)") { availability = .installed }
                else if !packages.isEmpty || result.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { availability = .missing }
                else { availability = .unknown }
            } catch { availability = .unknown }
            guard let self, !Task.isCancelled, self.setupPageVisible, self.setupProbeDevice == device,
                  self.readySetupDevice == device else { return }
            self.setupProbe = nil
            self.companionInstallation = retainingOpened && availability == .installed ? .opened : availability
            self.updateTaskButtonEnablement()
        }
    }
    private func buildApps() {
        appSearch.placeholderString = "Search Android apps"; appSearch.delegate = self; appSearch.setAccessibilityLabel("Companion app search")
        let name = NSTableColumn(identifier: .init("app")); name.title = "Android app and Spotlight export"; name.width = 600
        appTable.addTableColumn(name); appTable.headerView = nil; appTable.rowHeight = 48; appTable.delegate = self; appTable.dataSource = self; appTable.setAccessibilityLabel("Companion Android apps")
        let scroll = NSScrollView(); scroll.documentView = appTable; scroll.hasVerticalScroller = true; scroll.heightAnchor.constraint(equalToConstant: 320).isActive = true
        page("Apps", column([label("Choose apps for Spotlight", heading: true), label("Checked apps are eligible for managed Mac wrappers while this phone is authorized and available. Updating a choice is queued first; DroidAlly reports the actual wrapper result separately. Existing running app windows are preserved."), row([appSearch, refreshCatalogButton]), appStatus, scroll]))
    }
    private func buildSessions() {
        page("Sessions", column([
            label("Sessions in other Mac apps", heading: true),
            label("Stop closes the Android session in the Mac app that owns it. Updated Mac apps can stop while the phone is offline."),
            button("Refresh Sessions") { [weak self] in
                self?.run("Refreshing sessions…", requiresBroker: false) { [weak self] in
                    try await self?.adapter.refreshStatus()
                    return "Sessions refreshed."
                }
            },
            sessions
        ]))
    }
    private func buildHandoff() {
        outgoing.isRichText = false; outgoing.font = .systemFont(ofSize: 13); outgoing.setAccessibilityLabel("Text or web link to share with phone")
        outgoing.setAccessibilityHelp("Use Tab and Shift-Tab to move between controls. Return adds a new line. Option-Tab inserts a tab.")
        let editor = NSScrollView(); editor.documentView = outgoing; editor.hasVerticalScroller = true; editor.borderType = .bezelBorder; editor.heightAnchor.constraint(equalToConstant: 100).isActive = true
        handoffAvailability.setAccessibilityLabel("Handoff connection status")
        let dismissHelp = "Keep the saved file and stop trying to confirm it with the phone."
        dismissConfirmationButton.toolTip = dismissHelp
        dismissConfirmationButton.setAccessibilityHelp(dismissHelp)
        page("Handoff", column([
            label("Send deliberately, receive privately", heading: true),
            label("Send selected text, a web link, a file, or the current Mac clipboard. Clipboard contents are read only when you click Send Clipboard. Received items stay here until you choose Copy, Save or Open Link."),
            handoffAvailability, label("Text or web link", heading: true), editor,
            row([taskButton(.sendText) { [weak self] in self?.sendText(url: false) }, taskButton(.sendWebLink) { [weak self] in self?.sendText(url: true) }, taskButton(.sendClipboard) { [weak self] in self?.sendClipboard() }]),
            row([taskButton(.sendFile) { [weak self] in self?.sendFile() }, cancelTransferButton, revealFileButton]),
            transferStatus, row([retryConfirmationButton, dismissConfirmationButton]),
            label("Received from phone", heading: true),
            row([taskButton(.refreshInbox) { [weak self] in Task { await self?.loadInbox(force: true) } }, clearInboxButton]), inbox
        ]))
        outgoing.focusFallback = { [weak self] forward in
            guard let self else { return nil }
            let commands: [CompanionTaskCommand] = [.sendText, .sendWebLink, .sendClipboard, .sendFile, .refreshInbox]
            let ordered = forward ? commands : Array(commands.reversed())
            if let action = ordered.lazy.compactMap({ self.taskButtons[$0] }).first(where: {
                $0.isEnabled && !$0.isHiddenOrHasHiddenAncestor
            }) { return action }
            if self.embedded {
                guard let window = self.hostWindow else { return nil }
                return self.adapter.launcher?.launcherUI?.handoffNavigationKeyView(in: window)
            }
            return self.navigationButtons.first { $0.isEnabled && !$0.isHiddenOrHasHiddenAncestor }
        }
    }
    private func buildNotifications() {
        notificationOptIn.target = self; notificationOptIn.action = #selector(notificationDraftChanged)
        notificationFilters.placeholderString = "Advanced: comma-separated package names (optional)"; notificationFilters.setAccessibilityLabel("Advanced notification package allowlist"); notificationFilters.delegate = self
        notificationSearch.placeholderString = "Search app names for notification filters"; notificationSearch.delegate = self; notificationSearch.setAccessibilityLabel("Notification app filter search")
        let column = NSTableColumn(identifier: .init("notification-app")); column.width = 600; notificationTable.addTableColumn(column); notificationTable.headerView = nil; notificationTable.rowHeight = 34; notificationTable.delegate = self; notificationTable.dataSource = self; notificationTable.setAccessibilityLabel("Apps permitted to mirror notifications")
        let keyboardHelp = "Use the arrow keys to select an app and press Space to change your draft. Choose Apply Notification Settings to save it."
        notificationTable.setAccessibilityHelp(keyboardHelp)
        notificationTable.toggleSelectedApp = { [weak self] row in
            guard let self, self.notificationApps.indices.contains(row) else { return }
            let package = self.notificationApps[row].packageName
            self.setNotificationAppAllowed(package, allowed: !self.notificationSelection.contains(package))
        }
        let scroll = NSScrollView(); scroll.documentView = notificationTable; scroll.hasVerticalScroller = true; scroll.heightAnchor.constraint(equalToConstant: 180).isActive = true
        notificationStatus.setAccessibilityLabel("Saved phone notification settings")
        notificationActionStatus.font = .systemFont(ofSize: 12)
        notificationActionStatus.setAccessibilityLabel("Phone notification action result")
        notificationActionStatus.isHidden = true
        let editor = self.column([
            notificationOptIn,
            label("Choose which apps can send notifications. An empty list permits every app allowed by Android. Enter package names directly to include apps missing from the catalog.\n\(keyboardHelp)"),
            notificationSearch, scroll, notificationFilters, row([applyNotificationSettings, resetNotificationDraft])
        ])
        for child in editor.arrangedSubviews { child.widthAnchor.constraint(equalTo: editor.widthAnchor).isActive = true }
        notificationEditor = editor
        page("Notifications", self.column([
            macNotificationPermission,
            label("Phone notification sharing", heading: true),
            label("Phone sharing and filters apply to the notifications shown inside DroidAlly. Mac permission controls banners. Sensitive, hidden and ongoing Android notifications are excluded."),
            notificationStatus, reloadNotificationSettings, editor,
            offlineNotificationInbox, taskButton(.refreshNotifications) { [weak self] in Task { await self?.loadInbox(force: true) } }, notificationActionStatus, notificationItems
        ]))
    }
    private func buildPerformance() {
        profile.addItems(withTitles: ["Balanced · 30 fps", "Responsive · up to 60 fps", "Battery · 15 fps"]); profile.setAccessibilityLabel("Companion performance profile")
        performanceAvailability.setAccessibilityLabel("Quality and power connection status")
        let content = column([
            label("Quality and power", heading: true), performanceAvailability, profile, applyProfileButton,
            label("Profiles apply to newly opened Android app windows. Existing windows keep their current frame-rate ceiling. Responsive uses more encoder/network/power capacity; Battery reduces frame rate and background asset work. Actual frame rate depends on Android, network conditions and visible content."),
            refreshHealthButton, healthAvailability, health,
            label(embedded ? "Sensor readings and permission availability appear in Diagnostics with their observation time. Unknown readings remain unknown. Audio and phone-screen policies apply across independent Mac app wrappers." : "Sensor readings and permission availability appear in Diagnostics with their observation time. Unknown readings remain unknown. Use the main launcher's per-device phone-screen and device-wide audio controls; those policies apply across wrappers.")
        ])
        deviceSettingsContent = content
        page("Performance", content)
    }
    private func buildDiagnostics() {
        diagnostics.isEditable = false; diagnostics.isRichText = false; diagnostics.font = .monospacedSystemFont(ofSize: 11, weight: .regular); diagnostics.setAccessibilityLabel("Redacted companion diagnostics")
        diagnosticsAvailability.setAccessibilityLabel("Diagnostic report availability")
        diagnosticsScroll.documentView = diagnostics; diagnosticsScroll.hasVerticalScroller = true
        diagnosticsScroll.heightAnchor.constraint(equalToConstant: 320).isActive = true
        page("Diagnostics", column([label("Android diagnostics", heading: true), label("Exports include bounded capability, permission and connection counters. Clipboard, shared content, notification bodies, credentials and hardware identifiers are excluded. Nothing is uploaded."), diagnosticsAvailability, row([taskButton(.refreshDiagnostics) { [weak self] in self?.loadDiagnostics() }, taskButton(.exportDiagnostics) { [weak self] in self?.exportDiagnostics() }]), diagnosticsScroll]))
    }
    private func buildDelivery() {
        delivery.setAccessibilityLabel("Release details")
        delivery.isSelectable = true
        releaseActionStatus.setAccessibilityLabel("Release action result")
        releaseActionStatus.isSelectable = true
        releaseActionStatus.isHidden = true
        let open = button("Download Installer…") { [weak self] in self?.openInstaller() }
        open.isEnabled = false; downloadButton = open
        let copy = button("Copy Download Link") { [weak self] in self?.copyInstallerLink() }
        copy.isEnabled = false; copyDownloadButton = copy
        let releases = button("Official Releases…") { [weak self] in self?.openOfficialReleases() }
        let refresh = taskButton(.refreshRelease, title: embedded ? "Refresh Release Details" : "Refresh Delivery Details") { [weak self] in self?.loadDelivery() }
        page("Get Mac App", column([label("Mac installer", heading: true), row([releases, refresh]), delivery, row([open, copy]), releaseActionStatus]))
    }

    private func showReleaseActionStatus(_ message: String = "") {
        releaseActionStatus.stringValue = message
        releaseActionStatus.isHidden = message.isEmpty
    }
    private func openInstaller() {
        guard !stopped, let downloadURL else { return }
        showReleaseActionStatus(openReleaseURL(downloadURL) ? "" :
            "macOS couldn’t open the installer link. Choose Copy Download Link and paste it into your browser.")
    }
    private func copyInstallerLink() {
        guard !stopped, let downloadURL else { return }
        let link = downloadURL.absoluteString
        showReleaseActionStatus(copyReleaseText(link) ? "Installer link copied." :
            "macOS couldn’t copy the link. Use this address in your browser.\n\n\(link)")
    }
    private func openOfficialReleases() {
        guard !stopped else { return }
        let url = CompanionReleaseMetadata.releasesPageURL
        showReleaseActionStatus(openReleaseURL(url) ? "" :
            "macOS couldn’t open Official Releases. Copy this address into your browser.\n\(url.absoluteString)")
    }

    private func replaceDeviceChoices(in picker: NSPopUpButton, with choices: [(name: String, state: String, serial: String, id: String)],
                                      placeholder: String? = nil) {
        let names = Dictionary(grouping: choices, by: \.name)
        let serials = Dictionary(grouping: choices, by: \.serial)
        picker.removeAllItems()
        if let placeholder {
            picker.menu?.autoenablesItems = false
            let item = NSMenuItem(title: placeholder, action: nil, keyEquivalent: "")
            item.isEnabled = false
            picker.menu?.addItem(item)
        }
        for choice in choices {
            var title = "\(choice.name) · \(choice.state)"
            if names[choice.name, default: []].count > 1 {
                title += " · \(choice.serial)"
                if serials[choice.serial, default: []].count > 1 { title += " · \(choice.id.prefix(8))" }
            }
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = choice.id
            picker.menu?.addItem(item)
        }
    }

    func refreshState() {
        guard !stopped else { return }
        let brokerUnavailable = adapter.brokerUnavailableMessage != nil
        let availabilityChanged = presentedBrokerUnavailable != brokerUnavailable
        presentedBrokerUnavailable = brokerUnavailable
        renderPendingPairings(force: availabilityChanged)
        let previous = selectedID
        if availabilityChanged || presentedDevices != adapter.devices {
            let choices = embedded ? adapter.devices.filter(\.paired) : adapter.devices
            replaceDeviceChoices(in: phones, with: choices.map { ($0.name, brokerUnavailable ? "Status unavailable" : ($0.connected ? "Connected" : "Offline"), $0.serial, $0.id) },
                                 placeholder: embedded ? "Choose a saved pairing" : nil)
            presentedDevices = adapter.devices
        }
        if embedded {
            let managing = managingSavedPairing && activePage == .connection
            let desired = managing ? previous : hostSerial.flatMap { adapter.device(for: $0)?.id }
            let index = desired.flatMap { id in phones.itemArray.firstIndex { ($0.representedObject as? String) == id } }
            phones.selectItem(at: index ?? (phones.numberOfItems > 0 ? 0 : -1))
            selectedID = managing ? phones.selectedItem?.representedObject as? String : desired
        } else {
            if let previous, let index = phones.itemArray.firstIndex(where: { ($0.representedObject as? String) == previous }) { phones.selectItem(at: index) }
            else if let serial = adapter.launcher?.selectedDevice?.serial, let device = adapter.device(for: serial), let index = phones.itemArray.firstIndex(where: { ($0.representedObject as? String) == device.id }) { phones.selectItem(at: index) }
            selectedID = phones.selectedItem?.representedObject as? String
        }
        let catalogOrigin = phone.flatMap { value in value.trustID.map { value.id + ":" + $0 } }
        if presentedCatalogOrigin != catalogOrigin { presentedCatalogOrigin = catalogOrigin; clearPhoneContent() }
        let notificationTrust = phone.flatMap { value in value.trustID.map { value.id + ":" + $0 } }
        if presentedNotificationTrust != notificationTrust {
            presentedNotificationTrust = notificationTrust; resetNotificationPolicy(clearDraft: true); renderInbox()
        }
        let selectedSerial = serial
        let currentADBDevices = adapter.launcher?.devices ?? []
        if presentedADBDevices != currentADBDevices {
            replaceDeviceChoices(in: adbDevices, with: currentADBDevices.map { ($0.model, $0.state, $0.serial, $0.serial) })
            presentedADBDevices = currentADBDevices
        }
        if let selectedSerial, let index = adbDevices.itemArray.firstIndex(where: { ($0.representedObject as? String) == selectedSerial }) { adbDevices.selectItem(at: index) }
        if let scanner {
            scanner.connectionIssue = pairingConnectionIssue(for: scanner.serial)
        }
        wireless?.refreshUSBTarget()
        updateSetupProbe()
        detail.stringValue = adapter.brokerUnavailableMessage ?? phone.map { "\($0.name) · \($0.connected ? "Authenticated companion connected" : "Companion offline")\($0.error.map { " · \($0)" } ?? "")" } ?? (embedded ? "The selected Android device has no saved companion pairing. Connect and pair it in Devices." : adapter.statusMessage)
        hostRegistration.stringValue = adapter.brokerUnavailableMessage ?? (adapter.hostRegistrationMessage.isEmpty ? "For phone launch setup, open the installed main DroidAlly app once." : adapter.hostRegistrationMessage)
        if previous != selectedID, !changingPhone { clearPhoneContent() }
        if presentedProfile != phone?.profile || previous != selectedID { profile.selectItem(at: phone?.profile == .responsive ? 1 : phone?.profile == .battery ? 2 : 0); presentedProfile = phone?.profile }
        if availabilityChanged {
            notificationIntent = UUID()
            reloadCatalogTable(.apps)
            if !brokerUnavailable {
                lastInboxMS = -.infinity
                notificationReadAfter = -.infinity
                pumpIcons()
            }
        }
        refreshCatalogProjection()
        renderSessions(force: availabilityChanged)
        updateTaskButtonEnablement()
        refreshNotificationPolicy()
    }
    @objc private func phoneChanged() {
        managingSavedPairing = embedded
        selectedID = phones.selectedItem?.representedObject as? String
        clearPhoneContent()
        status.stringValue = ""
        refreshState()
        if !embedded {
            loadCatalog()
            Task { await loadInbox(force: true) }
        }
        if phone?.connected == true { loadTrusts() }
    }
    @objc private func setupDeviceChanged() {
        actionToken = UUID()
        action?.cancel(); action = nil
        pairingTask?.cancel()
        progress.stopAnimation(nil)
        status.stringValue = ""
        refreshState()
    }
    private func clearPhoneContent() {
        if sessionStopActionToken == actionToken {
            actionToken = UUID()
            action?.cancel(); action = nil
            progress.stopAnimation(nil)
            status.stringValue = ""
        }
        sessionStopActionToken = nil
        notificationIntent = UUID(); inboxToken = UUID(); lastInboxMS = -Double.infinity
        inboxClear = nil
        showNotificationActionStatus("")
        lastExportUpdate = nil
        catalogTask?.cancel(); catalogToken = UUID(); apps = []; filtered = []; selection = [:]; pendingExports.removeAll(); items = []; renderInbox(); trusts.setViews([]); diagnostics.string = ""; appStatus.stringValue = "Choose Refresh Catalog to read this paired phone's apps."
        for task in iconTasks.values { task.cancel() }; iconTasks.removeAll(); iconQueue.removeAll(); icons.removeAll()
        favoritePackages = Set(localDefaults.stringArray(forKey: "companion-favorites-\(selectedID ?? "none")") ?? [])
        notificationApps = []
        appsProjectionDirty = true
        notificationProjectionDirty = true
        resetNotificationPolicy(clearDraft: true)
        refreshCatalogProjection()
        health.stringValue = Self.unknownHealthStatus
        presentedSessions = []; presentedSessionPhone = nil
        onCatalogChange?()
    }
    private func run(_ message: String, requiresBroker: Bool = true, report: ((String, Bool) -> Void)? = nil, action work: @escaping () async throws -> String) {
        guard action == nil else {
            let notice = "Wait for the current action or cancel it first."
            status.stringValue = notice
            report?(notice, false)
            return
        }
        status.stringValue = message; progress.startAnimation(nil)
        let token = UUID(); actionToken = token
        action = Task { [weak self] in
            let message: String
            do {
                if requiresBroker, self?.adapter.brokerUnavailableMessage != nil { throw CancellationError() }
                message = try await work()
            }
            catch is CancellationError {
                message = self?.adapter.brokerUnavailableMessage ?? "Companion status changed. Refresh to try again."
            }
            catch { message = error.localizedDescription }
            guard let self, !Task.isCancelled, self.actionToken == token else { return }
            self.progress.stopAnimation(nil)
            self.action = nil
            self.status.stringValue = message
            report?(message, false)
            self.updateTaskButtonEnablement()
        }
        report?(message, true)
        updateTaskButtonEnablement()
    }
    private func connect() {
        guard let serial = readySetupDevice?.serial else { return }
        let expectedDeviceID = adapter.device(for: serial).flatMap { $0.paired ? $0.id : nil }
        run("Connecting to the companion on the selected Android device…") { [weak self] in
            guard let self else { throw CancellationError() }
            try self.requireSetupSerial(serial)
            let reply: CompanionBrokerReply
            do {
                reply = try await self.adapter.broker.request(operation: "connect", payload: ["serial": .string(serial)])
            } catch let error as CompanionBoundaryError where error.code == "missing_server_pin" {
                try self.requireSetupSerial(serial)
                return "No saved pairing matched this Android connection. Open DroidAlly on the phone and use Pair Companion with a fresh QR code."
            }
            try self.requireSetupSerial(serial)
            guard reply.data["paired"]?.bool == true,
                  let deviceID = reply.data["device_id"]?.string,
                  let confirmedID = UUID(uuidString: deviceID)?.uuidString.lowercased(),
                  expectedDeviceID == nil || expectedDeviceID?.lowercased() == confirmedID else {
                return "The phone’s saved pairing could not be confirmed. Open DroidAlly on the phone and check its connection service."
            }
            try await self.adapter.refreshStatus()
            try self.requireSetupSerial(serial)
            guard let connected = self.adapter.device(for: serial), connected.id.lowercased() == confirmedID,
                  connected.paired, connected.connected else {
                return "Connection status is still updating. Keep DroidAlly open on the phone and check again shortly."
            }
            return "Authenticated companion connected."
        }
    }
    private func requireSetupSerial(_ serial: String) throws {
        try Task.checkCancellation()
        try AndroidDiscovery.validateSerial(serial)
        if let issue = setupDiscoveryIssue {
            throw CompanionBoundaryError("android_discovery_unavailable", issue)
        }
        guard !windowClosed, !stopped, let device = readySetupDevice, device.serial == serial else {
            throw CompanionBoundaryError("setup_device_changed", "The Android connection changed. Select the intended device in the toolbar and complete its connection steps before trying again.")
        }
        if let guidance = setupUpgradeGuidance(for: device) {
            throw CompanionBoundaryError("unsupported_android_version", guidance)
        }
    }
    private func installCompanion() {
        guard adapter.launcher?.isWrapper == false else { status.stringValue = Self.installCompanionInMain; return }
        guard let serial = readySetupDevice?.serial, let adb = adapter.launcher?.toolchain.adb else { return }
        let apk = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Companion/DroidAllyCompanion.apk")
        run("Installing the bundled Android companion on the selected device…", requiresBroker: false) { [weak self] in
            guard let self else { throw CancellationError() }
            try self.requireSetupSerial(serial)
            let bundled = await Task.detached(priority: .userInitiated) { FileManager.default.fileExists(atPath: apk.path) }.value
            try self.requireSetupSerial(serial)
            guard bundled else { throw CompanionBoundaryError("companion_apk_missing", "This build has no bundled Android companion. Install the complete Mac app release, then retry.") }
            let result = try await ProcessRunner.run(adb, arguments: ["-s", serial, "install", "-r", apk.path], timeout: 90, allowNonZeroExit: true)
            try self.requireSetupSerial(serial)
            guard result.status == 0, result.output.split(whereSeparator: \.isNewline).contains("Success") else {
                if result.output.contains("INSTALL_FAILED_UPDATE_INCOMPATIBLE") {
                    throw CompanionBoundaryError("companion_signer_mismatch", "Android rejected this update because its signing identity differs from the installed app. Use the companion update from the same release channel to keep your pairing.")
                }
                if result.output.contains("INSTALL_FAILED_VERSION_DOWNGRADE") {
                    throw CompanionBoundaryError("companion_newer_installed", "This phone already has a newer DroidAlly companion. Keep it installed and update DroidAlly on this Mac before trying again.")
                }
                throw CompanionBoundaryError("companion_install_failed", "Android did not confirm installation. Unlock it, check for a prompt and available storage, then try again.")
            }
            self.companionInstallation = .installed
            self.adapter.launcher?.refreshDevices()
            if self.adapter.device(for: serial)?.paired == true {
                return "Android companion installed. Choose Open Android Companion and start its connection service if shown."
            }
            return "Android companion installed. Choose Open Android Companion, then start its connection service and pair this Mac."
        }
    }
    private func openAndroidCompanion() {
        guard let serial = readySetupDevice?.serial, let adb = adapter.launcher?.toolchain.adb else { return }
        run("Opening the companion on the selected phone…", requiresBroker: false) { [weak self] in
            guard let self else { throw CancellationError() }
            try self.requireSetupSerial(serial)
            let component = "\(Self.companionPackage)/.MainActivity"
            let result = try await ProcessRunner.run(adb, arguments: ["-s", serial, "shell", "am", "start", "-W", "--user", "current", "-n", component], timeout: 12, allowNonZeroExit: true)
            try self.requireSetupSerial(serial)
            guard result.status == 0, result.output.split(whereSeparator: \.isNewline).contains("Status: ok") else {
                self.companionInstallation = .unknown
                throw CompanionBoundaryError("companion_open_failed", "Android did not confirm that DroidAlly opened. Unlock the phone and open DroidAlly there, or choose Install / Update Android Companion.")
            }
            self.companionInstallation = .opened
            if let saved = self.adapter.device(for: serial), saved.paired {
                return saved.connected ? "DroidAlly opened on the phone." : "DroidAlly opened on the phone. Start its connection service, then choose Connect Companion."
            }
            return "DroidAlly opened on the phone. Start its connection service, then choose Pair a new Mac on Android and Pair Companion here."
        }
    }
    private func pairingConnectionIssue(for targetSerial: String? = nil) -> String? {
        if let issue = setupDiscoveryIssue ?? adapter.brokerUnavailableMessage { return issue }
        if let targetSerial, let serial, serial != targetSerial {
            return "Select the original phone in the DroidAlly toolbar to continue, or close this window and pair the newly selected phone."
        }
        guard let device = setupDevice else {
            return "Connect your phone with USB debugging enabled, or connect over Wi-Fi using Android Wireless debugging."
        }
        switch device.state {
        case "device":
            guard adapter.launcher?.readySerials.contains(device.serial) == true else {
                return "Wait for Android to finish starting, then refresh Devices."
            }
            if awaitingSetupAndroidAPI(for: device) { return "Wait for DroidAlly to check the phone’s Android version." }
            return setupUpgradeGuidance(for: device)
        case "unauthorized": return "Unlock your phone and accept Android’s USB debugging prompt."
        default: return "The selected phone is offline. Reconnect its USB cable or check Wireless debugging on the phone."
        }
    }
    private func showPairing() {
        if let scanner, scanner.window?.isVisible == true {
            scanner.window?.makeKeyAndOrderFront(nil)
            return
        }
        guard let serial, pairingConnectionIssue() == nil else {
            guard let owner = embedded ? hostWindow : window else { return }
            let alert = NSAlert()
            alert.messageText = "Connect your Android phone first"
            alert.informativeText = pairingConnectionIssue() ?? "Select an authorized Android phone in the DroidAlly toolbar."
            alert.addButton(withTitle: "Refresh Devices")
            let offersWiFi = adapter.launcher?.isWrapper == false
            if offersWiFi { alert.addButton(withTitle: "Connect over Wi-Fi…") }
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: owner) { [weak self] result in
                if result == .alertFirstButtonReturn { self?.adapter.launcher?.refreshAction() }
                if offersWiFi, result == .alertSecondButtonReturn { self?.showWireless() }
            }
            return
        }
        guard pairingTask == nil else { status.stringValue = "Wait for the current pairing request to finish."; return }
        let scanner = CompanionPairingScanner(serial: serial, isWrapper: adapter.launcher?.isWrapper == true)
        self.scanner = scanner
        scanner.onPairCode = { [weak self] code in self?.pair(code, serial: serial) }
        scanner.showWindow(nil)
    }
    private func pair(_ code: CompanionPairCode, serial: String) {
        guard pairingConnectionIssue(for: serial) == nil, readySetupDevice?.serial == serial,
              pairingTask == nil, action == nil else { return }
        let name = adapter.launcher?.devices.first(where: { $0.serial == serial })?.model ?? "selected Android phone"
        status.stringValue = "Requesting pairing with \(name). Approve this Mac on the phone; no trust is established yet."; progress.startAnimation(nil)
        pairingTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.progress.stopAnimation(nil)
                self.pairingTask = nil
                self.updateTaskButtonEnablement()
            }
            do {
                try self.requireSetupSerial(serial)
                guard let pairingExpires = code.expires?.timeIntervalSince1970 else { throw CompanionBoundaryError("invalid_pairing", "Use the complete current phone pairing link, including its expiry.") }
                var payload: [String: CompanionJSON] = ["serial": .string(serial), "secret": .string(code.secret), "server_pin": .string(code.serverPin), "pairing_expires": .number(pairingExpires)]
                if let id = code.deviceID { payload["expected_device_id"] = .string(id) }
                var reply = try await self.adapter.broker.request(operation: "begin_pair", payload: payload)
                guard let id = reply.data["pairing_id"]?.string else { throw CompanionBoundaryError("invalid_pairing", "The phone did not return a pairing request.") }
                guard reply.data["deadline_boot_id"]?.string == CompanionClock.bootID,
                      let deadline = reply.data["expires_continuous_ms"]?.number, deadline.isFinite,
                      deadline > CompanionClock.nowMS(), deadline - CompanionClock.nowMS() <= 120_000 else { throw CompanionBoundaryError("invalid_pairing_deadline", "The local service could not verify the phone pairing deadline. Create a fresh phone pairing link.") }
                let macName = String((reply.data["mac_name"]?.string ?? Host.current().localizedName ?? "this Mac").prefix(128))
                let comparison = reply.data["comparison_code"]?.string.flatMap { $0.range(of: "^[A-F0-9]{8}$", options: .regularExpression) != nil ? $0 : nil }
                while reply.data["status"]?.string == "pending", CompanionClock.nowMS() < deadline {
                    try self.requireSetupSerial(serial)
                    self.status.stringValue = "On \(name), approve \(macName)\(comparison.map { " · compare \($0)" } ?? ""). Pairing expires in \(max(0, Int((deadline - CompanionClock.nowMS()) / 1000))) seconds. Trust is pending phone approval."
                    try await Task.sleep(nanoseconds: 500_000_000)
                    try self.requireSetupSerial(serial)
                    reply = try await self.adapter.broker.request(operation: "poll_pair", payload: ["pairing_id": .string(id)])
                }
                try self.requireSetupSerial(serial)
                guard reply.data["status"]?.string == "approved" else { throw CompanionBoundaryError("pairing_not_approved", "Pairing was not approved or expired. Open a new phone pairing window to retry.") }
                self.selectedID = reply.data["device_id"]?.string; self.changingPhone = true; try await self.adapter.refreshStatus(); self.changingPhone = false
                try self.requireSetupSerial(serial)
                self.status.stringValue = "Phone approved this Mac. Authenticated companion connected."
                self.loadCatalog()
            } catch { self.changingPhone = false; if !Task.isCancelled { self.status.stringValue = error.localizedDescription } }
        }
        updateTaskButtonEnablement()
    }
    private func showWireless() {
        guard let launcher = adapter.launcher, !launcher.isWrapper else { return }
        if let wireless, wireless.window?.isVisible == true { wireless.open(); return }
        wireless?.shutdown()
        let setup = CompanionWirelessSetup(tools: launcher.toolchain, selectedDevice: { [weak self] in self?.setupDevice })
        setup.onConnected = { [weak launcher] serial in launcher?.wirelessDidConnect(serial) }
        wireless = setup
        setup.open()
    }
    private func disconnectCompanion() {
        guard let phone, companionUnavailableMessage == nil else { return }
        run("Disconnecting the selected saved pairing…") { [weak self] in
            guard let self, self.phone?.id == phone.id, self.phone?.trustID == phone.trustID else { throw CancellationError() }
            _ = try await self.adapter.broker.request(operation: "disconnect", payload: ["device_id": .string(phone.id)])
            try await self.adapter.refreshStatus()
            return "Companion disconnected. Android app windows continue independently."
        }
    }
    private func loadTrusts() {
        guard let phone, companionUnavailableMessage == nil else { return }
        let token = inboxToken
        run("Reading trusted Macs…") { [weak self] in
            guard let self else { throw CancellationError() }
            let reply = try await self.adapter.readCurrentStatus("trust_list", payload: ["device_id": .string(phone.id)])
            try Task.checkCancellation()
            guard self.inboxToken == token, self.selectedID == phone.id, self.phone?.trustID == phone.trustID else { throw CancellationError() }
            let rows: [NSView] = (reply.data["items"]?.array ?? []).compactMap { value in
                guard let o = value.object, let id = o["trust_id"]?.string else { return nil }
                return self.row([self.label(o["mac_name"]?.string ?? "Trusted Mac"), self.button("Revoke…") { [weak self] in self?.revoke(id, phone: phone) }])
            }
            self.trusts.setViews(rows.isEmpty ? [self.label("No trusted Macs were returned.")] : rows)
            return "Trusted Macs refreshed. Revoke takes effect on the phone immediately."
        }
    }
    private func forgetPairing() {
        guard let phone else { status.stringValue = "Select a previously paired phone first."; return }
        forgetPairing(deviceID: phone.id, name: phone.name)
    }
    private func forgetPairing(deviceID: String, name: String) {
        guard adapter.brokerUnavailableMessage == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Forget this Mac's pairing with \(name)?"
        alert.informativeText = "This removes only this Mac's saved companion credential and disconnects its companion connection. App wrappers, app selections, settings and running Android windows are retained. Then remove this Mac's old trust in the phone companion's Trusted Macs settings and pair again with a fresh pairing link. Android debugging authorization is separate."
        alert.addButton(withTitle: "Forget Local Pairing"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn, adapter.brokerUnavailableMessage == nil else { return }
        pairingTask?.cancel()
        run("Removing this Mac's saved companion pairing…") { [weak self] in
            guard let self else { throw CancellationError() }
            let reply = try await self.adapter.broker.request(operation: "forget", payload: ["device_id": .string(deviceID)])
            guard reply.data["status"]?.string == "forgotten" else { throw CompanionBoundaryError("pairing_not_forgotten", "The local service did not confirm removal. Refresh and retry.") }
            try await self.adapter.refreshStatus()
            self.trusts.setViews([])
            return "Local pairing removed. On the phone, remove this Mac from Trusted Macs, then use Pair Companion with a fresh pairing link. Your app wrappers and settings are retained." + (reply.data["cleanup_pending"]?.bool == true ? " Old connection cleanup is pending; the local service will retry it." : "")
        }
    }
    private func renderPendingPairings(force: Bool) {
        guard force || presentedPendingPairings != adapter.pendingPairings else { return }
        presentedPendingPairings = adapter.pendingPairings
        pendingPairings.setViews(adapter.pendingPairings.map { pending in
            let name = adapter.launcher?.devices.first(where: { $0.serial == pending.serial })?.model ?? pending.serial
            let block = self.column([
                self.label("Phone approval needs local completion · \(name)", heading: true),
                self.label("Local recovery expires \(pending.expires.formatted(date: .abbreviated, time: .shortened))."),
                self.label("The phone approved this Mac, but local credential storage or policy setup did not finish. Finish Approved Pairing retries authenticated setup without silently replacing an existing trust. If it expired or cannot be read, forget this pending pairing, remove the old Mac trust on the phone, and use a fresh link."),
                self.row([
                    self.brokerButton("Finish Approved Pairing") { [weak self] in self?.finishPairing(pending) },
                    self.brokerButton("Forget Pending Pairing…") { [weak self] in self?.forgetPairing(deviceID: pending.id, name: name) }
                ])
            ])
            for child in block.arrangedSubviews { child.widthAnchor.constraint(equalTo: block.widthAnchor).isActive = true }
            return block
        })
    }
    private func finishPairing(_ pending: CompanionDesktopPendingPairing) {
        guard adapter.brokerUnavailableMessage == nil else { return }
        run("Finishing the phone-approved local pairing…") { [weak self] in
            guard let self else { throw CancellationError() }
            let reply = try await self.adapter.broker.request(operation: "recover_pairing", payload: ["device_id": .string(pending.id)])
            try Task.checkCancellation()
            guard reply.data["status"]?.string == "approved" else { throw CompanionBoundaryError("pairing_not_complete", "The approved pairing could not be completed. Forget the pending pairing and use a fresh phone link.") }
            self.selectedID = pending.id
            try await self.adapter.refreshStatus()
            self.loadCatalog()
            self.trusts.setViews([self.label("Pairing completed. Choose Refresh Trusted Macs to review access.")])
            return "Phone-approved pairing completed. Authenticated companion connected."
        }
    }
    private func revoke(_ id: String, phone: CompanionDesktopDevice) {
        guard companionUnavailableMessage == nil else { return }
        let alert = NSAlert(); alert.messageText = "Revoke this Mac's companion access?"; alert.informativeText = "Its credential will stop working immediately. Existing Android debugging authorization is separate."; alert.addButton(withTitle: "Revoke"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        run("Revoking trusted Mac…") { [weak self] in guard let self else { throw CancellationError() }; _ = try await self.adapter.broker.request(operation: "revoke", payload: ["device_id": .string(phone.id), "trust_id": .string(id)]); try await self.adapter.refreshStatus(); return "Companion access revoked." }
    }
    func loadCatalog() {
        if let issue = adapter.brokerUnavailableMessage { appStatus.stringValue = issue; return }
        guard let phone, phone.connected else { appStatus.stringValue = "Connect and pair the companion before reading its catalog. The main launcher can still discover apps through ADB."; return }
        appStatus.stringValue = "Reading first app page…"; adapter.refreshCatalog(deviceID: phone.id)
    }
    func catalogStatus(_ text: String, phone origin: CompanionDesktopDevice) {
        guard !stopped, selectedID == origin.id, phone?.trustID == origin.trustID else { return }; appStatus.stringValue = text
    }
    func acceptCatalog(_ snapshot: CompanionCatalogSync.Snapshot, phone origin: CompanionDesktopDevice, complete: Bool) {
        guard surfaceVisible, adapter.brokerUnavailableMessage == nil, selectedID == origin.id, phone?.trustID == origin.trustID else { return }
        apps = snapshot.apps
        selection = snapshot.selection
        appsProjectionDirty = true
        notificationProjectionDirty = true
        refreshCatalogProjection()
        appStatus.stringValue = "\(apps.count) apps loaded\(complete ? ". Changes update automatically while this window is visible." : " · reading more…")"
        if complete {
            onCatalogChange?()
            catalogTask?.cancel(); let token = UUID(); catalogToken = token
            catalogTask = Task { [weak self] in
                guard let self else { return }
                let chosen = Set(snapshot.selection.compactMap { $0.value ? $0.key : nil })
                guard !chosen.isEmpty, let catalog = self.adapter.launcher?.managedCatalog else { self.updatePendingExports([]); return }
                let aliases = Set(origin.aliases)
                guard let active = try? await Task.detached(priority: .utility, operation: {
                    Set(try catalog.records().filter { aliases.contains($0.deviceSerial) && $0.availability == .active && $0.location == .active }.map(\.packageName))
                }).value, !Task.isCancelled, self.catalogToken == token, self.selectedID == origin.id, self.phone?.trustID == origin.trustID else { return }
                self.updatePendingExports(chosen.subtracting(active))
            }
        }
    }
    private func updatePendingExports(_ updated: Set<String>) {
        guard pendingExports != updated else { return }
        pendingExports = updated
        reloadCatalogTable(.apps)
        onCatalogChange?()
    }
    func controlTextDidChange(_ obj: Notification) {
        if obj.object as? NSTextField === notificationFilters { notificationDraftChanged(); return }
        if obj.object as? NSSearchField === notificationSearch { notificationProjectionDirty = true }
        else if obj.object as? NSSearchField === appSearch { appsProjectionDirty = true }
        refreshCatalogProjection()
    }
    private func catalogMatches(_ query: String) -> [CompanionApp] {
        guard !query.isEmpty else { return apps }
        return apps.filter { $0.label.localizedCaseInsensitiveContains(query) || $0.packageName.localizedCaseInsensitiveContains(query) }
    }
    private func refreshCatalogProjection() {
        switch visibleCatalogTable {
        case .apps where appsProjectionDirty:
            appsProjectionDirty = false
            filtered = catalogMatches(appSearch.stringValue).sorted { a, b in
                let af = favoritePackages.contains(a.packageName), bf = favoritePackages.contains(b.packageName)
                return af != bf ? af : a.label.localizedStandardCompare(b.label) == .orderedAscending
            }
            appTable.reloadData()
        case .notifications where notificationProjectionDirty:
            notificationProjectionDirty = false
            let selectedPackage = selectedNotificationPackage
            notificationApps = catalogMatches(notificationSearch.stringValue)
            reloadNotificationRows(retaining: selectedPackage)
        default: break
        }
    }
    private var selectedNotificationPackage: String? {
        let row = notificationTable.selectedRow
        return notificationApps.indices.contains(row) ? notificationApps[row].packageName : nil
    }
    private func reloadNotificationRows(retaining package: String?) {
        notificationTable.reloadData()
        guard let package, let row = notificationApps.firstIndex(where: { $0.packageName == package }) else {
            notificationTable.deselectAll(nil)
            return
        }
        if notificationTable.selectedRow != row {
            notificationTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
    }
    private func reloadCatalogTable(_ page: CompanionPage) {
        switch page {
        case .apps:
            if visibleCatalogTable == .apps { appTable.reloadData() }
            else { appsProjectionDirty = true }
        case .notifications:
            if visibleCatalogTable == .notifications { reloadNotificationRows(retaining: selectedNotificationPackage) }
            else { notificationProjectionDirty = true }
        default: break
        }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { tableView === notificationTable ? notificationApps.count : filtered.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row index: Int) -> NSView? {
        if tableView === notificationTable {
            guard notificationApps.indices.contains(index) else { return nil }; let app = notificationApps[index]
            let check = NSButton(checkboxWithTitle: app.label, target: nil, action: nil); check.state = notificationSelection.contains(app.packageName) ? .on : .off; check.isEnabled = notificationAllowsEditing; check.toolTip = app.packageName; check.setAccessibilityLabel("Allow notifications from \(app.label)")
            return CompanionCheckCell(button: check) { [weak self] selected in
                self?.setNotificationAppAllowed(app.packageName, allowed: selected)
            }
        }
        guard filtered.indices.contains(index) else { return nil }; let app = filtered[index]
        let check = NSButton(checkboxWithTitle: app.label, target: nil, action: nil); check.toolTip = app.packageName; check.state = (selection[app.packageName] ?? app.exportToMac ?? true) ? .on : .off; check.setAccessibilityLabel("Export \(app.label) to Spotlight")
        check.isEnabled = adapter.brokerUnavailableMessage == nil
        check.setAccessibilityHelp(adapter.brokerUnavailableMessage)
        let cell = CompanionCheckCell(button: check) { [weak self] value in self?.setExport(app, selected: value) }
        let icon = NSImageView(image: app.iconSha256.flatMap { icons[$0] } ?? NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil) ?? NSImage()); icon.imageScaling = .scaleProportionallyUpOrDown; icon.widthAnchor.constraint(equalToConstant: 30).isActive = true; icon.heightAnchor.constraint(equalToConstant: 30).isActive = true
        if let hash = app.iconSha256, icons[hash] == nil { queueIcon(hash) }
        let favorite = button(favoritePackages.contains(app.packageName) ? "★" : "☆") { [weak self] in self?.toggleFavorite(app.packageName) }; favorite.setAccessibilityLabel("Favorite \(app.label)")
        let open = brokerButton("Open on Mac") { [weak self] in self?.sendRemoteCommand("open_app", payload: ["package_name": .string(app.packageName)]) }
        cell.setContentHuggingPriority(.defaultLow, for: .horizontal)
        var actions: [NSView] = [icon, cell, favorite]
        if pendingExports.contains(app.packageName) {
            let retry = brokerButton("Retry Wrapper") { [weak self] in self?.setExport(app, selected: true) }; retry.setAccessibilityLabel("Retry Spotlight wrapper for \(app.label)"); actions.append(retry)
        }
        actions.append(open); return row(actions)
    }
    private func toggleFavorite(_ package: String) {
        guard let selectedID else { return }
        if favoritePackages.remove(package) == nil {
            guard favoritePackages.count < 4096 else { return }
            favoritePackages.insert(package)
        }
        localDefaults.set(Array(favoritePackages).sorted(), forKey: "companion-favorites-\(selectedID)")
        appsProjectionDirty = true
        refreshCatalogProjection()
        onCatalogChange?()
    }
    private func queueIcon(_ hash: String) {
        guard adapter.brokerUnavailableMessage == nil, let phone, icons[hash] == nil, iconTasks[hash] == nil, !iconQueue.contains(where: { $0.0 == hash }), iconQueue.count < 64 else { return }
        iconQueue.append((hash, phone.id)); pumpIcons()
    }
    private func pumpIcons() {
        guard adapter.brokerUnavailableMessage == nil else { return }
        let epoch = adapter.statusEpoch
        while iconTasks.count < (phone?.profile.assetConcurrency ?? 2), !iconQueue.isEmpty {
            let (hash, device) = iconQueue.removeFirst()
            iconTasks[hash] = Task { [weak self] in
                guard let self else { return }; defer { self.iconTasks.removeValue(forKey: hash); self.pumpIcons() }
                if let bytes = try? await self.adapter.broker.icon(deviceID: device, hash: hash), !Task.isCancelled, self.adapter.statusEpoch == epoch, self.selectedID == device, let image = NSImage(data: bytes) {
                    image.size = NSSize(width: 30, height: 30); if self.icons.count >= 128 { self.icons.removeAll() }; self.icons[hash] = image
                    let rows = IndexSet(self.filtered.indices.filter { self.filtered[$0].iconSha256 == hash }); self.appTable.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
                }
            }
        }
    }
    private func setExport(_ app: CompanionApp, selected: Bool) {
        guard let phone, adapter.brokerUnavailableMessage == nil else { return }
        let epoch = adapter.statusEpoch
        if lastExportUpdate?.running == true { return }
        run("Updating Spotlight availability…", report: { [weak self] message, running in
            guard let self, self.selectedID == phone.id, self.phone?.trustID == phone.trustID else { return }
            self.lastExportUpdate = (app.packageName, message, running)
            self.onCatalogChange?()
        }) { [weak self] in
            guard let self else { throw CancellationError() }
            guard let launcher = self.adapter.launcher else { throw CancellationError() }
            try await DeviceOnboardingAgent.ensureInstalled(hostBundleURL: Bundle.main.bundleURL, toolchain: launcher.toolchain, paths: launcher.managedCatalog.paths)
            guard self.adapter.statusEpoch == epoch, self.selectedID == phone.id, self.phone?.trustID == phone.trustID else { throw CancellationError() }
            let id = UUID()
            do { _ = try await self.adapter.broker.request(operation: "export_selection_set", payload: ["device_id": .string(phone.id), "package_name": .string(app.packageName), "selected": .bool(selected)], requestID: id) }
            catch { self.reloadCatalogTable(.apps); throw error }
            try Task.checkCancellation()
            guard self.selectedID == phone.id, self.phone?.trustID == phone.trustID else { throw CancellationError() }
            self.selection[app.packageName] = selected
            if selected { self.pendingExports.insert(app.packageName) }
            else { self.pendingExports.remove(app.packageName) }
            self.reloadCatalogTable(.apps); self.onCatalogChange?()
            return try await self.waitForHostReceipt(id, device: phone.id, pending: "Choice saved. Waiting for the Mac app update…", appliedMessage: { result in
                guard !Task.isCancelled, self.selectedID == phone.id, self.phone?.trustID == phone.trustID else { return nil }
                let isPending = result["materialization_pending"]?.bool == true
                if isPending { self.pendingExports.insert(app.packageName) }
                else { self.pendingExports.remove(app.packageName) }
                self.reloadCatalogTable(.apps); self.onCatalogChange?()
                if isPending {
                    let retry = self.embedded ? "Retry Mac App" : "Retry Wrapper"
                    let detail = result["message"]?.string.map { " \($0)" } ?? ""
                    return "Mac app creation is pending. Choose \(retry) to try again.\(detail)"
                }
                return selected ? "Available in Spotlight on this Mac." : "Removed from Spotlight on this Mac."
            })
        }
    }
    private var visibleSessionRows: [[String: CompanionJSON]] {
        let localIDs = Set(adapter.launcher?.sessions.keys.map { $0.uuidString.lowercased() } ?? []).union(adapter.launcher?.launchedSessionIDs ?? [])
        return adapter.sessionSnapshot.filter {
            $0["device_id"]?.string == selectedID && (!embedded || !localIDs.contains($0["session_id"]?.string?.lowercased() ?? ""))
        }
    }
    private func renderSessions(force: Bool = false) {
        let values = visibleSessionRows
        guard force || values != presentedSessions || selectedID != presentedSessionPhone else { return }
        presentedSessions = values
        presentedSessionPhone = selectedID
        sessionStopControls.removeAll(keepingCapacity: true)
        let trustID = phone?.trustID
        let rows: [NSView] = values.map { value in
            let title = value["label"]?.string ?? value["package"]?.string ?? "Android app"
            let phase = value["phase"]?.string ?? "unknown"
            let state = adapter.brokerUnavailableMessage == nil ? phase : "Last reported \(phase)"
            let target = SessionStopTarget(value, trustID: trustID)
            let stop = button("Stop") { [weak self] in
                guard let target else { return }
                self?.stopRemoteSession(target, title: title)
            }
            stop.setAccessibilityIdentifier("sessions.stop")
            stop.setAccessibilityLabel("Stop \(title)")
            let guidance = label("")
            guidance.textColor = .secondaryLabelColor
            guidance.setAccessibilityIdentifier("sessions.stop.guidance")
            sessionStopControls.append(.init(target: target, row: value, button: stop, guidance: guidance))
            let content = column([row([label("\(title) · \(state) · \(value["backend"]?.string ?? "unknown")"), stop]), guidance])
            content.spacing = 4
            guidance.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
            return content
        }
        sessions.setViews(rows.isEmpty ? [label(embedded ? "No sessions are registered in other Mac apps for this phone." : "No Mac sessions are registered for this phone.")] : rows)
    }
    func refreshLocalSessions() {
        renderSessions()
        updateSessionStopButtons()
    }
    private func sessionStopIssue(target: SessionStopTarget?, row: [String: CompanionJSON], phone: CompanionDesktopDevice?) -> String? {
        if let issue = adapter.brokerUnavailableMessage { return issue }
        guard let phone, phone.paired else { return "Close the app window on this Mac, or pair the phone again in Devices." }
        guard let target, target.trustID == phone.trustID else { return "Choose Refresh Sessions to verify which Mac app owns this session." }
        guard row["owner_command_protocol"]?.number == 2 else {
            return "Close the app window directly, or reopen it with an updated DroidAlly wrapper."
        }
        switch row["phase"]?.string {
        case "stopping": return "The app is already stopping."
        case "stopped": return "This session has already stopped."
        default: break
        }
        if row["local_stop_supported"]?.bool == true { return nil }
        let recovery = "Reconnect the phone in Devices, or close the app window directly on this Mac."
        guard phone.connected else { return "This older Mac app needs a connected phone. \(recovery)" }
        guard let launcher = adapter.launcher, launcher.deviceDiscoveryIssue == nil,
              launcher.devices.contains(where: { phone.aliases.contains($0.serial) && $0.state == "device" }) else {
            return "This older Mac app needs an authorized Android connection. \(recovery)"
        }
        return nil
    }
    private func updateSessionStopButtons() {
        let phone = self.phone
        for control in sessionStopControls {
            let issue = sessionStopIssue(target: control.target, row: control.row, phone: phone)
            let help = issue ?? (action == nil ? nil : "Wait for the current action to finish.")
            control.button.isEnabled = !stopped && help == nil
            control.button.toolTip = help
            control.button.setAccessibilityHelp(help)
            // The shared status already explains an outage and the current action.
            let message = adapter.brokerUnavailableMessage == nil ? issue ?? "" : ""
            if control.guidance.stringValue != message { control.guidance.stringValue = message }
            control.guidance.isHidden = message.isEmpty
        }
    }
    private func currentSessionStopRow(_ target: SessionStopTarget) -> [String: CompanionJSON]? {
        let sessionsSelected = embedded ? activePage == .sessions : (tabs.selectedTabViewItem?.identifier as? String) == "Sessions"
        guard surfaceVisible, sessionsSelected, selectedID == target.deviceID, phone?.trustID == target.trustID else { return nil }
        return visibleSessionRows.first { SessionStopTarget($0, trustID: target.trustID) == target }
    }
    private func stopRemoteSession(_ target: SessionStopTarget, title: String) {
        let stale = "This session changed. Choose Refresh Sessions before trying again."
        let unconfirmed = "Couldn’t confirm the session stopped. Choose Refresh Sessions and check the app window before trying again."
        guard let row = currentSessionStopRow(target) else { status.stringValue = stale; return }
        if let issue = sessionStopIssue(target: target, row: row, phone: phone) { status.stringValue = issue; return }
        guard action == nil else { return }
        run("Requesting Stop for \(title)…", report: { [weak self] _, running in
            guard let self else { return }
            self.sessionStopActionToken = running ? self.actionToken : nil
        }) { [weak self] in
            guard let self, let row = self.currentSessionStopRow(target) else { return stale }
            if let issue = self.sessionStopIssue(target: target, row: row, phone: self.phone) { return issue }
            let id = UUID()
            do {
                let receipt = try await self.adapter.broker.request(operation: "host_stop_session", payload: target.payload, requestID: id)
                guard receipt.data["request_id"]?.string.flatMap(UUID.init(uuidString:)) == id else { return unconfirmed }
                let result = try await self.waitForHostReceipt(id, device: target.deviceID,
                    pending: "Waiting for the Mac app that owns \(title) to stop its session…", unconfirmedMessage: unconfirmed) { result in
                    guard result["phase"]?.string == "stopped",
                          result["session_id"]?.string.flatMap(UUID.init(uuidString:)) == target.sessionID else { return unconfirmed }
                    return "Stopped \(title)."
                }
                if result != unconfirmed { try? await self.adapter.refreshStatus() }
                return result
            } catch let error as CompanionBoundaryError {
                return "\(error.localizedDescription) Choose Refresh Sessions to check the current window."
            } catch is CancellationError { throw CancellationError() }
            catch { return unconfirmed }
        }
    }
    private func sendRemoteCommand(_ kind: String, payload: [String: CompanionJSON]) {
        guard let phone, adapter.brokerUnavailableMessage == nil else { return }
        run("Requesting \(kind.replacingOccurrences(of: "_", with: " ")) on this Mac…") { [weak self] in guard let self else { throw CancellationError() }; let id = UUID(); _ = try await self.adapter.broker.request(operation: "host_command", payload: ["device_id": .string(phone.id), "kind": .string(kind), "payload": .object(payload)], requestID: id); return try await self.waitForHostReceipt(id, device: phone.id, pending: "Waiting for the exact Mac session owner…") }
    }
    private func waitForHostReceipt(_ id: UUID, device: String, pending: String, unconfirmedMessage: String? = nil, appliedMessage: (([String: CompanionJSON]) -> String?)? = nil) async throws -> String {
        let deadline = CompanionClock.nowMS() + 30_000
        repeat {
            try Task.checkCancellation(); status.stringValue = pending
            let reply = try await adapter.broker.request(operation: "command_status", payload: ["device_id": .string(device), "request_id": .string(id.uuidString)])
            if let unconfirmedMessage, reply.data["request_id"]?.string.flatMap(UUID.init(uuidString:)) != id {
                return unconfirmedMessage
            }
            let phase = reply.data["status"]?.string, result = reply.data["result"]?.object ?? [:]
            if phase == "applied" {
                if let message = appliedMessage?(result) { return message }
                return "Applied · \(result["phase"]?.string ?? result["state"]?.string ?? result["profile"]?.string ?? "completed")\(result["message"]?.string.map { ": \($0)" } ?? "")"
            }
            if phase == "rejected" { throw CompanionBoundaryError(result["code"]?.string ?? "action_rejected", result["message"]?.string ?? "The owning Mac process rejected this action. Refresh its state before retrying.") }
            if phase == "unknown", let unconfirmedMessage { return unconfirmedMessage }
            try await Task.sleep(nanoseconds: 350_000_000)
        } while CompanionClock.nowMS() < deadline
        return unconfirmedMessage ?? "Outcome not confirmed for this request. Refresh state before retrying; the request was not sent again."
    }
    private func sendText(url: Bool) {
        let text = outgoing.string
        guard !text.isEmpty, text.utf8.count <= (url ? 8192 : 65536) else { status.stringValue = "Enter nonempty text within the 64 KiB text or 8 KiB link limit."; return }
        if url { guard let value = URL(string: text), ["http", "https"].contains(value.scheme?.lowercased() ?? ""), value.host != nil else { status.stringValue = "Use an http or https web link."; return } }
        sendHandoff("share_send", kind: url ? "share_url" : "share_text", text: text)
    }
    private func sendClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty, text.utf8.count <= 65536 else { status.stringValue = "The Mac clipboard must contain text no larger than 64 KiB."; return }
        sendHandoff("clipboard_send", kind: nil, text: text)
    }
    private func sendHandoff(_ operation: String, kind: String?, text: String) {
        let capability = operation == "clipboard_send" ? "clipboard" : "share"
        guard let phone, handoffCapabilityIssue(capability) == nil else { return }
        run("Sending selected content to phone…") { [weak self] in
            guard let self, self.phone?.id == phone.id, self.phone?.trustID == phone.trustID else { throw CancellationError() }
            var payload: [String: CompanionJSON] = ["device_id": .string(phone.id), "payload": .object(["text": .string(text)])]
            if let kind { payload["kind"] = .string(kind) }
            let receipt: CompanionBrokerReply
            do { receipt = try await self.adapter.broker.request(operation: operation, payload: payload) }
            catch let error as CompanionBoundaryError where error.code == "invalid_request" {
                throw CompanionBoundaryError(error.code, "The phone declined this content. In DroidAlly on Android, check Settings → Sharing permissions → Allow explicit clipboard and text sharing, then try again.")
            }
            guard receipt.data["status"]?.string == "applied" else {
                return "Phone receipt: delivery unconfirmed. Check received items on the phone before sending again."
            }
            return "Phone receipt: delivered. Open received items in DroidAlly on the phone to use the content."
        }
    }
    private func sendFile() {
        guard let phone, canStartFileTransfer else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard canStartFileTransfer, self.phone?.id == phone.id, self.phone?.trustID == phone.trustID else {
            status.stringValue = "The phone or transfer state changed. Review the current phone before sending the file."
            return
        }
        transfers.send(url, phone: phone)
    }
    private var inboxClearInProgress: Bool {
        inboxClear?.token == inboxToken && inboxClear?.phase == .clearing
    }
    private var inboxActionBlocker: String? {
        guard let clear = inboxClear, clear.token == inboxToken else { return nil }
        return clear.phase == .clearing
            ? "Wait for the inbox clear to finish."
            : "Choose Refresh Inbox or Refresh Notifications to check which items remain."
    }
    private func inboxScopeIsCurrent(token: UUID, epoch: UUID, deviceID: String, trustID: String) -> Bool {
        !stopped && !windowClosed && !Task.isCancelled && adapter.statusEpoch == epoch &&
            inboxToken == token && selectedID == deviceID && phone?.trustID == trustID
    }
    func loadInbox(force: Bool = false) async {
        guard adapter.brokerUnavailableMessage == nil, let phone, phone.paired, let trustID = phone.trustID else { return }
        let token = inboxToken
        let epoch = adapter.statusEpoch
        let shouldPoll = (phone.connected || inboxReadToken != token) && CompanionClock.nowMS() - lastInboxMS >= 3000
        guard !inboxClearInProgress, inboxLoadingToken != token, force || shouldPoll else { return }
        lastInboxMS = CompanionClock.nowMS()
        inboxLoadingToken = token; updateTaskButtonEnablement()
        defer { if inboxLoadingToken == token { inboxLoadingToken = nil; updateTaskButtonEnablement() } }
        func scopeIsCurrent() -> Bool {
            !inboxClearInProgress && inboxScopeIsCurrent(token: token, epoch: epoch, deviceID: phone.id, trustID: trustID)
        }
        do {
            var result: [[String: CompanionJSON]] = [], cursor: String?
            repeat {
                guard scopeIsCurrent() else { return }
                var payload: [String: CompanionJSON] = ["device_id": .string(phone.id)]; if let cursor { payload["after_id"] = .string(cursor) }
                let reply = try await adapter.broker.request(operation: "inbox_list", payload: payload)
                let page = (reply.data["items"]?.array ?? []).compactMap(\.object)
                let next = reply.data["next_cursor"]?.string
                guard next == nil || (!page.isEmpty && next != cursor) else {
                    throw CompanionBoundaryError("inbox_cursor_stalled", "The inbox changed while loading. Choose Refresh Inbox to try again.")
                }
                result += page
                cursor = next
                guard result.count <= 64 else { throw CompanionBoundaryError("inbox_too_large", "The inbox exceeded its bound.") }
            } while cursor != nil
            guard scopeIsCurrent() else { return }
            inboxReadToken = token
            if inboxClear?.token == token, inboxClear?.phase == .awaitingRefresh { inboxClear = nil }
            if items != result {
                refreshNotificationPolicyOnNewEvidence(in: result)
                items = result
                renderInbox()
                await showNotifications()
            }
        } catch { if force, scopeIsCurrent() { status.stringValue = error.localizedDescription } }
    }
    private func renderInbox() {
        var shareRows: [NSView] = [], noteRows: [NSView] = []
        var rows: [InboxRowKey: InboxRow] = [:]
        for (index, item) in items.enumerated().reversed() {
            guard let kind = item["kind"]?.string, let payload = item["payload"]?.object else { continue }
            let key = item["id"]?.string.flatMap { $0.isEmpty ? nil : InboxRowKey.id($0) } ?? .position(index)
            guard rows[key] == nil else { continue }
            let presented: InboxRow
            if let existing = inboxRows[key], existing.item == item {
                presented = existing
            } else {
                let token = UUID()
                if kind == "notification_posted" {
                    presented = notificationRow(item, payload: payload, key: key, token: token)
                } else if let handoff = handoffRow(item, kind: kind, payload: payload, key: key, token: token) {
                    presented = handoff
                } else {
                    continue
                }
            }
            rows[key] = presented
            if kind == "notification_posted" {
                noteRows.append(presented.view)
            } else {
                shareRows.append(presented.view)
            }
        }
        inboxRows = rows
        let owner = embedded ? hostWindow : window
        let focusedView = owner?.firstResponder as? NSView
        let handoffChanged = inbox.reconcileInboxViews(shareRows.isEmpty ? [emptyHandoff] : shareRows)
        let notificationsChanged = notificationItems.reconcileInboxViews(noteRows.isEmpty ? [emptyNotifications] : noteRows)
        if handoffChanged || notificationsChanged {
            owner?.recalculateKeyViewLoop()
            if let owner, let focusedView, focusedView.window === owner, !focusedView.isHiddenOrHasHiddenAncestor,
               owner.firstResponder !== focusedView {
                owner.makeFirstResponder(focusedView)
            }
        }
        updateTransferButtons()
        updateNotificationActionButtons()
    }
    private func inboxRowIsCurrent(_ key: InboxRowKey, token: UUID) -> Bool {
        !stopped && !windowClosed && inboxActionBlocker == nil && inboxRows[key]?.token == token
    }
    private func inboxAction(_ title: String, label: String, key: InboxRowKey, token: UUID,
                             _ handler: @escaping (CompanionWindowController) -> Void) -> NSButton {
        let control = button(title) { [weak self] in
            guard let self, self.inboxRowIsCurrent(key, token: token) else { return }
            handler(self)
        }
        control.setAccessibilityLabel(label)
        return control
    }
    private func inboxAccessibilityPreview(_ text: String) -> String {
        text.prefix(80).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    private func handoffRow(_ item: [String: CompanionJSON], kind: String, payload: [String: CompanionJSON],
                            key: InboxRowKey, token: UUID) -> InboxRow? {
        if kind == "file_shared" {
            let size = payload["size"]?.number.flatMap {
                $0.isFinite && $0 >= 0 && $0 <= 52_428_800 && $0.rounded() == $0 ? "\(Int($0)) bytes" : nil
            } ?? "size unknown"
            let name = payload["display_name"]?.string ?? "Shared file"
            let save = inboxAction("Save File…", label: "Save file, \(inboxAccessibilityPreview(name))", key: key, token: token) {
                $0.saveReceivedFile(payload, key: key, token: token)
            }
            return .init(item: item, token: token, view: row([label("File · \(name) · \(size)"), save]), fileButton: save)
        }
        guard ["share_text", "share_url", "clipboard", "clipboard_text", "share"].contains(kind),
              let text = payload["text"]?.string else { return nil }
        let preview = inboxAccessibilityPreview(text)
        let copyTitle = kind == "share_url" ? "Copy received link" : "Copy received text"
        let copy = inboxAction("Copy", label: preview.isEmpty ? copyTitle : "\(copyTitle), \(preview)", key: key, token: token) { _ in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        var actions = [copy]
        if kind == "share_url", let url = CompanionShareAction.webURL(text) {
            actions.append(inboxAction("Open Link…", label: "Open received link, \(preview)", key: key, token: token) {
                $0.openReceivedLink(url, key: key, token: token)
            })
        }
        let title = label("\(kind.replacingOccurrences(of: "_", with: " ")) · \(String(text.prefix(1000)))")
        return .init(item: item, token: token, view: column([title] + actions), localButtons: actions)
    }
    private func openReceivedLink(_ url: URL, key: InboxRowKey, token: UUID) {
        let alert = NSAlert()
        alert.messageText = "Open this phone-shared web link?"
        alert.informativeText = String(url.absoluteString.prefix(8192))
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard inboxRowIsCurrent(key, token: token) else {
            status.stringValue = "The inbox changed. Review the received link before opening it."
            return
        }
        if !NSWorkspace.shared.open(url) {
            status.stringValue = "macOS couldn’t open the link. Use Copy to paste it into your browser."
        }
    }
    private func saveReceivedFile(_ payload: [String: CompanionJSON], key: InboxRowKey, token: UUID) {
        guard let phone, canStartFileTransfer else { return }
        let panel = NSSavePanel()
        panel.message = "Choose a new file name. DroidAlly preserves existing files."
        panel.nameFieldStringValue = String((payload["display_name"]?.string ?? "Shared file").split(whereSeparator: { $0 == "/" || $0 == ":" || $0 == "\\" }).last ?? "Shared file")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard inboxRowIsCurrent(key, token: token), canStartFileTransfer,
              self.phone?.id == phone.id, self.phone?.trustID == phone.trustID else {
            status.stringValue = "The phone or transfer state changed. Review the current phone’s inbox before saving the file."
            return
        }
        transfers.receive(payload, destination: url, phone: phone)
    }
    private func clearInbox() {
        guard clearInboxButton.isEnabled, let phone, let trustID = phone.trustID else { return }
        let token = inboxToken, epoch = adapter.statusEpoch
        let alert = NSAlert()
        alert.messageText = "Clear received items for \(phone.name)?"
        alert.informativeText = "This clears shared items and mirrored notifications for this phone inside DroidAlly. Files you saved elsewhere stay in place."
        alert.addButton(withTitle: "Clear Inbox")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard clearInboxButton.isEnabled, inboxScopeIsCurrent(token: token, epoch: epoch, deviceID: phone.id, trustID: trustID) else {
            status.stringValue = "The inbox changed while confirmation was open. Review the selected phone’s inbox before trying again."
            return
        }
        // Reserve the exact inbox before yielding so a background refresh
        // cannot publish a snapshot captured before the clear.
        inboxClear = (token, .clearing)
        run("Clearing companion inbox…", requiresBroker: false) { [weak self] in
            guard let self else { throw CancellationError() }
            var confirmed = false
            defer {
                if self.inboxClear?.token == token {
                    self.inboxClear = confirmed ? nil : (token, .awaitingRefresh)
                    self.updateTaskButtonEnablement()
                }
            }
            let unconfirmed = "Couldn’t confirm that the inbox was cleared. Choose Refresh Inbox to check the saved items before trying again."
            guard self.inboxScopeIsCurrent(token: token, epoch: epoch, deviceID: phone.id, trustID: trustID) else { return unconfirmed }
            let reply: CompanionBrokerReply
            do {
                reply = try await self.adapter.broker.request(operation: "inbox_clear_scoped", payload: [
                    "device_id": .string(phone.id), "expected_trust_id": .string(trustID)
                ])
            } catch let error as CompanionBoundaryError where error.code == "trust_changed" {
                return "The saved pairing changed. Choose Refresh Inbox and review the current phone before clearing its items."
            } catch let error as CompanionBoundaryError where ["unsupported_operation", "phone_unavailable"].contains(error.code) {
                return "The local companion service could not verify this pairing for clearing. Quit and reopen the current DroidAlly app, then choose Refresh Inbox."
            } catch {
                return unconfirmed
            }
            guard reply.data["status"]?.string == "cleared",
                  self.inboxScopeIsCurrent(token: token, epoch: epoch, deviceID: phone.id, trustID: trustID) else { return unconfirmed }
            confirmed = true
            self.inboxReadToken = token
            self.items = []
            self.renderInbox()
            return "Inbox cleared."
        }
    }
    private var notificationPackageEntries: [String] {
        notificationFilters.stringValue.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
    private var notificationDraftMatchesBase: Bool {
        guard let base = notificationDraftBase else { return true }
        return base.enabled == (notificationOptIn.state == .on) && notificationDraftPackages == base.packages
    }
    private var notificationUnavailable: String? {
        if let issue = adapter.brokerUnavailableMessage { return issue }
        guard let phone, phone.paired, phone.trustID != nil else { return "Pair the phone in Devices to see its saved notification settings." }
        guard phone.connected else { return "Reconnect the companion in Devices to see the phone’s current settings." }
        guard phone.capabilities.contains("notification_scope_v2"), phone.capabilities.contains(CompanionNotificationPolicy.capability) else {
            return "Update Android Companion in Devices to read and change the phone’s saved settings."
        }
        return nil
    }
    private var notificationAllowsEditing: Bool {
        notificationUnavailable == nil && notificationPolicy != nil && !notificationIsSaving
    }
    private func setNotificationAppAllowed(_ package: String, allowed: Bool) {
        guard notificationAllowsEditing else { return }
        var packages = notificationPackageEntries
        if allowed {
            if !packages.contains(package) { packages.append(package) }
        } else { packages.removeAll { $0 == package } }
        notificationFilters.stringValue = packages.joined(separator: ", ")
        notificationDraftChanged()
    }
    @objc private func notificationDraftChanged() {
        let entries = notificationPackageEntries
        let selection = Set(entries)
        if selection != notificationSelection { notificationSelection = selection; reloadCatalogTable(.notifications) }
        notificationDraftPackages = try? CompanionNotificationPolicy.validatedPackages(entries)
        notificationSaveNotice = nil
        updateNotificationPresentation()
    }
    private func copyNotificationDraft(from policy: CompanionNotificationPolicy?) {
        notificationDraftBase = policy
        notificationOptIn.state = policy?.enabled == true ? .on : .off
        let packages = policy?.packages ?? []
        notificationFilters.stringValue = packages.joined(separator: ", ")
        notificationDraftPackages = packages
        notificationSelection = Set(packages)
        reloadCatalogTable(.notifications)
    }
    private func discardNotificationDraft() {
        guard let policy = notificationPolicy, notificationAllowsEditing else { return }
        copyNotificationDraft(from: policy)
        notificationSaveNotice = nil
        updateNotificationPresentation()
    }
    private func updateNotificationPresentation() {
        let editable = notificationAllowsEditing
        let dirty = !notificationDraftMatchesBase
        let changedOnPhone = dirty && notificationDraftBase?.revision != notificationPolicy?.revision
        let status: String
        if let unavailable = notificationUnavailable { status = unavailable }
        else if let policy = notificationPolicy {
            let scope: String
            switch policy.packages.count {
            case 0: scope = "All eligible apps"
            case 1: scope = "1 selected app"
            default: scope = "\(policy.packages.count) selected apps"
            }
            var lines = ["Saved on phone: \(policy.enabled ? "Sharing on" : "Sharing off") · \(scope)."]
            if !policy.phoneSharingEnabled { lines.append("On Android, open DroidAlly → Settings → Sharing permissions and turn on Enable notification sharing.") }
            if !policy.androidAccessGranted { lines.append("On Android, open DroidAlly → Settings → Sharing permissions → Review Android notification access to allow access.") }
            if notificationIsSaving { lines.append("Saving changes on the phone…") }
            else {
                if let notificationSaveNotice { lines.append(notificationSaveNotice) }
                if changedOnPhone { lines.append("The phone changed since you started editing. Discard Changes to load its saved settings before editing again.") }
                else if notificationDraftPackages == nil { lines.append("Enter up to \(CompanionNotificationPolicy.packageLimit) valid Android package names, separated by commas.") }
                else if dirty { lines.append("You have unsaved changes.") }
            }
            status = lines.joined(separator: "\n")
        } else if notificationReadFailed {
            status = "Couldn’t read the phone’s saved notification settings. Choose Reload Saved Settings, or reconnect in Devices."
        } else {
            status = notificationSaveNotice ?? "Reading the phone’s saved notification settings…"
        }
        if notificationStatus.stringValue != status { notificationStatus.stringValue = status }
        notificationEditor?.isHidden = notificationDraftBase == nil
        if notificationOptIn.isEnabled != editable {
            notificationOptIn.isEnabled = editable
            notificationFilters.isEnabled = editable
            notificationSearch.isEnabled = editable
            reloadCatalogTable(.notifications)
        }
        reloadNotificationSettings.isEnabled = notificationUnavailable == nil && notificationPolicyTask == nil
        resetNotificationDraft.isEnabled = editable && dirty
        applyNotificationSettings.isEnabled = editable && dirty && !changedOnPhone && notificationDraftPackages != nil &&
            (notificationOptIn.state != .on || notificationPolicy?.phoneSharingEnabled == true)
        updateNotificationActionButtons()
    }
    private func resetNotificationPolicy(clearDraft: Bool) {
        notificationOperation = UUID()
        notificationIntent = UUID()
        notificationPolicyTask?.cancel()
        notificationPolicyTask = nil
        notificationPolicy = nil
        notificationReadAfter = -.infinity
        notificationEvidenceReadAfter = -.infinity
        notificationReadFailed = false
        notificationIsSaving = false
        if clearDraft {
            notificationSaveNotice = nil
            copyNotificationDraft(from: nil)
        }
    }
    private func refreshNotificationPolicyOnNewEvidence(in inbox: [[String: CompanionJSON]]) {
        let now = CompanionClock.nowMS()
        guard surfaceVisible, notificationUnavailable == nil, now >= notificationEvidenceReadAfter else { return }
        let existingIDs = Set(items.compactMap { $0["id"]?.string.flatMap(UUID.init(uuidString:)) })
        let needsRead = inbox.contains { item in
            guard item["kind"]?.string == "notification_posted",
                  let id = item["id"]?.string.flatMap(UUID.init(uuidString:)), !existingIDs.contains(id),
                  let payload = item["payload"]?.object, let target = notificationActionTarget(item, payload: payload) else { return false }
            return notificationPolicy?.permitsBanner(from: target.package) != true
        }
        guard needsRead else { return }
        // An inbox event can contradict a cached denial, but only a fresh policy can clear it.
        // Queue the read behind any in-flight read or save and bound retries from inbox changes.
        notificationEvidenceReadAfter = now + 3_000
        notificationReadAfter = -.infinity
        refreshNotificationPolicy()
    }
    private func refreshNotificationPolicy(force: Bool = false) {
        guard surfaceVisible else { updateNotificationPresentation(); return }
        guard notificationUnavailable == nil, let phone, let trustID = phone.trustID else {
            if notificationPolicy != nil || notificationPolicyTask != nil { resetNotificationPolicy(clearDraft: false) }
            updateNotificationPresentation()
            return
        }
        guard notificationPolicyTask == nil, force || CompanionClock.nowMS() >= notificationReadAfter else {
            updateNotificationPresentation()
            return
        }
        let operation = UUID(); notificationOperation = operation
        notificationReadAfter = CompanionClock.nowMS() + 15_000
        let adapter = adapter
        notificationPolicyTask = Task { [weak self] in
            do {
                let reply = try await adapter.readCurrentStatus("notification_policy_get", payload: ["device_id": .string(phone.id), "expected_trust_id": .string(trustID)])
                let policy = try CompanionNotificationPolicy(snapshot: reply.data, deviceID: phone.id, trustID: trustID)
                guard let self, self.notificationOperation == operation,
                      self.notificationContextValid(phoneID: phone.id, trustID: trustID) else { return }
                let previous = self.notificationPolicy
                self.notificationPolicyTask = nil
                self.notificationReadFailed = false
                if previous != policy { self.notificationIntent = UUID() }
                self.notificationPolicy = policy
                if self.notificationDraftBase == nil || self.notificationDraftMatchesBase ||
                    (policy.enabled == (self.notificationOptIn.state == .on) && policy.packages == self.notificationDraftPackages) {
                    if self.notificationDraftBase?.revision != policy.revision { self.copyNotificationDraft(from: policy) }
                }
                self.updateNotificationPresentation()
                if previous != policy { await self.showNotifications() }
            } catch {
                guard let self, self.notificationOperation == operation,
                      self.notificationContextValid(phoneID: phone.id, trustID: trustID) else { return }
                self.notificationPolicyTask = nil
                self.notificationPolicy = nil
                self.notificationIntent = UUID()
                self.notificationReadFailed = true
                self.updateNotificationPresentation()
            }
        }
        updateNotificationPresentation()
    }
    private func setNotifications() {
        guard applyNotificationSettings.isEnabled, let current = notificationPolicy, let packages = notificationDraftPackages else { return }
        let enabled = notificationOptIn.state == .on
        let operation = UUID(); notificationOperation = operation
        notificationPolicyTask?.cancel()
        notificationIsSaving = true
        notificationSaveNotice = nil
        let requestID = UUID(), broker = adapter.broker
        notificationPolicyTask = Task { [weak self] in
            do {
                let reply = try await broker.request(operation: "notification_preferences", payload: [
                    "device_id": .string(current.deviceID), "expected_trust_id": .string(current.trustID),
                    "payload": .object(["enabled": .bool(enabled), "packages": .array(packages.map(CompanionJSON.string)), "expected_revision": .string(current.revision)])
                ], requestID: requestID)
                guard let self, self.notificationOperation == operation,
                      self.notificationContextValid(phoneID: current.deviceID, trustID: current.trustID) else { return }
                guard reply.data["status"]?.string == "applied",
                      reply.data["request_id"]?.string.flatMap(UUID.init(uuidString:)) == requestID,
                      let snapshot = reply.data["result"]?.object,
                      let saved = try? CompanionNotificationPolicy(snapshot: snapshot, deviceID: current.deviceID, trustID: current.trustID),
                      saved.enabled == enabled, saved.packages == packages else {
                    throw CompanionBoundaryError("notification_outcome_unknown", "The phone did not confirm these changes.")
                }
                self.notificationPolicyTask = nil
                self.notificationIsSaving = false
                self.notificationIntent = UUID()
                self.notificationPolicy = saved
                self.notificationSaveNotice = "Changes saved on the phone."
                self.copyNotificationDraft(from: saved)
                self.updateNotificationPresentation()
                await self.showNotifications()
            } catch {
                guard let self, self.notificationOperation == operation,
                      self.notificationContextValid(phoneID: current.deviceID, trustID: current.trustID) else { return }
                self.notificationPolicyTask = nil
                self.notificationIsSaving = false
                self.notificationPolicy = nil
                self.notificationIntent = UUID()
                let code = (error as? CompanionBoundaryError)?.code
                switch code {
                case "notification_policy_changed": self.notificationSaveNotice = "The phone changed before your edits could be applied."
                case "notification_sharing_off": self.notificationSaveNotice = "The phone turned off notification sharing. Enable it on Android before applying your edits."
                default: self.notificationSaveNotice = "Couldn’t confirm the save. Checking the phone’s saved settings. Your edits are kept."
                }
                self.refreshNotificationPolicy(force: true)
            }
        }
        updateNotificationPresentation()
    }
    private func notificationContextValid(phoneID: String, trustID: String) -> Bool {
        !stopped && !windowClosed && !Task.isCancelled && notificationUnavailable == nil &&
            phone?.id == phoneID && phone?.trustID == trustID
    }
    func showNotifications() async {
        guard let policy = notificationPolicy, policy.enabled, policy.phoneSharingEnabled, policy.androidAccessGranted else { return }
        let phoneID = policy.deviceID, trustID = policy.trustID
        let intent = notificationIntent, snapshot = items
        func current() -> Bool { notificationIntent == intent && notificationContextValid(phoneID: phoneID, trustID: trustID) }
        guard await notificationsAuthorized(), current() else { return }
        for item in snapshot where item["kind"]?.string == "notification_posted" {
            guard current() else { return }
            guard let id = item["id"]?.string, !mirrorShown.contains(id), !mirrorInFlight.contains(id),
                  let p = item["payload"]?.object, let package = p["package_name"]?.string,
                  policy.permitsBanner(from: package) else { continue }
            guard item["trust_id"]?.string.flatMap({ UUID(uuidString: $0)?.uuidString.lowercased() }) == trustID else { continue }
            guard items.contains(where: { $0["id"]?.string == id && $0 == item }) else { continue }
            let content = UNMutableNotificationContent(); content.title = String(package.prefix(128)); content.body = "New phone notification. Open DroidAlly to view it."; content.userInfo = ["companion_item": id]; content.threadIdentifier = "droidally-companion"
            let identifier = "companion-\(id)"
            mirrorInFlight.insert(id)
            defer { mirrorInFlight.remove(id) }
            do { try await postNotification(UNNotificationRequest(identifier: identifier, content: content, trigger: nil)) } catch { continue }
            guard current(), items.contains(where: { $0["id"]?.string == id && $0 == item }) else { removeNotifications([identifier]); return }
            mirrorShown.insert(id)
            mirrorShownOldestFirst.append(id)
            if mirrorShownOldestFirst.count > 512 { mirrorShown.remove(mirrorShownOldestFirst.removeFirst()) }
        }
    }
    private struct NotificationActionTarget {
        let deviceID: String
        let trustID: String
        let package: String
        let key: String
        let actionID: String
        let item: [String: CompanionJSON]
    }
    private func notificationActionTarget(_ item: [String: CompanionJSON], payload: [String: CompanionJSON]) -> NotificationActionTarget? {
        guard let phone, phone.paired, item["device_id"]?.string == phone.id,
              let origin = item["trust_id"]?.string.flatMap({ UUID(uuidString: $0)?.uuidString.lowercased() }), origin == phone.trustID,
              let app = payload["package_name"]?.string, let key = payload["notification_key"]?.string, !key.isEmpty,
              let id = payload["action_id"]?.string, !id.isEmpty else { return nil }
        return NotificationActionTarget(deviceID: phone.id, trustID: origin, package: app, key: key, actionID: id, item: item)
    }
    private func notificationRow(_ item: [String: CompanionJSON], payload: [String: CompanionJSON],
                                 key: InboxRowKey, token: UUID) -> InboxRow {
        let app = payload["package_name"]?.string
        let title = payload["title"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? app ?? "Notification"
        let displayTitle = String(title.prefix(256))
        var controls: [NSView] = [label(displayTitle), label(String((payload["text"]?.string ?? "").prefix(2048)))]
        guard let target = notificationActionTarget(item, payload: payload) else {
            controls.append(label("Historical notification. Phone actions are unavailable for this pairing."))
            return .init(item: item, token: token, view: column(controls))
        }
        let description = inboxAccessibilityPreview(title)
        var actions: [(button: NSButton, package: String)] = []
        func addAction(_ name: String, label: String, _ handler: @escaping (CompanionWindowController) -> Void) {
            let actionButton = inboxAction(name, label: label, key: key, token: token, handler)
            actions.append((actionButton, target.package))
            controls.append(actionButton)
        }
        if payload["can_reply"]?.bool == true {
            addAction("Reply…", label: "Reply to notification, \(description)") { $0.replyNotification(target) }
        }
        addAction("Dismiss on Phone", label: "Dismiss notification on phone, \(description)") { $0.notificationAction(target) }
        return .init(item: item, token: token, view: column(controls), notificationButtons: actions)
    }
    private func notificationActionIssue(package: String) -> String? {
        if let blocker = inboxActionBlocker { return blocker }
        if let unavailable = companionUnavailableMessage { return unavailable }
        guard phone?.capabilities.contains("notification_scope_v2") == true else {
            return "Update Android Companion in Devices to reply or dismiss notifications."
        }
        if phone?.capabilities.contains(CompanionNotificationPolicy.capability) == true {
            guard let policy = notificationPolicy else {
                return notificationReadFailed && notificationPolicyTask == nil
                    ? "Couldn’t verify notification settings. Choose Reload Saved Settings."
                    : "Checking the phone’s current notification settings…"
            }
            if !policy.permitsBanner(from: package), notificationPolicyTask != nil, !notificationIsSaving {
                return "Checking the phone’s current notification settings…"
            }
            guard policy.phoneSharingEnabled else { return "Enable notification sharing in DroidAlly’s Android settings." }
            guard policy.androidAccessGranted else { return "Allow DroidAlly notification access on Android." }
            guard policy.enabled else { return "Turn on mirroring for this phone to use notification actions." }
            guard policy.packages.isEmpty || policy.packages.contains(package) else { return "The phone’s notification filter excludes this app." }
        }
        return action == nil ? nil : "Wait for the current action to finish."
    }
    private func updateNotificationActionButtons() {
        for row in inboxRows.values {
            for (button, package) in row.notificationButtons {
                let issue = notificationActionIssue(package: package)
                button.isEnabled = issue == nil
                button.toolTip = issue
                button.setAccessibilityHelp(issue)
            }
        }
    }
    private func showNotificationActionStatus(_ message: String) {
        notificationActionStatus.stringValue = message
        notificationActionStatus.isHidden = message.isEmpty
    }
    private func validateNotificationAction(_ target: NotificationActionTarget) -> Bool {
        guard surfaceVisible, phone?.id == target.deviceID, phone?.trustID == target.trustID,
              items.contains(target.item) else {
            showNotificationActionStatus("This notification changed. Choose Refresh Notifications to get its current actions.")
            return false
        }
        if let issue = notificationActionIssue(package: target.package) {
            showNotificationActionStatus(issue)
            return false
        }
        return true
    }
    private func replyNotification(_ target: NotificationActionTarget) {
        guard validateNotificationAction(target) else { return }
        let alert = NSAlert()
        alert.messageText = "Reply to phone notification"
        alert.informativeText = "Enter a reply of up to 4 KB. Android checks that the notification is still current."
        let text = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 26))
        text.setAccessibilityLabel("Phone notification reply")
        alert.accessoryView = text
        alert.addButton(withTitle: "Send Reply")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = text
        while alert.runModal() == .alertFirstButtonReturn {
            let reply = text.stringValue
            if !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, reply.utf8.count <= 4096 {
                notificationAction(target, reply: reply)
                return
            }
            alert.informativeText = "Enter a reply with some text and keep it within 4 KB, or choose Cancel."
        }
    }
    private func notificationAction(_ target: NotificationActionTarget, reply text: String? = nil) {
        guard validateNotificationAction(target) else { return }
        var payload: [String: CompanionJSON] = ["notification_key": .string(target.key), "action_id": .string(target.actionID)]
        if let text { payload["text"] = .string(text) }
        let requestID = UUID(), token = inboxToken
        let unconfirmed = "Couldn’t confirm the notification action. Choose Refresh Notifications and check the phone before trying again."
        run(text == nil ? "Dismissing notification on the phone…" : "Sending reply to the phone…", report: { [weak self] message, _ in
            guard let self, self.inboxToken == token else { return }
            self.showNotificationActionStatus(message)
        }) { [weak self] in
            guard let self, !Task.isCancelled, self.inboxToken == token, self.items.contains(target.item) else {
                return "This notification changed. Choose Refresh Notifications to get its current actions."
            }
            let receipt = try await self.adapter.broker.request(operation: text == nil ? "notification_dismiss" : "notification_reply",
                payload: ["device_id": .string(target.deviceID), "expected_trust_id": .string(target.trustID), "payload": .object(payload)], requestID: requestID)
            guard self.inboxToken == token else { return "The selected pairing changed. Choose Refresh Notifications to see its current actions." }
            guard receipt.data["request_id"]?.string.flatMap(UUID.init(uuidString:)) == requestID else { return unconfirmed }
            if receipt.data["status"]?.string == "rejected" { return "The phone declined this action. Choose Refresh Notifications to see the current actions." }
            guard receipt.data["status"]?.string == "applied" else { return unconfirmed }
            return text == nil ? "Phone accepted the dismissal." : "Reply sent to the Android app."
        }
    }
    private func setProfile() {
        guard let phone, applyProfileButton.isEnabled else { return }
        let value = ["balanced", "responsive", "battery"][max(0, min(2, profile.indexOfSelectedItem))]
        run("Saving performance profile…") { [weak self] in
            guard let self else { throw CancellationError() }
            let id = UUID()
            _ = try await self.adapter.broker.request(operation: "profile_set", payload: ["device_id": .string(phone.id), "profile": .string(value)], requestID: id)
            let result = try await self.waitForHostReceipt(id, device: phone.id, pending: "Profile accepted; waiting for the Mac owner…")
            try await self.adapter.refreshStatus()
            return result + " · New app windows only; existing frame rates are preserved."
        }
    }
    private func loadDiagnostics() {
        guard let phone, diagnosticsIssue == nil else { return }
        let token = inboxToken
        run("Reading redacted diagnostics…") { [weak self] in
            guard let self else { throw CancellationError() }
            let reply = try await self.adapter.readCurrentStatus("diagnostics", payload: ["device_id": .string(phone.id)])
            try Task.checkCancellation()
            guard self.inboxToken == token, self.selectedID == phone.id, self.phone?.trustID == phone.trustID, self.diagnosticsIssue == nil else { throw CancellationError() }
            let redacted = CompanionDiagnostics.sanitized(reply.data)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let bytes = try encoder.encode(redacted)
            guard bytes.count <= 262144 else { throw CompanionBoundaryError("diagnostics_too_large", "The diagnostic report exceeded its bound.") }
            self.health.stringValue = CompanionDiagnostics.healthSummary(redacted)
            self.diagnostics.string = "Mac received \(ISO8601DateFormatter().string(from: Date()))\n" + String(decoding: bytes, as: UTF8.self)
            return "Redacted diagnostic snapshot updated."
        }
    }
    private func exportDiagnostics() {
        let text = diagnostics.string
        let token = inboxToken
        guard !text.isEmpty else { status.stringValue = "Refresh diagnostics before exporting."; return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "DroidAlly-Companion-Diagnostics.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard inboxToken == token, !stopped else {
            status.stringValue = "The selected pairing changed. Refresh diagnostics to export a report for the current phone."
            return
        }
        run("Saving redacted diagnostics…", requiresBroker: false) {
            try await Task.detached { try text.write(to: url, atomically: true, encoding: .utf8) }.value
            return "Redacted diagnostics saved locally."
        }
    }
    private func loadDelivery() {
        guard releaseTask == nil, !stopped else { return }
        showReleaseActionStatus()
        downloadURL = nil
        downloadButton?.isEnabled = false
        copyDownloadButton?.isEnabled = false
        delivery.stringValue = "Checking GitHub for current release details…"
        let fetch = adapter.fetchRelease
        releaseTask = Task { [weak self] in
            do {
                let metadata = try await fetch()
                guard let self, !Task.isCancelled else { return }
                self.downloadURL = URL(string: metadata.downloadURL)
                self.downloadButton?.isEnabled = self.downloadURL != nil
                self.copyDownloadButton?.isEnabled = self.downloadURL != nil
                let size = ByteCountFormatter.string(fromByteCount: metadata.sizeBytes, countStyle: .file)
                self.delivery.stringValue = "DroidAlly \(metadata.version) · \(metadata.architecture) · macOS \(metadata.minimumMacOS)+\n\(size)\nSHA-256  \(metadata.sha256)\n\n\(metadata.installationInstructions)"
            } catch {
                guard let self, !Task.isCancelled else { return }
                switch error {
                case let failure as CompanionBoundaryError where failure.code == "release_metadata_unavailable":
                    self.delivery.stringValue = "GitHub did not provide current installer details. Open Official Releases to check available installers, or refresh to try again."
                case is URLError:
                    self.delivery.stringValue = "Couldn’t reach GitHub. Check your internet connection and choose Refresh Release Details."
                default:
                    self.delivery.stringValue = "The current installer details could not be verified. Open Official Releases to check available installers."
                }
            }
            self?.releaseTask = nil
            self?.updateTaskButtonEnablement()
        }
        updateTaskButtonEnablement()
    }
    func shutdown() {
        macNotificationPermission.shutdown()
        resetNotificationPolicy(clearDraft: true)
        resetSetupProbe()
        releaseTask?.cancel()
        stopped = true; action?.cancel(); refresh?.cancel(); catalogTask?.cancel(); pairingTask?.cancel(); scanner?.close(); wireless?.shutdown(); transfers.shutdown(); for task in iconTasks.values { task.cancel() }; iconQueue.removeAll(); adapter.onChange = nil
    }
}

@MainActor private final class HandoffDraftTextView: NSTextView {
    var focusFallback: ((Bool) -> NSView?)?

    override func insertTab(_ sender: Any?) { moveFocus(forward: true) }
    override func insertBacktab(_ sender: Any?) { moveFocus(forward: false) }

    private func moveFocus(forward: Bool) {
        guard let window else { return }
        if forward { window.selectNextKeyView(self) }
        else { window.selectPreviousKeyView(self) }
        if window.firstResponder === self, let control = focusFallback?(forward), control.window === window {
            window.makeFirstResponder(control)
        }
    }
}

@MainActor private final class CompanionNotificationAppTable: NSTableView {
    var toggleSelectedApp: ((Int) -> Void)?

    override func keyDown(with event: NSEvent) {
        guard event.keyCode == 49, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        guard !event.isARepeat, selectedRow >= 0 else { return }
        toggleSelectedApp?(selectedRow)
    }
}

@MainActor private final class CompanionCheckCell: NSView {
    private let change: (Bool) -> Void
    init(button: NSButton, change: @escaping (Bool) -> Void) {
        self.change = change; super.init(frame: .zero); button.target = self; button.action = #selector(changed(_:)); button.translatesAutoresizingMaskIntoConstraints = false; addSubview(button)
        NSLayoutConstraint.activate([button.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8), button.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    @objc private func changed(_ sender: NSButton) { change(sender.state == .on) }
}

@MainActor private extension NSStackView {
    func setViews(_ views: [NSView]) {
        for old in arrangedSubviews { removeArrangedSubview(old); old.removeFromSuperview() }
        orientation = .vertical; alignment = .leading; spacing = 12
        for view in views { addArrangedSubview(view); view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true }
    }
    func reconcileInboxViews(_ views: [NSView]) -> Bool {
        guard !arrangedSubviews.elementsEqual(views, by: { $0 === $1 }) else { return false }
        orientation = .vertical
        alignment = .leading
        spacing = 12
        let retained = Set(views.map(ObjectIdentifier.init))
        for old in arrangedSubviews where !retained.contains(ObjectIdentifier(old)) {
            removeArrangedSubview(old)
            old.removeFromSuperview()
        }
        for (index, view) in views.enumerated() {
            let arranged = arrangedSubviews
            if arranged.indices.contains(index), arranged[index] === view { continue }
            if arranged.contains(where: { $0 === view }) { removeArrangedSubview(view) }
            let needsWidthConstraint = view.superview !== self
            insertArrangedSubview(view, at: index)
            if needsWidthConstraint { view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true }
        }
        return true
    }
}
