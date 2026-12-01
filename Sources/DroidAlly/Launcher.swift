import AppKit
import Darwin
import DroidAllyCore
import DroidAllyStreaming

@MainActor
final class LauncherController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    lazy var toolchain = Toolchain()
    lazy var companion = CompanionDesktopAdapter(launcher: self)
    lazy var betaAccess = BetaAccessController(launcher: self)
    private var wrapperBlockedForBeta = false
    lazy var discovery = AndroidDiscovery(toolchain: toolchain)
    var devices: [AndroidDevice] = []
    var applications: [AndroidApplication] = []
    var filtered: [AndroidApplication] = []
    var sessions: [UUID: BridgeSession] = [:]
    var retiring: [UUID: BridgeSession] = [:]
    var hosts: [UUID: NativeWindowController] = [:]
    var sessionStates: [UUID: String] = [:]
    lazy var devicePicker = NSPopUpButton()
    lazy var backendPicker = NSPopUpButton()
    lazy var search = NSSearchField()
    lazy var table = LauncherAppTable()
    lazy var sessionList = NSStackView()
    lazy var status = LauncherStatusField(wrappingLabelWithString: "Looking for Android devices…")
    var launcherUI: LauncherUI?
    var settingsWindowController: DesktopSettingsWindowController?
    lazy var reconnect: NSButton = {
        let button = NSButton(checkboxWithTitle: "Reconnect interrupted sessions automatically", target: nil, action: nil)
        button.state = .on
        return button
    }()
    lazy var quickAccess = QuickAccessController(launcher: self)
    var timer: Timer?
    var refreshTask: Task<Void, Never>?
    private var wirelessReconnectTask: Task<Void, Never>?
    private struct WirelessSelection {
        let serial: String
        let id = UUID()
    }
    private var wirelessSelection: WirelessSelection?
    private var deviceSelectionGeneration = UUID()
    private struct ManualRefresh {
        let setupSerial: String?
        let catalogSerial: String?
    }
    private var pendingManualRefresh: ManualRefresh?
    var refreshing = false
    var quitting = false
    var pending: [SessionDescriptor] = []
    var restoreTask: Task<Void,Never>?
    private var sessionJournal: SessionJournalSnapshot?
    private var sessionJournalTask: Task<Void, Never>?
    private var sessionJournalNeedsSave = false
    private var sessionJournalFailure: SessionJournalFailure?
    var sessionJournalMessage: String? { sessionJournalFailure?.message(for: persistenceURL) }
    var canRetrySessionJournal: Bool { sessionJournalFailure != nil && sessionJournalTask == nil && !quitting }
    var previousSerials = Set<String>()
    var readySerials = Set<String>()
    private(set) var deviceDiscoveryIssue: String?
    private var wrapperReadinessChecks: [AndroidDevice: TimeInterval] = [:]
    var reconnectRetries: [UUID: ReconnectRetry] = [:]
    var recoveryWaitingForWake = Set<UUID>()
    var recoveryReadySerials = Set<String>()
    var automaticRecoveryTasks: [UUID: AutomaticRecoveryTask] = [:]
    private var sessionRetryTasks: [UUID: Task<Void, Never>] = [:]
    private(set) var sessionRetryErrors: [UUID: String] = [:]
    static let sessionRetryProgress = "Checking the Android connection…"
    var appsDeviceSerial: String?
    var companionAppCatalogOrigin: CompanionCatalogIdentity?
    var loadingAppsSerial: String?
    var appsLoadToken=UUID()
    var appsError:(serial:String,message:String)?
    private var observedAppAPI: (device: AndroidDevice, level: Int?)?
    var deviceSelectionTask:Task<Void,Never>?
    var deviceSelectionTasks:[UUID:Task<Void,Never>]=[:]
    private var presentedSessionSerial: String?
    var sessionErrors: [UUID: String] = [:]
    var iconData: [String: Data] = [:]
    var companionIconHashes: [String: String] = [:]
    var icons: [String: NSImage] = [:]
    var iconFailures: [String: String] = [:]
    var iconQueue: [(AndroidDevice, AndroidApplication)] = []
    var iconTasks: [String: Task<Void, Never>] = [:]
    var creatingWrapper = false
    var wrapperTask: Task<Void, Never>?
    var appLaunchTask: Task<Void, Never>?
    var appLaunchRequest: UUID?
    var appLaunchProgress: AppLaunchProgress?
    var launchedApps: [Int32: LaunchedDesktopApp] = [:]
    var appSessionTimer: Timer?
    var appSessionPollTask: Task<Void, Never>?
    var wrapperSessionTask: Task<Void, Never>?
    var wrapperSessionDirty = false
    var wrapperSessionProducer: DesktopAppSessionProducer?
    lazy var desktopAppSessionStore = DesktopAppSessionStore()
    var iconRecency: [String] = []
    var iconRecoveryMessages: [String] = []
    lazy var iconProvider = AndroidIconProvider(toolchain: toolchain)
    var savedSharedPreferences: DroidAllyPreferences?
    var sharedPreferences: DroidAllyPreferences { savedSharedPreferences ?? DroidAllyPreferences(bulkWrapperOnboardingEnabled: false) }
    var preferenceReadTask: Task<Void, Never>?
    var preferenceSaveTask: Task<Void, Never>?
    var preferenceRevision = UUID()
    var preferenceReadIssue: String?
    var preferenceSaveIssue: String?
    var preferenceSaveMessage: String?
    lazy var bulkPreference = NSButton(checkboxWithTitle:"Enable device apps in Spotlight",target:nil,action:nil)
    lazy var phoneScreenPreference = NSButton(checkboxWithTitle:"Keep phone screen off during Mac sessions",target:nil,action:nil)
    lazy var audioRoutePicker = NSPopUpButton()
    lazy var audioStatus = NSTextField(wrappingLabelWithString:"Mac audio starts when an app is running.")
    lazy var audioRetry = NSButton(title:"Retry Audio",target:nil,action:nil)
    lazy var audioUsePhone = NSButton(title:"Use Phone",target:nil,action:nil)
    lazy var audioControls: AudioControls = {
        let controls = AudioControls(toolchain: toolchain)
        controls.onChange = { [weak self] _ in self?.updateAudioPresentation() }
        return controls
    }()
    lazy var phoneDisplayControls:PhoneDisplayControls = {
        let controls=PhoneDisplayControls(toolchain:toolchain)
        controls.onMessage={ [weak self] message in
            guard let self,!self.quitting else {return}
            self.status.stringValue=message;self.onboarding.recordMaintenanceMessage(message)
            self.updatePhoneScreenPresentation()
        }
        return controls
    }()
    lazy var decorationsPreference = NSButton(checkboxWithTitle:"Show Android system decorations",target:nil,action:nil)
    lazy var onboardingButton = NSButton(title:"Add All Device Apps to Spotlight",target:nil,action:nil)
    lazy var onboardingCancel = NSButton(title:"Cancel",target:nil,action:nil)
    lazy var onboardingProgress = NSProgressIndicator()
    lazy var onboardingStatus = NSTextField(wrappingLabelWithString:"Ready to add all launchable apps from the selected device.")
    var onboardingAdmissionTask: Task<Void,Never>?
    var onboardingPending = false
    var managedNameRepair: ManagedAppNameRepair?
    lazy var managedCatalog = ManagedAppCatalog()
    lazy var availabilityMonitor = ManagedAvailabilityMonitor(toolchain:toolchain,catalog:managedCatalog)
    lazy var onboarding: DeviceOnboardingController = {
        let controller=DeviceOnboardingController(toolchain:toolchain,catalog:managedCatalog)
        controller.onProgress = { [weak self,weak controller] progress in
            guard let self else { return }
            self.onboardingProgress.maxValue=Double(max(1,progress.total)); self.onboardingProgress.doubleValue=Double(progress.completed)
            self.onboardingStatus.stringValue=String((progress.summary + (progress.active.isEmpty ? "" : " Working: " + progress.active.joined(separator:", "))).prefix(2000))
            self.onboardingStatus.toolTip=self.onboardingStatus.stringValue
            self.onboardingCancel.isEnabled=controller?.isRunning == true
            self.onboardingButton.isEnabled=self.bulkPreference.state == .on && controller?.isRunning != true
            if controller?.isRunning != true { self.pumpIcons() }
            self.updateLauncherPresentation()
        }
        return controller
    }()
    private let startup: WrapperLaunchOptions
    var isWrapper: Bool { startup.isWrapper }
    var launchPreview: NativeWindowController?
    var wrapperLaunchCancelled = false
    func launchOptions() -> [String: String] { startup.values }
    var wrapperRecoveryInstructions: String? {
        guard startup.isBundleWrapper, startup.values["package"] == nil else { return nil }
        return "Quit this Mac app and move it to another folder. Then open DroidAlly, select the Android app in Apps, and choose Create / Update Mac App."
    }
    /// Local bundle metadata only: show before recovery, ADB or app enumeration.
    @discardableResult func prepareWrapperLaunch() -> Bool {
        let options = launchOptions()
        guard isWrapper, let package = options["package"] else { return false }
        guard launchPreview == nil, !wrapperLaunchCancelled else {return true}
        CompanionLaunchTrace.record("wrapper_preview_begin")
        let app=AndroidApplication(packageName:package,name:options["name"] ?? package)
        let config=SessionConfiguration(backend:BackendKind(rawValue:options["backend"] ?? "native") ?? .native)
        let icon=Bundle.main.url(forResource:"AndroidApp",withExtension:"icns").flatMap {NSImage(contentsOf:$0)}
        let preview=NativeWindowController(deviceSerial:options["serial"] ?? "",application:app,configuration:config,icon:icon)
        preview.video.loadingMessage="Connecting to your Android device…"
        preview.onClose={ [weak self] in
            guard let self else {return}
            self.wrapperLaunchCancelled=true;self.processedArguments=true;self.launchPreview=nil
            self.scheduleWrapperTermination()
        }
        launchPreview=preview
        preview.showWindow(nil);preview.window?.makeKeyAndOrderFront(nil)
        window?.orderOut(nil)
        CompanionLaunchTrace.record("wrapper_preview_visible")
        return true
    }
    func showLaunchProblem(_ message:String, previewHint: String = "Connect the device, or open Window → DroidAlly.") {
        status.stringValue=message
        launchPreview?.video.statusMessage=message + "\n" + previewHint
    }
    var preferredSerial: String? { startup.values["serial"] }
    var selectedDevice: AndroidDevice? {
        if isWrapper, !launcherUIReady {
            if let preferredSerial { return devices.first { $0.serial == preferredSerial } }
            return devices.first
        }
        return devices.indices.contains(devicePicker.indexOfSelectedItem) ? devices[devicePicker.indexOfSelectedItem] : nil
    }
    var selectedApp: AndroidApplication? { filtered.indices.contains(table.selectedRow) ? filtered[table.selectedRow] : nil }
    var backend: BackendKind { backendPicker.indexOfSelectedItem == 0 ? .native : .scrcpy }
    var persistenceURL: URL {
        if let scope = CompanionQAScope.current { return scope.sessionsURL }
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("DroidAlly")
        return directory.appendingPathComponent(isWrapper ? "sessions-\(Bundle.main.bundleIdentifier ?? "wrapper").json" : "sessions.json")
    }
    private var launcherUIReady = false
    private static func makeLauncherWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 780), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "DroidAlly"
        window.contentMinSize = NSSize(width: 920, height: 640)
        window.titlebarSeparatorStyle = .line
        window.isReleasedWhenClosed = false
        return window
    }
    init(audioControls providedAudioControls: AudioControls? = nil, startup: WrapperLaunchOptions = .current) {
        self.startup = startup
        CompanionLaunchTrace.record("launcher_init_begin")
        super.init(window: startup.isWrapper ? nil : Self.makeLauncherWindow())
        if let providedAudioControls {
            audioControls = providedAudioControls
            audioControls.onChange = { [weak self] _ in self?.updateAudioPresentation() }
        }
        if !startup.isWrapper { prepareLauncherUIIfNeeded() }
        CompanionLaunchTrace.record("launcher_init_ready")
    }
    private func prepareLauncherUIIfNeeded() {
        guard !launcherUIReady else { return }
        launcherUIReady = true
        if window == nil { window = Self.makeLauncherWindow() }
        window?.delegate = self
        CompanionLaunchTrace.record("launcher_ui_begin")
        buildUI()
        if !devices.isEmpty {
            devicePicker.removeAllItems()
            devicePicker.addItems(withTitles: devices.map { "\($0.model) · \($0.serial)\($0.state == "device" ? "" : " (\($0.state))")" })
            if let index = DeviceSelection.index(in: devices, currentSerial: nil, preferredSerial: preferredSerial) { devicePicker.selectItem(at: index) }
            else { devicePicker.selectItem(at: -1) }
        }
        window?.center()
        queueSessionJournal()
        updateLauncherPresentation()
        refreshSharedPreferences()
        CompanionLaunchTrace.record("launcher_ui_ready")
    }
    override func showWindow(_ sender: Any?) {
        prepareLauncherUIIfNeeded()
        super.showWindow(sender)
        updateLauncherPresentation()
        companion.catalogVisibilityChanged()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    func button(_ title: String, _ action: Selector) -> NSButton { let button = NSButton(title: title, target: self, action: action); button.bezelStyle = .rounded; return button }
    func buildUI() {
        launcherUI=LauncherUI(controller:self)
        launcherUI?.build()
        status.onChange={ [weak self] in self?.updateLauncherPresentation() }
        updateSessions()
    }
    func updateLauncherPresentation() {
        guard let launcherUI else { return }
        updateSharedPreferenceControls()
        if presentedSessionSerial != selectedDevice?.serial {presentedSessionSerial=selectedDevice?.serial;updateSessions();return}
        launcherUI.refresh();updateAudioPresentation();settingsWindowController?.refresh()
    }
    func tableViewSelectionDidChange(_ notification:Notification) {updateLauncherPresentation()}
    var canLaunchSelectedApp:Bool {
        guard let device=selectedDevice else {return false}
        return !quitting && deviceDiscoveryIssue == nil && appLaunchRequest == nil && device.state == "device" && readySerials.contains(device.serial)
            && unsupportedAppAPI == nil && appsDeviceSerial == device.serial && selectedApp != nil
    }
    var unsupportedAppAPI: Int? {
        guard let selectedDevice, let level = knownAndroidAPI(for: selectedDevice),
              level < AndroidDiscovery.minimumStreamingAPI else { return nil }
        return level
    }
    func knownAndroidAPI(for device: AndroidDevice) -> Int? {
        guard hasCheckedAndroidAPI(for: device) else { return nil }
        return observedAppAPI?.level
    }
    func hasCheckedAndroidAPI(for device: AndroidDevice) -> Bool {
        observedAppAPI?.device == device
    }
    var wrapperCreationBlocker: String? {
        if let deviceDiscoveryIssue { return deviceDiscoveryIssue }
        if let api = unsupportedAppAPI { return AndroidDiscovery.streamingUpgradeGuidance(apiLevel: api) }
        if creatingWrapper { return "DroidAlly is creating or updating a Mac app." }
        if onboardingPending || onboarding.isRunning || managedNameRepair?.isRunning == true {
            return "Wait for the current Spotlight app update to finish, then try again."
        }
        if canLaunchSelectedApp { return nil }
        if appLaunchRequest != nil { return "Wait for the Android app to open, then try again." }
        return "Select an app from a connected Android device."
    }
    var canOnboardSelectedDevice:Bool {
        guard let device=selectedDevice else {return false}
        return !quitting && deviceDiscoveryIssue == nil && sharedPreferenceBlocker == nil && device.state == "device" && readySerials.contains(device.serial) && unsupportedAppAPI == nil && appsDeviceSerial == device.serial && !applications.isEmpty && sharedPreferences.bulkWrapperOnboardingEnabled && !onboardingPending && !onboarding.isRunning && managedNameRepair?.isRunning != true
    }
    func control(_ control:NSControl,textView:NSTextView,doCommandBy selector:Selector)->Bool {
        guard control === search,selector == #selector(NSResponder.insertNewline(_:)) else {return false}
        if canLaunchSelectedApp {launchAction()} else {NSSound.beep()}
        return true
    }
    @objc func focusAppSearch() {showWorkspace(.apps);window?.makeFirstResponder(search);refreshDevices(forceApps:true)}
    @objc func clearAppSearch() {search.stringValue="";filterApps();window?.makeFirstResponder(search)}
    @objc func showLauncherSettings() {
        prepareLauncherUIIfNeeded()
        if settingsWindowController == nil {settingsWindowController=DesktopSettingsWindowController(launcher:self)}
        settingsWindowController?.refresh();settingsWindowController?.showWindow(nil);settingsWindowController?.window?.makeKeyAndOrderFront(nil)
    }
    func showWorkspace(_ section:DesktopWorkspaceSection) {showWindow(nil);launcherUI?.show(section);window?.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true)}
    @objc func showDeviceSettings() {showWorkspace(.deviceSettings)}
    func windowWillClose(_ notification:Notification) {launcherUI?.hostWindowClosed()}
    func windowDidDeminiaturize(_ notification:Notification) {updateLauncherPresentation();companion.catalogVisibilityChanged()}
    func numberOfRows(in tableView: NSTableView) -> Int { filtered.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard filtered.indices.contains(row) else {return nil}
        let app=filtered[row]
        if tableColumn?.identifier.rawValue == "name" {
            let identifier=NSUserInterfaceItemIdentifier("launcher.app-cell")
            let cell=(tableView.makeView(withIdentifier:identifier,owner:nil) as? LauncherAppCell) ?? LauncherAppCell()
            cell.identifier=identifier
            let key=selectedDevice.map {iconKey($0,app)}
            if let key,icons[key] != nil {touchIcon(key)}
            cell.configure(name:app.name,icon:key.flatMap {icons[$0]},hint:key.flatMap {iconFailures[$0]})
            if let device=selectedDevice {requestIcon(device,app)}
            return cell
        }
        let identifier=NSUserInterfaceItemIdentifier("launcher.package-cell")
        let cell=(tableView.makeView(withIdentifier:identifier,owner:nil) as? LauncherPackageCell) ?? LauncherPackageCell()
        cell.identifier=identifier;cell.label.stringValue=app.packageName;cell.toolTip=app.packageName
        return cell
    }
    func iconKey(_ device: AndroidDevice, _ app: AndroidApplication) -> String { device.serial + ":" + app.packageName }
    func requestIcon(_ device: AndroidDevice, _ app: AndroidApplication) {
        let key = iconKey(device, app)
        guard icons[key] == nil, iconTasks[key] == nil, iconFailures[key] == nil, !iconQueue.contains(where: { iconKey($0.0, $0.1) == key }), iconQueue.count < 64, !quitting, !onboardingPending, !onboarding.isRunning else { return }
        iconQueue.append((device, app)); pumpIcons()
    }
    func pumpIcons() {
        while iconTasks.count < 2, !iconQueue.isEmpty, !quitting, !onboardingPending, !onboarding.isRunning {
            let (device, app) = iconQueue.removeFirst(), key = iconKey(device, app)
            iconTasks[key] = Task { [weak self] in
                guard let self else { return }
                defer {
                    self.iconTasks.removeValue(forKey: key); self.pumpIcons()
                    if !self.quitting, self.selectedDevice?.serial == device.serial, let row = self.filtered.firstIndex(where: { $0.packageName == app.packageName }) { self.table.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0));self.updateLauncherPresentation() }
                }
                do {
                    let hash = self.companionIconHashes[key]
                    let data: Data
                    if let hash, let phone = self.companion.device(for: device.serial), phone.connected {
                        data = try await self.companion.broker.icon(deviceID: phone.id, hash: hash)
                    } else { data = try await self.iconProvider.icon(device: device, application: app) }
                    guard self.companionIconHashes[key] == hash else { return }
                    guard !self.quitting, !Task.isCancelled, let image = NSImage(data: data) else { return }
                    self.iconData[key] = data; self.icons[key] = image; self.touchIcon(key)
                } catch { if !Task.isCancelled { self.iconFailures[key] = error.localizedDescription; self.touchIcon(key) } }

            }
        }
    }
    func touchIcon(_ key: String) {
        iconRecency.removeAll { $0 == key }; iconRecency.append(key)
        while iconRecency.count > 128 { let old = iconRecency.removeFirst(); icons.removeValue(forKey: old); iconData.removeValue(forKey: old); iconFailures.removeValue(forKey: old) }
    }
    func discardStaleIconRequests() {
        let prefix = (selectedDevice?.serial ?? "") + ":"
        iconQueue.removeAll { iconKey($0.0, $0.1).hasPrefix(prefix) == false }
        for (key, task) in iconTasks where !key.hasPrefix(prefix) { task.cancel() }
    }
    func controlTextDidChange(_ obj: Notification) { filterApps() }
    func filterApps() {
        let previousPackage=selectedApp?.packageName
        let query = search.stringValue.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        let favorites=companion.windowController?.favoriteAppPackages ?? []
        filtered = applications.filter { query.isEmpty || $0.name.lowercased().contains(query) || $0.packageName.lowercased().contains(query) }.sorted { a,b in
            let af=favorites.contains(a.packageName),bf=favorites.contains(b.packageName)
            if af != bf {return af}
            let order=a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.packageName < b.packageName : order == .orderedAscending
        }
        table.reloadData()
        if !filtered.isEmpty {table.selectRowIndexes(IndexSet(integer:filtered.firstIndex(where:{$0.packageName==previousPackage}) ?? 0),byExtendingSelection:false)}
        else {table.deselectAll(nil)}
        updateLauncherPresentation()
    }
    @objc func refreshAction() {
        guard !quitting else { return }
        iconFailures.removeAll()
        let catalogSerial = launcherUI?.currentSection == .apps ? selectedDevice?.serial : nil
        let request = ManualRefresh(setupSerial: companion.windowController?.setupRefreshSerial, catalogSerial: catalogSerial)
        if refreshing {
            pendingManualRefresh = request
        } else {
            refreshDevices(forceApps: true, manual: request)
        }
    }
    func beginPolling() {
        guard !quitting else { return }
        startAppSessionMonitoring()
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in Task { @MainActor in self?.pollPhoneDisplayControls();self?.pollAudioControls();self?.refreshDevices() } }
        refreshDevices(forceApps: true)
    }
    func refreshDevices(forceApps: Bool = false) {
        refreshDevices(forceApps: forceApps, manual: nil)
    }
    private func refreshDevices(forceApps: Bool, manual: ManualRefresh?) {
        guard !refreshing, !quitting else { return }; refreshing = true
        let wirelessRequest = wirelessSelection
        if CompanionQAScope.current == nil { scheduleManagedNameRepair() }
        refreshSharedPreferences()
        refreshTask = Task {
            defer {
                refreshing = false
                refreshTask = nil
                let followUp = pendingManualRefresh
                pendingManualRefresh = nil
                // A scan that began before a Wi-Fi connection cannot resolve that request.
                let newWirelessRequest = wirelessSelection.map { $0.id != wirelessRequest?.id } ?? false
                if !quitting, !Task.isCancelled, followUp != nil || newWirelessRequest {
                    refreshDevices(forceApps: followUp != nil, manual: followUp)
                }
                updateLauncherPresentation()
            }
            do {
                let recovered = isWrapper || CompanionQAScope.current != nil ? [] : await AndroidIconProvider.recoverAbandonedRequests(toolchain: toolchain)
                if !recovered.isEmpty { iconRecoveryMessages = recovered }
                guard !quitting, !Task.isCancelled else { return }
                let discovered = try await discovery.devices()
                let found = CompanionQAScope.current?.filterDevices(discovered) ?? discovered
                guard !quitting, !Task.isCancelled else { return }
                pollSavedWirelessPhones(found)
                let connected = Set(found.filter { $0.state == "device" }.map(\.serial))
                updateRecoveryReadiness(recoveryReadySerials.intersection(connected))
                if launcherUIReady, onboarding.isRunning, let captured=onboarding.capturedSerial, !connected.contains(captured) { onboarding.cancel() }
                for session in Array(sessions.values) where !connected.contains(session.descriptor.device.serial) {
                    let id = session.descriptor.id
                    if sessionStates[id] != "disconnected", session.state == .running || session.state == .starting {
                        enqueueRecovery(session, reason: .transportInterrupted)
                        session.stop(reason: "device_unavailable", releasingInput: false)
                    }
                }
                let selected = selectedDevice
                let changed = found != devices
                let previousReadiness = readySerials
                if changed {
                    let previousDevices = Set(devices)
                    let uninterrupted = Set(found.filter { $0.state == "device" && previousDevices.contains($0) }.map(\.serial))
                    readySerials.formIntersection(uninterrupted)
                }
                let requested = wirelessSelection?.id == wirelessRequest?.id ? wirelessRequest?.serial : nil
                if requested != nil { wirelessSelection = nil }
                devices = found
                if launcherUIReady && (changed || devicePicker.numberOfItems == 0 || requested != nil) {
                    devicePicker.removeAllItems()
                    devicePicker.addItems(withTitles: devices.map { "\($0.model) · \($0.serial)\($0.state == "device" ? "" : " (\($0.state))")" })
                    if let requested, let index = devices.firstIndex(where: { $0.serial == requested && $0.state == "device" }) { devicePicker.selectItem(at: index) }
                    else if let index = DeviceSelection.index(in: devices, currentSerial: selected?.serial, preferredSerial: preferredSerial) { devicePicker.selectItem(at: index) }
                    else { devicePicker.selectItem(at: -1) }
                    if selectedDevice != selected { invalidateAppCatalog() }
                }
                discardStaleIconRequests()
                let probedSelection = selectedDevice
                let selectionGeneration = deviceSelectionGeneration
                let disconnectedSerials = Set(sessions.values.filter { sessionStates[$0.descriptor.id] == "disconnected" }.map { $0.descriptor.device.serial })
                var probeSerials = disconnectedSerials
                if let serial = probedSelection?.serial { probeSerials.insert(serial) }
                if let preferredSerial { probeSerials.insert(preferredSerial) }
                if quickAccess.enabled, let serial = quickAccess.serial { probeSerials.insert(serial) }
                var ready = Set<String>()
                var checks: [AndroidDevice: TimeInterval] = [:]
                var reused = Set<String>()
                let wrapper = isWrapper
                for device in found where probeSerials.contains(device.serial) && device.state == "device" {
                    // Keep discovery and recovery on every poll. A healthy hidden
                    // wrapper can reuse its last boot/package probe for up to 30 s.
                    if wrapper, processedArguments, !forceApps, window?.isVisible != true,
                       selected == probedSelection, readySerials.contains(device.serial),
                       !disconnectedSerials.contains(device.serial), let checkedAt = wrapperReadinessChecks[device],
                       ProcessInfo.processInfo.systemUptime - checkedAt < 30,
                       sessions.values.contains(where: { $0.descriptor.device.serial == device.serial && $0.state == .running && sessionStates[$0.descriptor.id] == "running" }) {
                        ready.insert(device.serial)
                        reused.insert(device.serial)
                        checks[device] = checkedAt
                    } else if await DeviceReadiness.isReady(device: device, toolchain: toolchain) {
                        ready.insert(device.serial)
                        if wrapper { checks[device] = ProcessInfo.processInfo.systemUptime }
                    }
                }
                guard !quitting, !Task.isCancelled else { return }
                var recoveryReady = ready.subtracting(reused)
                if selectionGeneration != deviceSelectionGeneration, let current = selectedDevice {
                    // The new selection owns its readiness and may already have an Apps catalog.
                    recoveryReady.remove(current.serial)
                    checks.removeValue(forKey: current)
                    if readySerials.contains(current.serial) { ready.insert(current.serial) }
                    else { ready.remove(current.serial) }
                }
                wrapperReadinessChecks = checks
                let readinessChanged = previousReadiness != ready || readySerials != ready
                readySerials = ready
                let discoveryRecovered = deviceDiscoveryIssue != nil
                deviceDiscoveryIssue = nil
                let compatibilityChanged: Bool
                if let observedAppAPI, !found.contains(observedAppAPI.device) || !ready.contains(observedAppAPI.device.serial) {
                    self.observedAppAPI = nil
                    compatibilityChanged = true
                } else {
                    compatibilityChanged = false
                }
                if readinessChanged || compatibilityChanged || discoveryRecovered {
                    companion.windowController?.refreshSetupCompatibility()
                }
                if discoveryRecovered { status.stringValue = "Finished checking Android devices." }
                if !Task.isCancelled, !quitting, let serial = manual?.setupSerial,
                   selectedDevice?.serial == serial, ready.contains(serial) {
                    companion.windowController?.refreshSetupInstallState(for: serial)
                }
                quickAccess.observe(devices: found, ready: ready)
                companion.catalogVisibilityChanged()
                pollAudioControls()
                // Recover before catalog/icon work. Transport callbacks enqueue
                // intent even when a short USB outage was invisible to polling.
                // If recovery arrives during another device's probe, wait for
                // a fresh readiness check for any transport reused above.
                recoverInterruptedSessions(ready: recoveryReady)
                guard !quitting, !Task.isCancelled else { return }
                // A wrapper already knows its package/name/icon. Never wait for the
                // full catalog (or fetch every app icon) to launch that identity.
                if selectionGeneration == deviceSelectionGeneration, probedSelection == selectedDevice,
                   (!isWrapper || window?.isVisible == true),
                   forceApps || changed || discoveryRecovered || (appsDeviceSerial != selectedDevice?.serial && unsupportedAppAPI == nil)
                    || selectedDevice.map({ !ready.contains($0.serial) }) == true {
                    await loadApps(readinessChecked: true, forceCompatibilityCheck: forceApps, manualCatalogSerial: manual?.catalogSerial)
                }
                // The pending launch reports recovery for its exact saved device.
                if processedArguments || launchOptions()["package"] == nil {
                    if devices.isEmpty { showLaunchProblem("No Android device found. Check USB debugging, authorization, or start an emulator.") }
                    else if selectedDevice == nil, let preferredSerial { showLaunchProblem("Waiting for requested Android device \(preferredSerial).") }
                }
                previousSerials = connected; updateSessions();pollPhoneDisplayControls();pollAudioControls()
                await launchArgumentsIfNeeded()
            } catch {
                guard !quitting, !Task.isCancelled else { return }
                updateRecoveryReadiness([])
                wrapperReadinessChecks.removeAll()
                // A failed discovery command does not establish that an active transport disconnected.
                let guidance: String
                let detail: String
                let previewHint: String
                if case .adbServerProtocolMismatch? = error as? BridgeError {
                    guidance = error.localizedDescription
                    detail = guidance
                    previewHint = "Open Window → DroidAlly to review the connection."
                } else {
                    guidance = "Reconnect your Android device or start your emulator, then choose Refresh Devices."
                    detail = "\(guidance)\n\(error.localizedDescription)"
                    previewHint = "Connect the device, or open Window → DroidAlly."
                }
                if deviceDiscoveryIssue != guidance {
                    deviceDiscoveryIssue = guidance
                    companion.windowController?.refreshSetupCompatibility()
                    companion.catalogVisibilityChanged()
                }
                showLaunchProblem("Couldn’t check Android devices. \(detail)", previewHint: previewHint)
            }
        }
    }

    func wirelessDidConnect(_ serial: String) {
        guard !quitting, !isWrapper else { return }
        wirelessSelection = WirelessSelection(serial: serial)
        refreshDevices()
    }

    private func pollSavedWirelessPhones(_ found: [AndroidDevice]) {
        // Only the main app browses. Generated Android wrappers never initiate
        // ambient discovery or present a Local Network permission prompt.
        guard !isWrapper, !quitting, wirelessReconnectTask == nil else { return }
        wirelessReconnectTask = Task { [weak self, toolchain] in
            let result = await CompanionWirelessReconnect.shared.reconnectIfDue(adb: toolchain.adb, devices: found)
            guard let self else { return }
            self.wirelessReconnectTask = nil
            if result != nil, !Task.isCancelled, !self.quitting { self.refreshDevices() }
        }
    }
    @objc func deviceChanged() {
        wirelessSelection = nil
        invalidateAppCatalog()
        pollPhoneDisplayControls();pollAudioControls();discardStaleIconRequests()
        let id=UUID()
        let task=Task { [weak self] in
            guard let self else {return}
            defer {self.deviceSelectionTasks.removeValue(forKey:id)}
            guard !Task.isCancelled,!self.quitting else {return}
            await self.loadApps()
        }
        deviceSelectionTask=task;deviceSelectionTasks[id]=task
    }
    private func invalidateAppCatalog() {
        deviceSelectionGeneration = UUID()
        deviceSelectionTask?.cancel()
        clearCompanionAppCatalog()
        appsDeviceSerial = nil
        appsLoadToken = UUID()
        loadingAppsSerial = nil
        appsError = nil
        applications = []
        filterApps()
        companion.catalogVisibilityChanged()
    }
    func loadApps(readinessChecked: Bool = false, forceCompatibilityCheck: Bool = false, manualCatalogSerial: String? = nil) async {
        guard !quitting, !Task.isCancelled, deviceDiscoveryIssue == nil else { return }
        guard let device = selectedDevice, device.state == "device" else {
            clearCompanionAppCatalog()
            applications = []; appsDeviceSerial = nil; filterApps()
            return
        }
        guard loadingAppsSerial != device.serial else {
            _ = refreshCompanionCatalogIfRequested(manualCatalogSerial, device: device)
            return
        }
        let token=UUID();appsLoadToken=token;loadingAppsSerial=device.serial;appsError=nil;updateLauncherPresentation()
        defer {if appsLoadToken==token {loadingAppsSerial=nil;updateLauncherPresentation()}}
        let ready=readinessChecked ? readySerials.contains(device.serial) : await DeviceReadiness.isReady(device:device,toolchain:toolchain)
        guard selectedDevice == device, appsLoadToken == token, deviceDiscoveryIssue == nil, !quitting, !Task.isCancelled else { return }
        if ready {readySerials.insert(device.serial)} else {readySerials.remove(device.serial)}
        guard ready else {
            clearCompanionAppCatalog()
            applications = []; appsDeviceSerial = nil; filterApps()
            status.stringValue = "Waiting for Android to finish booting on \(device.model)…"
            return
        }
        if forceCompatibilityCheck || !hasCheckedAndroidAPI(for: device) {
            let level = try? await discovery.apiLevel(device: device)
            guard selectedDevice == device, appsLoadToken == token, deviceDiscoveryIssue == nil, !quitting, !Task.isCancelled else { return }
            observedAppAPI = (device, level ?? knownAndroidAPI(for: device))
            updatePhoneScreenPresentation()
            companion.windowController?.refreshSetupCompatibility()
        }
        if let api = unsupportedAppAPI {
            clearCompanionAppCatalog()
            companion.catalogVisibilityChanged()
            applications = []; appsDeviceSerial = nil; filterApps()
            status.stringValue = AndroidDiscovery.streamingUpgradeGuidance(apiLevel: api)
            return
        }
        if !refreshCompanionCatalogIfRequested(manualCatalogSerial, device: device) {
            companion.catalogVisibilityChanged()
        }
        guard !usesCompanionAppCatalog(for: device.serial) else { return }
        status.stringValue="Reading apps from \(device.model)…"
        do {
            let found=try await discovery.applications(device:device)
            guard selectedDevice == device, appsLoadToken == token, deviceDiscoveryIssue == nil,
                  !quitting, !Task.isCancelled, !usesCompanionAppCatalog(for: device.serial) else { return }
            clearCompanionAppCatalog()
            applications=found;appsDeviceSerial=device.serial;filterApps()
            status.stringValue="\(applications.count) apps ready. Double-click an app to open it."
        } catch {
            guard selectedDevice == device, appsLoadToken == token, deviceDiscoveryIssue == nil,
                  !quitting, !Task.isCancelled, !usesCompanionAppCatalog(for: device.serial) else { return }
            clearCompanionAppCatalog()
            appsError=(device.serial,error.localizedDescription);applications=[];appsDeviceSerial=nil;filterApps();status.stringValue=error.localizedDescription
        }
    }
    private func refreshCompanionCatalogIfRequested(_ serial: String?, device: AndroidDevice) -> Bool {
        guard serial == device.serial, readySerials.contains(device.serial), hasCheckedAndroidAPI(for: device),
              unsupportedAppAPI == nil, launcherUI?.currentSection == .apps,
              window?.isVisible == true, window?.isMiniaturized != true,
              let origin = companion.catalogIdentity(for: device.serial) else { return false }
        companion.refreshCatalog(deviceID: origin.deviceID)
        return true
    }
    @objc func launchAction() {
        guard canLaunchSelectedApp,let device=selectedDevice,let app=selectedApp else {status.stringValue=deviceDiscoveryIssue ?? "Select an app from a connected, ready device first.";return}
        openApp(device: device, app: app, backend: backend)
    }
    @discardableResult
    func launch(device: AndroidDevice, app: AndroidApplication, configuration: SessionConfiguration, readinessChecked: Bool = false,replacing:UUID? = nil,restoring:UUID? = nil,replacementReason:String = "session_replacement", recoveryBudget: ReconnectRetry? = nil, admissionCheck: (() throws -> Void)? = nil) async -> BridgeSession? {
        guard !quitting,!Task.isCancelled,!wrapperLaunchCancelled else { return nil }
        let predecessor=replacing.flatMap {sessions[$0]}
        if replacing != nil && predecessor == nil {return nil}
        if let restoring, !pending.contains(where:{$0.id==restoring}) {return nil}
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(terminateWrapperIfIdle), object: nil)
        if !readinessChecked, !(await DeviceReadiness.isReady(device: device, toolchain: toolchain)) { status.stringValue = "Android is still booting. The app can launch when package services are ready."; return nil }
        guard !quitting,!Task.isCancelled else { return nil }
        if Bundle.main.bundleIdentifier?.hasPrefix("com.sloopworks.droidally.managed.") == true {
            let bundleURL=Bundle.main.bundleURL, catalog=managedCatalog
            let allowed = await Task.detached { ((try? DroidAllyPreferences.load().bulkWrapperOnboardingEnabled) == true) && ((try? catalog.isLaunchAllowed(bundleURL:bundleURL,serial:device.serial,packageName:app.packageName)) == true) }.value
            guard allowed, !quitting,!Task.isCancelled else { status.stringValue="This managed app is disabled or its owning device is unavailable. Enable device apps in Spotlight and reconnect that device."; return nil }
        }
        if let predecessor {
            guard await admitBetaLaunch(showPanel: false) else { return nil }
            do { try admissionCheck?() }
            catch { status.stringValue = error.localizedDescription; return nil }
            await predecessor.stopAndWait()
            guard !quitting, !Task.isCancelled, let replacing, sessions[replacing] === predecessor else { return nil }
        }
        guard await admitBetaLaunch(showPanel: isWrapper && replacing == nil && restoring == nil && admissionCheck == nil),
              !quitting, !Task.isCancelled, !wrapperLaunchCancelled else { return nil }
        // Admission is complete. Recheck ownership after every suspension before
        // replacing intent. Insert the successor first so persistence and idle
        // termination can never observe a destructive intermediate empty state.
        if let replacing, sessions[replacing] !== predecessor {return nil}
        if let restoring, !pending.contains(where:{$0.id==restoring}) {return nil}
        // A phone command may have expired while readiness/catalog admission
        // awaited. Check at the transition from pending to an owned session.
        // Once admitted, the session keeps its existing lifecycle/cleanup owner.
        do { try admissionCheck?() }
        catch { status.stringValue = error.localizedDescription; return nil }
        var initialConfiguration=configuration
        initialConfiguration=companion.configuration(initialConfiguration,serial:device.serial)
        if let preview=launchPreview {
            let size=preview.video.bounds.size
            let scale=min(1.5,1600 / max(size.width,size.height))
            initialConfiguration.width=max(240,Int(size.width*scale)/8*8)
            initialConfiguration.height=max(240,Int(size.height*scale)/8*8)
        }
        let descriptor = SessionDescriptor(device: device, application: app, configuration: initialConfiguration)
        let session = BridgeSession(descriptor: descriptor, toolchain: toolchain)
        sessions[descriptor.id] = session; sessionStates[descriptor.id] = "starting"
        reconnectRetries[descriptor.id] = recoveryBudget
        if let restoring {pending.removeAll {$0.id==restoring}}
        // Transfer an existing native window only after admission. Closing that
        // window at any earlier suspension still cancels the original intent.
        let retainedHost: NativeWindowController?
        if let replacing, configuration.backend == .native, predecessor?.descriptor.configuration.backend == .native {
            retainedHost = hosts.removeValue(forKey: replacing)
        } else { retainedHost = nil }
        if let replacing {close(replacing,reason:replacementReason)}
        if configuration.backend == .native || isWrapper {
            let host: NativeWindowController
            let reusingPreview=launchPreview != nil || retainedHost != nil
            if let retainedHost { host=retainedHost;host.attach(session) }
            else if let preview=launchPreview { host=preview;launchPreview=nil;host.attach(session) }
            else { host=NativeWindowController(session: session);host.video.applicationIcon=icons[iconKey(device,app)] }
            host.onFirstPresentation = {
                DesktopUsage.shared.meter?.recordNativeSession()
                DesktopUsage.shared.updateForeground()
            }
            DesktopUsage.shared.updateForeground()
            host.video.loadingMessage="Opening \(app.name)…"
            if configuration.backend == .scrcpy, let window=host.window {
                // SDL uses desktop top-left coordinates and point-sized windows.
                session.externalWindowFrame=CGRect(x:window.frame.minX,y:(NSScreen.screens.first?.frame.maxY ?? window.frame.maxY)-window.contentRect(forFrameRect:window.frame).maxY,width:host.video.bounds.width,height:host.video.bounds.height)
            }
            session.onExternalWindowFrame = { [weak host] frame in host?.rememberExternalFrame(frame) }
            host.onClose = { [weak self] in self?.close(descriptor.id, reason: "window_close") }
            host.video.onRetry = { [weak self] in self?.retry(descriptor.id) }
            hosts[descriptor.id] = host
            if !reusingPreview,host.window?.isMiniaturized != true {host.showWindow(nil);host.window?.makeKeyAndOrderFront(nil)}
            session.recordClientEvent("loading_window_presented",details:["window_number":String(host.window?.windowNumber ?? -1),"width":String(Int(host.video.bounds.width)),"height":String(Int(host.video.bounds.height)),"launcher_visible":String(window?.isVisible ?? false)])
        } else {
            session.onStartupProgress = { [weak self, weak session] _ in
                guard let self, let session, self.sessions[descriptor.id] === session,
                      self.sessionStates[descriptor.id] == "starting" else { return }
                self.updateSessionCards()
            }
        }
        session.onState = { [weak self, weak session] state, message in
            guard let self, let session, self.sessions[descriptor.id] === session else { return }
            DesktopUsage.shared.updateForeground()
            if self.sessionStates[descriptor.id] == "disconnected" { return }
            if state == .stopped, session.externalWindowClosedNormally, !self.quitting {
                self.close(descriptor.id, reason: "external_window_close")
                self.status.stringValue = "\(app.name) closed."
                return
            }
            let newSession = state == .running && self.sessionStates[descriptor.id] == "starting" && recoveryBudget == nil
            self.sessionStates[descriptor.id] = state.rawValue
            self.pollAudioControls(newSessionSerial: newSession ? device.serial : nil)
            if state == .failed { self.presentFailure(session, message: message) }
            else { self.hosts[descriptor.id]?.video.statusMessage = nil; self.hosts[descriptor.id]?.video.canRetry = false }
            if let message, state != .failed && state != .stopped { self.status.stringValue = message }
            if state == .running {
                self.sessionErrors.removeValue(forKey: descriptor.id)
                self.reconnectRetries[descriptor.id]?.running(at: Date())
                if let retry = self.reconnectRetries[descriptor.id] {
                    session.recordClientEvent("recovery_succeeded", details: ["attempt": String(retry.failures)])
                }
                self.pollPhoneDisplayControls()
            }
            if state == .running && self.isWrapper {
                if descriptor.configuration.backend == .scrcpy {
                    self.hosts[descriptor.id]?.prepareExternalHandoff()
                    self.window?.orderOut(nil)
                    NSApp.setActivationPolicy(.accessory)
                }
                else { self.presentNativeWrapper(session, reason: "first_frame") }
            }
            self.updateSessions()
        }
        updateSessions(); save()
        do {
            try await session.start()
            if sessions[descriptor.id] === session, session.state == .running, sessionStates[descriptor.id] == "running" {
                status.stringValue = "\(app.name) is running with \(configuration.backend == .native ? "native AppKit" : "scrcpy")."
            }
        }
        catch { if sessions[descriptor.id] != nil, sessionStates[descriptor.id] != "disconnected" { sessionStates[descriptor.id] = "failed"; if session.state != .failed || sessionErrors[descriptor.id] == nil { presentFailure(session, message: error.localizedDescription) }; updateSessions() } }
        return session
    }
    private func admitBetaLaunch(showPanel: Bool) async -> Bool {
        guard BetaAccessPackagedPolicy.requiresActivation else { return true }
        do {
            try await betaAccess.requireAccess(showPanel: showPanel)
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard !quitting, !Task.isCancelled, !wrapperLaunchCancelled else { return false }
            wrapperBlockedForBeta = isWrapper
            showLaunchProblem(error.localizedDescription, previewHint: "Open Beta Access in DroidAlly to continue.")
            return false
        }
    }
    func betaAccessRestored() {
        guard wrapperBlockedForBeta, !quitting, !wrapperLaunchCancelled else { return }
        wrapperBlockedForBeta = false
        processedArguments = false
        launchPreview?.video.statusMessage = nil
        refreshDevices()
    }
    func drainBetaSessions(message: String) {
        let owned = Array(sessions.values)
        for session in owned {
            let descriptor = session.descriptor
            if !pending.contains(where: { $0.id == descriptor.id }) { pending.append(descriptor) }
            close(descriptor.id, reason: "beta_access_ended")
        }
        status.stringValue = message
    }

    func presentNativeWrapper(_ session: BridgeSession, reason: String) {
        guard isWrapper, session.descriptor.configuration.backend == .native, let native = hosts[session.descriptor.id]?.window else { return }
        // A first frame only updates the already-present window. It must not
        // undo a minimize/hide or steal focus after the user switches apps.
        if reason != "first_frame" {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            native.deminiaturize(nil); native.makeKeyAndOrderFront(nil); native.orderFrontRegardless()
        }
        session.recordClientEvent("native_window_presented", details: ["window_number":String(native.windowNumber), "reason": reason, "visible": String(native.isVisible), "key": String(native.isKeyWindow), "minimized": String(native.isMiniaturized), "app_active": String(NSApp.isActive), "pid": String(getpid()), "bundle_id": Bundle.main.bundleIdentifier ?? "unknown"])
    }
    func hideLauncherIfUsable(_ session: BridgeSession?) {
        guard isWrapper, let session, session.state == .running else { return }
        if session.descriptor.configuration.backend == .native {
            guard hosts[session.descriptor.id]?.window?.isVisible == true else { return }
        }
        window?.orderOut(nil)
        session.recordClientEvent("launcher_hidden", details: ["native_window_visible": String(hosts[session.descriptor.id]?.window?.isVisible ?? false)])
    }
    func reopen() {
        if let preview=launchPreview {
            preview.window?.deminiaturize(nil);preview.window?.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true)
            if !argumentLaunchInFlight,!wrapperLaunchCancelled,!quitting {processedArguments=false;refreshDevices()}
            return
        }
        if let session=sessions.values.first(where: {$0.state == .starting}),let host=hosts[session.descriptor.id] {
            host.window?.deminiaturize(nil);host.window?.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true)
            return
        }
        if let session = sessions.values.first(where: { $0.appMovedToDisplay != nil }) {
            focusSession(session.descriptor.id)
            return
        }
        if let session=sessions.values.first(where: {$0.descriptor.configuration.backend == .scrcpy && $0.state == .running}),let pid=session.externalApplicationPID {
            NSRunningApplication(processIdentifier:pid)?.activate(options:.activateAllWindows)
            return
        }
        if let session = sessions.values.first(where: { $0.descriptor.configuration.backend == .native && $0.state != .stopping }), hosts[session.descriptor.id]?.window != nil {
            presentNativeWrapper(session, reason: "application_reopen")
            if !isWrapper { hosts[session.descriptor.id]?.window?.deminiaturize(nil); hosts[session.descriptor.id]?.window?.makeKeyAndOrderFront(nil) }
        } else {
            NSApp.setActivationPolicy(.regular); showWindow(nil); window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
            if Bundle.main.bundleIdentifier?.hasPrefix("com.sloopworks.droidally.managed.") == true, sessions.isEmpty, !argumentLaunchInFlight, !quitting {
                // A denied Spotlight click retains diagnostics. A later explicit
                // reopen retries the original immutable launch identity only.
                processedArguments=false
                refreshDevices(forceApps:true)
            }
        }
    }
    func presentFailure(_ session: BridgeSession, message: String?) {
        let id = session.descriptor.id
        guard !quitting, !sessionRetryInProgress(id) else { return }
        if let display = session.appMovedToDisplay {
            guard !quitting else { return }
            let reason = display == 0 ? "This app is now on your phone." : "Android moved this app to another display."
            sessionErrors[id] = reason
            reconnectRetries.removeValue(forKey: id)
            recoveryWaitingForWake.remove(id)
            let host = hosts[id] ?? NativeWindowController(session: session)
            hosts[id] = host
            host.video.canRevealVideo = false
            host.video.statusMessage = reason
            host.video.frameImage = nil
            host.video.setRetryTitle("Move to Mac")
            host.video.canRetry = canRetrySession(session)
            host.video.onRetry = { [weak self] in self?.retry(id) }
            // The fallback Player window closed with its owned stream. Reuse
            // the wrapper's local window for the action without stealing focus.
            if session.descriptor.configuration.backend == .scrcpy {
                if isWrapper { NSApp.setActivationPolicy(.regular) }
                host.onClose = { [weak self] in self?.close(id, reason: "window_close") }
                host.window?.delegate = host
                if host.window?.isMiniaturized != true { host.window?.orderFront(nil) }
            }
            status.stringValue = "\(session.descriptor.application.name): \(reason)"
            session.recordClientEvent("app_move_presented", details: ["window_number": String(host.window?.windowNumber ?? -1)])
            return
        }
        let reason = message ?? "The Android stream ended without an error message."
        sessionErrors[id] = reason
        if session.state == .failed, let recovery = session.recoveryReason {
            enqueueRecovery(session, reason: recovery)
        } else {
            if session.state == .failed { reconnectRetries.removeValue(forKey: id); recoveryWaitingForWake.remove(id) }
            hosts[id]?.video.statusMessage = String(reason.prefix(240)) + "\nChoose Retry, or choose Show Logs in DroidAlly’s Sessions view."
            hosts[id]?.video.canRetry = canRetrySession(session)
            status.stringValue = "\(session.descriptor.application.name): \(reason.prefix(350)) Choose Show Logs for details."
        }
        if isWrapper { NSApp.setActivationPolicy(.regular); showWindow(nil); window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    }
    func revealSessionLogs(for session: BridgeSession) {
        let candidates = [session.logURL, session.eventLogURL]
        Task { [weak self, weak session] in
            let files = await Task.detached(priority: .userInitiated) {
                candidates.filter { url in
                    guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
                    return info.isRegularFile == true && info.isSymbolicLink != true
                }
            }.value
            guard let self, let session, !self.quitting, self.sessions[session.descriptor.id] === session else { return }
            guard !files.isEmpty else {
                self.status.stringValue = session.state == .starting
                    ? "This session hasn’t written a log yet. Try Show Logs again after the app starts."
                    : "DroidAlly couldn’t find a log for this session. If the problem persists, choose Help → Diagnostics."
                return
            }
            NSWorkspace.shared.activateFileViewerSelecting(files)
        }
    }
    func sessionRetryInProgress(_ id: UUID) -> Bool { sessionRetryTasks[id] != nil }

    func canRetrySession(_ session: BridgeSession) -> Bool {
        let id = session.descriptor.id
        return !quitting && sessions[id] === session && !sessionRetryInProgress(id)
            && (session.state == .failed || session.state == .stopped || session.appMovedToDisplay != nil || sessionStates[id] == "disconnected")
    }

    func retry(_ id: UUID, backend: BackendKind? = nil) {
        guard let previous = sessions[id], canRetrySession(previous) else { return }
        cancelAutomaticRecovery(id)
        let action = previous.appMovedToDisplay == nil ? "Retry" : "Move to Mac"
        sessionRetryErrors.removeValue(forKey: id)
        sessionRetryTasks[id] = Task { [weak self] in
            guard let self else { return }
            defer {
                self.sessionRetryTasks.removeValue(forKey: id)
                if self.sessions[id] === previous && !self.quitting {
                    self.hosts[id]?.video.canRetry = self.canRetrySession(previous)
                    self.updateSessionCards()
                }
            }
            let descriptor = previous.descriptor
            let ready = await DeviceReadiness.isReady(device: descriptor.device, toolchain: self.toolchain)
            guard self.sessions[id] === previous, !self.quitting, !Task.isCancelled else { return }
            guard ready else {
                let guidance = "Android is unavailable or still starting. Reconnect and unlock your device, then choose \(action)."
                self.sessionRetryErrors[id] = guidance
                self.hosts[id]?.video.statusMessage = guidance
                self.status.stringValue = guidance
                return
            }
            var configuration = descriptor.configuration
            if let backend { configuration.backend = backend }
            let successor = await self.launch(device: descriptor.device, app: descriptor.application, configuration: configuration, readinessChecked: true, replacing: id, replacementReason: "retry_replacement")
            if successor == nil, self.sessions[id] === previous, !self.quitting, !Task.isCancelled {
                let guidance = "DroidAlly couldn’t reopen the Android app. Choose \(action), or choose Show Logs in DroidAlly’s Sessions view."
                self.sessionRetryErrors[id] = guidance
                self.hosts[id]?.video.statusMessage = guidance
                if self.status.stringValue == Self.sessionRetryProgress { self.status.stringValue = guidance }
            }
            if !self.quitting, !Task.isCancelled { self.hideLauncherIfUsable(successor) }
        }
        hosts[id]?.video.canRetry = false
        hosts[id]?.video.statusMessage = Self.sessionRetryProgress
        status.stringValue = Self.sessionRetryProgress
        updateSessionCards()
    }
    func close(_ id: UUID, reason: String = "close_control") {
        if reason != "retry_replacement" { sessionRetryTasks[id]?.cancel() }
        cancelAutomaticRecovery(id, reason: reason)
        sessionRetryErrors.removeValue(forKey: id)
        sessionErrors.removeValue(forKey: id)
        reconnectRetries.removeValue(forKey: id)
        recoveryWaitingForWake.remove(id)
        let session = sessions.removeValue(forKey: id)
        session?.recordClientEvent("session_close", details: ["reason": reason])
        if let host = hosts.removeValue(forKey: id) { host.onClose = nil; host.close() }
        if let session {
            session.stop(reason: reason); retiring[id] = session
            Task { [weak self] in await session.stopAndWait(); self?.retiring.removeValue(forKey: id) }
        }
        sessionStates.removeValue(forKey: id); updateSessions();pollAudioControls(); if !quitting { save() }
        if isWrapper && sessions.isEmpty && !quitting { scheduleWrapperTermination() }
    }
    func scheduleWrapperTermination() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(terminateWrapperIfIdle), object: nil)
        // AppKit's terminateLater loop must run outside a draining main dispatch
        // block so the async shutdown continuation can execute on MainActor.
        perform(#selector(terminateWrapperIfIdle), with: nil, afterDelay: 3)
    }
    @objc func terminateWrapperIfIdle() {
        guard isWrapper, sessions.isEmpty, !quitting else { return }
        if companion.isFinishingSessionStop { scheduleWrapperTermination(); return }
        NSApp.terminate(nil)
    }
    func focusSession(_ id:UUID) {
        guard let session=sessions[id] else {return}
        if session.descriptor.configuration.backend == .scrcpy,let pid=session.externalApplicationPID {NSRunningApplication(processIdentifier:pid)?.activate(options:.activateAllWindows)}
        else if session.descriptor.configuration.backend == .native || session.appMovedToDisplay != nil, let window=hosts[id]?.window {window.deminiaturize(nil);window.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true)}
    }
    func updateSessions() {
        companion.markSessionsChanged()
        publishWrapperSessions()
        updateSessionCards()
    }
    private func updateSessionCards() {
        guard let launcherUI else { return }
        launcherUI.updateSessionCards(Array(visibleSessions.values), launchedApps: visibleLaunchedApps)
        updateLauncherPresentation()
    }
    var visibleSessions: [UUID:BridgeSession] {
        guard let selected=selectedDevice else {return sessions}
        let aliases=Set(companion.device(for:selected.serial)?.aliases ?? [selected.serial])
        return sessions.filter {aliases.contains($0.value.descriptor.device.serial)}
    }
    var restorableSessions: [SessionDescriptor] {
        guard let selected=selectedDevice else {return pending}
        let aliases=Set(companion.device(for:selected.serial)?.aliases ?? [selected.serial])
        return pending.filter {aliases.contains($0.device.serial)}
    }
    func save() {
        sessionJournalNeedsSave = true
        queueSessionJournal()
    }
    @objc func retrySessionJournal() {
        guard canRetrySessionJournal else { return }
        queueSessionJournal(reload: true)
    }
    func waitForSessionJournal() async {
        await sessionJournalTask?.value
    }
    private func queueSessionJournal(reload: Bool = false) {
        guard sessionJournalTask == nil, reload || sessionJournalFailure == nil,
              reload || sessionJournal == nil || sessionJournalNeedsSave else { return }
        sessionJournalTask = Task { await synchronizeSessionJournal(reload: reload) }
        launcherUI?.refreshSessionJournal()
    }
    private func synchronizeSessionJournal(reload: Bool) async {
        defer {
            sessionJournalTask = nil
            launcherUI?.refreshSessionJournal()
        }
        let url = persistenceURL
        if reload || sessionJournal == nil {
            do {
                let disk = try await Task.detached { try SessionJournalSnapshot.read(url) }.value
                let previous = Set(sessionJournal?.descriptors.map(\.id) ?? [])
                let dismissed = previous.subtracting(pending.map(\.id)).subtracting(sessions.keys)
                var restored = Dictionary(disk.descriptors.filter {
                    !dismissed.contains($0.id) && sessions[$0.id] == nil
                }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                // Keep only local additions when reloading. A different writer
                // may have removed one of the previously read descriptors.
                for intent in pending where !previous.contains(intent.id) { restored[intent.id] = intent }
                pending = restored.values.sorted { $0.id.uuidString < $1.id.uuidString }
                sessionJournal = disk
                sessionJournalFailure = nil
            } catch {
                sessionJournalFailure = .unreadable
                return
            }
        }
        while sessionJournalNeedsSave, let snapshot = sessionJournal {
            sessionJournalNeedsSave = false
            var intents = Dictionary(pending.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for session in sessions.values { intents[session.descriptor.id] = session.descriptor }
            let values = intents.values.sorted { $0.id.uuidString < $1.id.uuidString }
            do {
                sessionJournal = try await Task.detached {
                    try snapshot.write(values, to: url)
                }.value
                sessionJournalFailure = nil
            } catch {
                sessionJournalNeedsSave = true
                sessionJournalFailure = (error as? SessionJournalFailure) ?? .writeFailed
                return
            }
        }
    }
    @objc func restoreAction() {
        guard restoreTask == nil, !quitting else { return }
        let restore = restorableSessions
        guard !restore.isEmpty else { return }
        let selectedSerial = selectedDevice?.serial
        restoreTask = Task {
            defer { restoreTask = nil; updateLauncherPresentation() }
            guard await admitBetaLaunch(showPanel: true) else { return }
            for descriptor in restore {
                guard !quitting, !Task.isCancelled else { break }
                status.stringValue = "Restoring \(descriptor.application.name)…"
                let savedSerial = descriptor.device.serial
                let candidates = DeviceSelection.restoreCandidates(in: devices, savedSerial: savedSerial,
                    selectedSerial: selectedSerial, authenticatedAlias: authenticatedRestoreAlias(for: savedSerial))
                var admitted = false
                var hadReadyCandidate = false
                for device in candidates {
                    let ready = await DeviceReadiness.isReady(device: device, toolchain: toolchain)
                    guard !quitting, !Task.isCancelled else { break }
                    guard ready else { continue }
                    hadReadyCandidate = true
                    // The readiness probe suspended. Verify an alternate transport
                    // still identifies as the saved phone at launch admission.
                    let session = await launch(device: device, app: descriptor.application, configuration: descriptor.configuration,
                                               readinessChecked: true, restoring: descriptor.id, admissionCheck: { [weak self] in
                        guard let self, self.devices.contains(where: { $0.serial == device.serial && $0.state == "device" }),
                              device.serial == savedSerial || self.authenticatedRestoreAlias(for: savedSerial) == device.serial else {
                            throw BridgeError.message("The phone connection changed. Reconnect the phone and choose Restore again.")
                        }
                    })
                    admitted = session != nil
                    if admitted { break }
                }
                guard !quitting, !Task.isCancelled else { break }
                if !admitted {
                    if BetaAccessPackagedPolicy.requiresActivation, let blocker = betaAccess.launchBlocker {
                        status.stringValue = blocker
                        betaAccess.present()
                        return
                    }
                    let status = devices.first(where: { $0.serial == savedSerial })?.state
                    let name = descriptor.device.model.replacingOccurrences(of: "_", with: " ")
                    let current = DeviceSelection.restoreCandidates(in: devices, savedSerial: savedSerial,
                        selectedSerial: selectedSerial, authenticatedAlias: authenticatedRestoreAlias(for: savedSerial))
                    let guidance: String
                    let stillConnected = candidates.contains { tried in current.contains { $0.serial == tried.serial } }
                    if !hadReadyCandidate, stillConnected {
                        guidance = "Wait for Android to finish starting on \(name). If it still doesn’t respond, reconnect the device."
                    } else if status == "unauthorized" {
                        guidance = "Unlock \(name) and tap Allow on Android’s USB debugging prompt."
                    } else if status == "offline" {
                        guidance = "\(name) is offline. Reconnect its USB cable or check Wireless debugging."
                    } else {
                        guidance = "Reconnect \(name) using its saved connection, or connect its Companion on the new connection."
                    }
                    self.status.stringValue = "Couldn’t restore \(descriptor.application.name). \(guidance) Then choose Restore again."
                }
            }
        }
        updateLauncherPresentation()
    }
    private func authenticatedRestoreAlias(for savedSerial: String) -> String? {
        let phones = companion.devices.filter { $0.paired && $0.trustID != nil && $0.aliases.contains(savedSerial) }
        guard phones.count == 1, let phone = phones.first, phone.connected, phone.aliases.contains(phone.serial) else { return nil }
        return phone.serial
    }
    @objc func openDiagnostics() {
        let directory = BridgeSession.logDirectory
        Task { [weak self] in
            let folderExists = await Task.detached(priority: .utility) {
                (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }.value
            guard let self, !self.quitting else { return }
            if folderExists, NSWorkspace.shared.open(directory) { return }
            let alert = NSAlert()
            if folderExists {
                alert.messageText = "Couldn’t open the DroidAlly logs folder."
                alert.informativeText = "In Finder, choose Go to Folder in the Go menu and enter \(directory.path)."
            } else {
                alert.messageText = "The DroidAlly logs folder is unavailable."
                alert.informativeText = "Try opening an Android app window, then choose Open Logs Folder again."
            }
            if let window = NSApp.keyWindow, window.attachedSheet == nil {
                alert.beginSheetModal(for: window, completionHandler: nil)
            } else {
                alert.runModal()
            }
        }
    }
    @objc func createWrapper() {
        if let blocker = wrapperCreationBlocker { status.stringValue = blocker; return }
        guard let device = selectedDevice, let app = selectedApp else { return }
        let chosenBackend = backend
        creatingWrapper = true;updateLauncherPresentation(); status.stringValue = "Loading Android icon and building \(app.name)'s Mac app…"
        wrapperTask = Task {
            defer { creatingWrapper = false; wrapperTask = nil;updateLauncherPresentation() }
            do {
                let url = try await DeviceOnboardingLease.withLease(root: managedCatalog.paths.privateRoot) {
                    guard !quitting, !Task.isCancelled else { throw CancellationError() }
                    guard deviceDiscoveryIssue == nil, devices.contains(device), readySerials.contains(device.serial) else {
                        throw BridgeError.message("The selected Android device is unavailable. Reconnect it, then try Create / Update Mac App again.")
                    }
                    let png: Data
                    if let cached = iconData[iconKey(device, app)] { png = cached }
                    else { png = try await iconProvider.icon(device: device, application: app) }
                    guard !quitting, !Task.isCancelled else { throw CancellationError() }
                    let qaDestination = CompanionQAScope.current?.root.appendingPathComponent("ManualApps", isDirectory: true)
                    return try await MacAppWrapper.create(application: app, device: device, backend: chosenBackend, iconPNG: png, destinationRoot: qaDestination)
                }
                guard !quitting, !Task.isCancelled else { return }
                status.stringValue = "Created or updated \(url.path). Updates preserve launch settings and keep the previous version in .DroidAlly Backups."
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch is CancellationError { return }
            catch { if !quitting { status.stringValue = "Couldn’t update the Mac app. " + error.localizedDescription } }
        }
    }
    var processedArguments = false
    var argumentLaunchInFlight = false
    func launchArgumentsIfNeeded() async {
        guard !processedArguments, !argumentLaunchInFlight, !quitting else { return }
        argumentLaunchInFlight=true; defer { argumentLaunchInFlight=false }
        guard !wrapperLaunchCancelled else {return}
        let options = launchOptions()
        guard let package = options["package"] else { processedArguments = true; return }
        let serial = options["serial"]
        let target: AndroidDevice?
        if let serial { target = devices.first { $0.serial == serial } }
        else { target = devices.first { $0.state == "device" } ?? devices.first }
        let connectionHelp = "Open Window → DroidAlly to review the connection."
        guard let device = target else {
            let message = serial.map { "Android device \($0) is disconnected. Reconnect this device over USB or check its Wireless debugging connection." }
                ?? "No Android device found. Connect a device with USB debugging or Wireless debugging enabled, or start your emulator."
            showLaunchProblem(message, previewHint: connectionHelp)
            return
        }
        let deviceName = device.model.replacingOccurrences(of: "_", with: " ")
        switch device.state {
        case "unauthorized":
            showLaunchProblem("\(deviceName) needs USB debugging authorization. Unlock the device and tap Allow on the USB debugging prompt.", previewHint: connectionHelp)
            return
        case "offline":
            showLaunchProblem("\(deviceName) is offline. Reconnect its USB cable or check Wireless debugging on the device.", previewHint: connectionHelp)
            return
        case "device": break
        default:
            showLaunchProblem("\(deviceName) is unavailable (\(device.state)). Check its USB or Wireless debugging connection.", previewHint: connectionHelp)
            return
        }
        guard readySerials.contains(device.serial) else {
            showLaunchProblem("Waiting for \(deviceName) to finish starting. DroidAlly will try again when Android is ready.", previewHint: connectionHelp)
            return
        }
        if Bundle.main.bundleIdentifier?.hasPrefix("com.sloopworks.droidally.managed.") == true {
            let catalog=managedCatalog,bundleURL=Bundle.main.bundleURL
            let permitted = await Task.detached { ((try? DroidAllyPreferences.load().bulkWrapperOnboardingEnabled) == true) && ((try? catalog.isLaunchAllowed(bundleURL:bundleURL,serial:serial ?? "",packageName:package)) == true) }.value
            guard !quitting, !Task.isCancelled, !wrapperLaunchCancelled,
                  devices.contains(device), readySerials.contains(device.serial) else { return }
            guard permitted else {
                processedArguments = true
                showLaunchProblem("This managed Android app is unavailable. In DroidAlly, check that Android apps in Spotlight is enabled for this device, then reopen this Mac app.", previewHint: connectionHelp)
                return
            }
        }
        let decorations = (try? await DroidAllyPreferences.loadOffMain().showAndroidSystemDecorations) ?? true
        guard !quitting, !Task.isCancelled, !wrapperLaunchCancelled,
              devices.contains(device), readySerials.contains(device.serial) else { return }
        processedArguments = true
        let app = applications.first(where: { $0.packageName == package }) ?? AndroidApplication(packageName: package, name: options["name"] ?? package)
        let launched = await launch(device: device, app: app, configuration: SessionConfiguration(backend: BackendKind(rawValue: options["backend"] ?? "native") ?? .native,showSystemDecorations:decorations), readinessChecked: true)
        hideLauncherIfUsable(launched)
    }
    func shutdownAndWait() async {
        quitting = true
        if BetaAccessPackagedPolicy.requiresActivation { betaAccess.stop() }
        preferenceReadTask?.cancel()
        let acceptedPreferenceSave = preferenceSaveTask
        phoneDisplayControls.cancel()
        let retries = Array(sessionRetryTasks.values)
        for task in retries { task.cancel() }
        let automaticRecoveries = automaticRecoveryTasks.values.map(\.task)
        for task in automaticRecoveries { task.cancel() }
        quickAccess.stop()
        wirelessReconnectTask?.cancel()
        appLaunchTask?.cancel(); appSessionTimer?.invalidate(); appSessionPollTask?.cancel()
        settingsWindowController?.close();launcherUI?.hostWindowClosed()
        await quickAccess.stopAndWait()
        await companion.shutdown()
        for task in deviceSelectionTasks.values {task.cancel()}
        if let preview=launchPreview {preview.onClose=nil;preview.close();launchPreview=nil}
        managedNameRepair?.cancel(); restoreTask?.cancel(); onboardingAdmissionTask?.cancel(); onboarding.cancel()
        for session in Array(sessions.values)+Array(retiring.values) {session.stop(reason:"application_quit")}
        await audioControls.shutdown()
        if let task=onboardingAdmissionTask { await task.value }
        await onboarding.cancelAndWait()
        await managedNameRepair?.cancelAndWait()
        await phoneDisplayControls.cancelAndWait()
        save(); await waitForSessionJournal()
        timer?.invalidate(); iconQueue.removeAll(); for task in iconTasks.values { task.cancel() }
        refreshTask?.cancel()
        wrapperTask?.cancel()
        for session in Array(sessions.values) + Array(retiring.values) { session.stop(reason: "application_quit") }
        let pendingIcons = Array(iconTasks.values)
        for task in pendingIcons { await task.value }
        if let task = wrapperTask { await task.value }
        if let task = appLaunchTask { await task.value }
        if let task = appSessionPollTask { await task.value }
        if let task = wrapperSessionTask { await task.value }
        if let producer = wrapperSessionProducer {
            let store = desktopAppSessionStore
            _ = try? await Task.detached { try store.remove(producer) }.value
            wrapperSessionProducer = nil
        }
        if let task = refreshTask { await task.value }
        if let task = wirelessReconnectTask { await task.value }
        for task in Array(deviceSelectionTasks.values) {await task.value}
        deviceSelectionTasks.removeAll();deviceSelectionTask=nil
        if let task = restoreTask {await task.value}
        for task in retries { await task.value }
        for task in automaticRecoveries { await task.value }
        if let acceptedPreferenceSave { await acceptedPreferenceSave.value }
        let owned = Array(sessions.values) + Array(retiring.values)
        for session in owned { session.stop(reason: "application_quit") }
        for session in owned { await session.stopAndWait() }
        retiring.removeAll()
    }
}

private enum SessionJournalFailure: Error {
    case unreadable, changed, busy, writeFailed

    func message(for url: URL) -> String {
        switch self {
        case .unreadable:
            return "DroidAlly couldn’t read saved sessions. Restore a readable copy or move the existing file aside in Finder, then choose Retry Session Storage.\n\(url.path)"
        case .changed:
            return "Saved sessions changed while DroidAlly was open. Choose Retry Session Storage to load the new history before saving."
        case .busy:
            return "Another DroidAlly process is saving sessions. Choose Retry Session Storage when it finishes."
        case .writeFailed:
            return "DroidAlly couldn’t save sessions. Check access to the folder and available disk space, then choose Retry Session Storage.\n\(url.deletingLastPathComponent().path)"
        }
    }
}

private struct SessionJournalSnapshot {
    let bytes: Data?
    let descriptors: [SessionDescriptor]

    static func read(_ url: URL) throws -> Self {
        let bytes = try readBytes(url)
        let descriptors = try bytes.map { try JSONDecoder().decode([SessionDescriptor].self, from: $0) } ?? []
        return Self(bytes: bytes, descriptors: descriptors)
    }

    func write(_ values: [SessionDescriptor], to url: URL) throws -> Self {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lock = open(url.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw SessionJournalFailure.writeFailed }
        defer { Darwin.close(lock) }
        var lockMetadata = stat()
        guard fstat(lock, &lockMetadata) == 0, lockMetadata.st_mode & S_IFMT == S_IFREG,
              lockMetadata.st_uid == geteuid(), lockMetadata.st_mode & 0o077 == 0 else {
            throw SessionJournalFailure.writeFailed
        }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw errno == EWOULDBLOCK ? SessionJournalFailure.busy : SessionJournalFailure.writeFailed
        }
        guard try Self.readBytes(url) == bytes else { throw SessionJournalFailure.changed }
        let encoded = try JSONEncoder().encode(values)
        try encoded.write(to: url, options: .atomic)
        return Self(bytes: encoded, descriptors: values)
    }

    private static func readBytes(_ url: URL) throws -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor < 0 {
            if errno == ENOENT { return nil }
            throw SessionJournalFailure.unreadable
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
            throw SessionJournalFailure.unreadable
        }
        return try file.readToEnd() ?? Data()
    }
}

@MainActor
final class ClosureButton: NSButton {
    let handler: () -> Void
    init(title: String, handler: @escaping () -> Void) { self.handler = handler; super.init(frame: .zero); self.title = title; bezelStyle = .rounded; target = self; action = #selector(clicked) }
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    @objc func clicked() { handler() }
}
