import AppKit
import DroidAllyCore
import DroidAllyStreaming

@MainActor
final class LauncherController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    let toolchain = Toolchain()
    lazy var companion = CompanionDesktopAdapter(launcher: self)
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
    private(set) var phoneMirror: PhoneMirrorController?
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
    private var wirelessSelection: String?
    var refreshing = false
    var quitting = false
    var pending: [SessionDescriptor] = []
    var restoreTask: Task<Void,Never>?
    var previousSerials = Set<String>()
    var readySerials = Set<String>()
    var reconnectRetries: [UUID: ReconnectRetry] = [:]
    var recoveryWaitingForWake = Set<UUID>()
    var retrying = Set<UUID>()
    var appsDeviceSerial: String?
    var loadingAppsSerial: String?
    var appsLoadToken=UUID()
    var appsError:(serial:String,message:String)?
    var deviceSelectionTask:Task<Void,Never>?
    var deviceSelectionTasks:[UUID:Task<Void,Never>]=[:]
    var sessionPresentation:[LauncherSessionPresentation]?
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
    var launchedAppPresentation: [String] = []
    var appSessionTimer: Timer?
    var appSessionPollTask: Task<Void, Never>?
    var wrapperSessionTask: Task<Void, Never>?
    var wrapperSessionDirty = false
    var wrapperSessionProducer: DesktopAppSessionProducer?
    let desktopAppSessionStore = DesktopAppSessionStore()
    var iconRecency: [String] = []
    var iconRecoveryMessages: [String] = []
    lazy var iconProvider = AndroidIconProvider(toolchain: toolchain)
    lazy var sharedPreferences = (try? DroidAllyPreferences.load()) ?? DroidAllyPreferences(bulkWrapperOnboardingEnabled:false)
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
    static var isWrapperLaunch: Bool { Bundle.main.url(forResource: "launch", withExtension: "json") != nil || ProcessInfo.processInfo.arguments.contains("--wrapper") }
    var isWrapper: Bool { Self.isWrapperLaunch }
    var launchPreview: NativeWindowController?
    var wrapperLaunchCancelled = false
    func launchOptions() -> [String:String] {
        var options: [String:String] = [:]
        if let resource = Bundle.main.url(forResource:"launch",withExtension:"json"),
           let data = try? Data(contentsOf:resource), data.count <= 16384,
           let saved = try? JSONDecoder().decode([String:String].self,from:data) { options = saved }
        let args = ProcessInfo.processInfo.arguments
        for (flag,key) in [("--launch","package"),("--serial","serial"),("--name","name"),("--backend","backend")] {
            if let i=args.firstIndex(of:flag),args.indices.contains(i+1) { options[key]=args[i+1] }
        }
        return options
    }
    /// Local bundle metadata only: show before recovery, ADB or app enumeration.
    @discardableResult func prepareWrapperLaunch() -> Bool {
        guard isWrapper, let package=launchOptions()["package"] else {return false}
        guard launchPreview == nil, !wrapperLaunchCancelled else {return true}
        CompanionLaunchTrace.record("wrapper_preview_begin")
        let options=launchOptions()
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
    func showLaunchProblem(_ message:String) {
        status.stringValue=message
        launchPreview?.video.statusMessage=message + "\nConnect the device, or open Window → Launcher."
    }
    var preferredSerial: String? {
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--serial"), arguments.indices.contains(index + 1) { return arguments[index + 1] }
        if let resource = Bundle.main.url(forResource: "launch", withExtension: "json"), let data = try? Data(contentsOf: resource), let options = try? JSONDecoder().decode([String: String].self, from: data) { return options["serial"] }
        return nil
    }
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
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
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
    init(audioControls providedAudioControls: AudioControls? = nil) {
        CompanionLaunchTrace.record("launcher_init_begin")
        let wrapper = Self.isWrapperLaunch
        super.init(window: wrapper ? nil : Self.makeLauncherWindow())
        if let providedAudioControls {
            audioControls = providedAudioControls
            audioControls.onChange = { [weak self] _ in self?.updateAudioPresentation() }
        }
        if !wrapper { prepareLauncherUIIfNeeded() }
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
        if sessions.isEmpty, let data = try? Data(contentsOf: persistenceURL), let descriptors = try? JSONDecoder().decode([SessionDescriptor].self, from: data) { pending = descriptors }
        updateLauncherPresentation()
        CompanionLaunchTrace.record("launcher_ui_ready")
    }
    override func showWindow(_ sender: Any?) {
        prepareLauncherUIIfNeeded()
        super.showWindow(sender)
        updateLauncherPresentation()
        companion.catalogVisibilityChanged()
        syncPhoneMirror()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    func button(_ title: String, _ action: Selector) -> NSButton { let button = NSButton(title: title, target: self, action: action); button.bezelStyle = .rounded; return button }
    func buildUI() {
        let ui = LauncherUI(controller: self)
        launcherUI = ui
        if !isWrapper { phoneMirror = PhoneMirrorController(toolchain: toolchain, view: ui.phoneMirrorView) }
        ui.build()
        status.onChange={ [weak self] in self?.updateLauncherPresentation() }
        updateSessions()
    }
    func updateLauncherPresentation() {
        guard let launcherUI else { return }
        if presentedSessionSerial != selectedDevice?.serial {presentedSessionSerial=selectedDevice?.serial;sessionPresentation=nil;updateSessions();return}
        launcherUI.refresh();updateAudioPresentation();settingsWindowController?.refresh()
    }
    func tableViewSelectionDidChange(_ notification:Notification) {updateLauncherPresentation()}
    var canLaunchSelectedApp:Bool {
        guard let device=selectedDevice else {return false}
        return !quitting && appLaunchRequest == nil && device.state == "device" && readySerials.contains(device.serial) && appsDeviceSerial == device.serial && selectedApp != nil
    }
    var canOnboardSelectedDevice:Bool {
        guard let device=selectedDevice else {return false}
        return !quitting && device.state == "device" && readySerials.contains(device.serial) && appsDeviceSerial == device.serial && !applications.isEmpty && sharedPreferences.bulkWrapperOnboardingEnabled && !onboardingPending && !onboarding.isRunning && managedNameRepair?.isRunning != true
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
    func windowWillClose(_ notification: Notification) {
        phoneMirror?.suspend()
        launcherUI?.hostWindowClosed()
    }
    func windowWillMiniaturize(_ notification: Notification) { phoneMirror?.suspend() }
    func windowDidMiniaturize(_ notification: Notification) { phoneMirror?.suspend() }
    func windowDidDeminiaturize(_ notification:Notification) {updateLauncherPresentation();companion.catalogVisibilityChanged();syncPhoneMirror()}
    func windowDidResignKey(_ notification: Notification) { launcherUI?.phoneMirrorView.video.endEmbeddedInteraction() }
    func syncPhoneMirror(poll: Bool = false) {
        guard let phoneMirror else { return }
        let device = selectedDevice
        let serial = device?.serial
        let separateMirror = [sessions.values, retiring.values].joined().contains {
            $0.descriptor.configuration.mirrorDeviceScreen && $0.descriptor.device.serial == serial
        }
        phoneMirror.update(
            device: device, ready: serial.map(readySerials.contains) ?? false,
            visible: !quitting && launcherUI?.currentSection == .phoneScreen
                && window?.isVisible == true && window?.isMiniaturized == false && !NSApp.isHidden,
            separateWindowOwnsScreen: separateMirror, reconnect: reconnect.state == .on, poll: poll
        )
    }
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
    @objc func refreshAction() { iconFailures.removeAll(); refresh() }
    func beginPolling() {
        guard !quitting else { return }
        startAppSessionMonitoring()
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in Task { @MainActor in self?.pollPhoneDisplayControls();self?.pollAudioControls();self?.refreshDevices() } }
        refresh()
    }
    func refresh() { refreshDevices(forceApps: true) }
    func refreshDevices(forceApps: Bool = false) {
        guard !refreshing, !quitting else { return }; refreshing = true
        if CompanionQAScope.current == nil { scheduleManagedNameRepair() }
        sharedPreferences=(try? DroidAllyPreferences.load()) ?? DroidAllyPreferences(bulkWrapperOnboardingEnabled:false)
        if launcherUIReady {
            bulkPreference.state=sharedPreferences.bulkWrapperOnboardingEnabled ? .on : .off
            decorationsPreference.state=sharedPreferences.showAndroidSystemDecorations ? .on : .off
            onboardingButton.isEnabled=sharedPreferences.bulkWrapperOnboardingEnabled && !onboardingPending && !onboarding.isRunning && managedNameRepair?.isRunning != true
            if !sharedPreferences.bulkWrapperOnboardingEnabled && onboarding.isRunning { onboarding.cancel() }
        }
        refreshTask = Task {
            defer { refreshing = false; refreshTask = nil;updateLauncherPresentation() }
            do {
                let recovered = isWrapper || CompanionQAScope.current != nil ? [] : await AndroidIconProvider.recoverAbandonedRequests(toolchain: toolchain)
                if !recovered.isEmpty { iconRecoveryMessages = recovered }
                guard !quitting, !Task.isCancelled else { return }
                let discovered = try await discovery.devices()
                let found = CompanionQAScope.current?.filterDevices(discovered) ?? discovered
                guard !quitting else { return }
                pollSavedWirelessPhones(found)
                let connected = Set(found.filter { $0.state == "device" }.map(\.serial))
                if launcherUIReady, onboarding.isRunning, let captured=onboarding.capturedSerial, !connected.contains(captured) { onboarding.cancel() }
                for session in Array(sessions.values) where !connected.contains(session.descriptor.device.serial) {
                    let id = session.descriptor.id
                    if sessionStates[id] != "disconnected", session.state == .running || session.state == .starting {
                        enqueueRecovery(session, reason: .transportInterrupted)
                        session.stop(reason: "device_unavailable")
                    }
                }
                let changed = found != devices
                let selected = selectedDevice?.serial
                devices = found
                if launcherUIReady && (changed || devicePicker.numberOfItems == 0 || wirelessSelection != nil) {
                    let requested = wirelessSelection
                    wirelessSelection = nil
                    devicePicker.removeAllItems()
                    devicePicker.addItems(withTitles: devices.map { "\($0.model) · \($0.serial)\($0.state == "device" ? "" : " (\($0.state))")" })
                    if let requested, let index = devices.firstIndex(where: { $0.serial == requested && $0.state == "device" }) { devicePicker.selectItem(at: index) }
                    else if let index = DeviceSelection.index(in: devices, currentSerial: selected, preferredSerial: preferredSerial) { devicePicker.selectItem(at: index) }
                    else { devicePicker.selectItem(at: -1) }
                }
                readySerials.formIntersection(connected)
                syncPhoneMirror()
                discardStaleIconRequests()
                var probeSerials = Set(sessions.values.filter { sessionStates[$0.descriptor.id] == "disconnected" }.map { $0.descriptor.device.serial })
                if let serial = selectedDevice?.serial { probeSerials.insert(serial) }
                if let preferredSerial { probeSerials.insert(preferredSerial) }
                if quickAccess.enabled, let serial = quickAccess.serial { probeSerials.insert(serial) }
                var ready = Set<String>()
                for device in found where probeSerials.contains(device.serial) && device.state == "device" {
                    if await DeviceReadiness.isReady(device: device, toolchain: toolchain) { ready.insert(device.serial) }
                }
                // A picker change can independently establish readiness for a
                // device that wasn't included when this poll began probing.
                ready.formUnion(readySerials.subtracting(probeSerials).intersection(connected))
                readySerials = ready
                syncPhoneMirror(poll: true)
                quickAccess.observe(devices: found, ready: ready)
                companion.catalogVisibilityChanged()
                pollAudioControls()
                // Recover before catalog/icon work. Transport callbacks enqueue
                // intent even when a short USB outage was invisible to polling.
                await recoverInterruptedSessions(ready: ready)
                guard !quitting, !Task.isCancelled else { return }
                // A wrapper already knows its package/name/icon. Never wait for the
                // full catalog (or fetch every app icon) to launch that identity.
                if (!isWrapper || window?.isVisible == true), forceApps || changed || appsDeviceSerial != selectedDevice?.serial || selectedDevice.map({ !ready.contains($0.serial) }) == true { await loadApps(readinessChecked: true) }
                if devices.isEmpty { showLaunchProblem("No Android device found. Check USB debugging, authorization, or start an emulator.") }
                else if selectedDevice == nil, let preferredSerial { showLaunchProblem("Waiting for requested Android device \(preferredSerial).") }
                previousSerials = connected; updateSessions();pollPhoneDisplayControls();pollAudioControls()
                await launchArgumentsIfNeeded()
            } catch { showLaunchProblem(error.localizedDescription) }
        }
    }

    func wirelessDidConnect(_ serial: String?) {
        guard !quitting, !isWrapper else { return }
        wirelessSelection = serial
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
        syncPhoneMirror()
        deviceSelectionTask?.cancel();pollPhoneDisplayControls();pollAudioControls();discardStaleIconRequests()
        appsDeviceSerial=nil;appsLoadToken=UUID();loadingAppsSerial=nil;appsError=nil;applications=[];filterApps()
        companion.catalogVisibilityChanged()
        let id=UUID()
        let task=Task { [weak self] in
            guard let self else {return}
            defer {self.deviceSelectionTasks.removeValue(forKey:id)}
            guard !Task.isCancelled,!self.quitting else {return}
            await self.loadApps()
        }
        deviceSelectionTask=task;deviceSelectionTasks[id]=task
    }
    func loadApps(readinessChecked: Bool = false) async {
        guard !quitting,!Task.isCancelled else {return}
        guard let device=selectedDevice,device.state == "device" else {applications=[];appsDeviceSerial=nil;filterApps();return}
        guard loadingAppsSerial != device.serial else {return}
        let token=UUID();appsLoadToken=token;loadingAppsSerial=device.serial;appsError=nil;updateLauncherPresentation()
        defer {if appsLoadToken==token {loadingAppsSerial=nil;updateLauncherPresentation()}}
        let ready=readinessChecked ? readySerials.contains(device.serial) : await DeviceReadiness.isReady(device:device,toolchain:toolchain)
        guard selectedDevice?.serial==device.serial,appsLoadToken==token,!quitting,!Task.isCancelled else {return}
        if ready {readySerials.insert(device.serial)} else {readySerials.remove(device.serial)}
        syncPhoneMirror()
        guard ready else {applications=[];appsDeviceSerial=nil;filterApps();status.stringValue="Waiting for Android to finish booting on \(device.model)…";return}
        status.stringValue="Reading apps from \(device.model)…"
        do {
            let found=try await discovery.applications(device:device)
            guard selectedDevice?.serial==device.serial,appsLoadToken==token,!quitting,!Task.isCancelled else {return}
            applications=found;appsDeviceSerial=device.serial;filterApps()
            status.stringValue="\(applications.count) apps available in Apps."
        } catch {
            guard selectedDevice?.serial==device.serial,appsLoadToken==token,!quitting,!Task.isCancelled else {return}
            appsError=(device.serial,error.localizedDescription);applications=[];appsDeviceSerial=nil;filterApps();status.stringValue=error.localizedDescription
        }
    }
    @objc func launchAction() {
        guard canLaunchSelectedApp,let device=selectedDevice,let app=selectedApp else {status.stringValue="Select an app from a connected, ready device first.";return}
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
            do { try admissionCheck?() }
            catch { status.stringValue = error.localizedDescription; return nil }
            await predecessor.stopAndWait()
            guard !quitting, !Task.isCancelled, let replacing, sessions[replacing] === predecessor else { return nil }
        }
        guard !wrapperLaunchCancelled else {return nil}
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
        if configuration.mirrorDeviceScreen { syncPhoneMirror() }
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
        }
        session.onState = { [weak self, weak session] state, message in
            guard let self, let session, self.sessions[descriptor.id] === session else { return }
            DesktopUsage.shared.updateForeground()
            if self.sessionStates[descriptor.id] == "disconnected" { return }
            let newSession = state == .running && self.sessionStates[descriptor.id] == "starting" && recoveryBudget == nil
            self.sessionStates[descriptor.id] = state.rawValue
            self.pollAudioControls(newSessionSerial: newSession ? device.serial : nil)
            if state == .failed || state == .stopped { self.presentFailure(session, message: message) }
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
        if configuration.mirrorDeviceScreen { await phoneMirror?.waitForDrain() }
        do { try await session.start(); status.stringValue = "\(app.name) is running with \(configuration.backend == .native ? "native AppKit" : "scrcpy")." }
        catch { if sessions[descriptor.id] != nil, sessionStates[descriptor.id] != "disconnected" { sessionStates[descriptor.id] = "failed"; if session.state != .failed || sessionErrors[descriptor.id] == nil { presentFailure(session, message: error.localizedDescription) }; updateSessions() } }
        return session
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
            host.video.canRetry = !retrying.contains(id)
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
        let reason = message ?? "The Android stream ended without an error message. Its process and Android server output are in the session log."
        sessionErrors[id] = reason
        if session.state == .failed, let recovery = session.recoveryReason {
            enqueueRecovery(session, reason: recovery)
        } else {
            // stop() briefly emits stopped before a typed failure. Do not erase
            // the successor's inherited budget at that intermediate callback.
            if session.state == .failed { reconnectRetries.removeValue(forKey: id); recoveryWaitingForWake.remove(id) }
            hosts[id]?.video.statusMessage = String(reason.prefix(240)) + "\nChoose Retry, or open the session Log in DroidAlly."
            hosts[id]?.video.canRetry = true
            status.stringValue = "\(session.descriptor.application.name): \(reason.prefix(350)) Open its Log for details."
        }
        if isWrapper { NSApp.setActivationPolicy(.regular); showWindow(nil); window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    }
    func retry(_ id: UUID, backend: BackendKind? = nil) {
        guard let previous = sessions[id], !retrying.contains(id), !quitting else { return }
        retrying.insert(id); hosts[id]?.video.canRetry = false
        Task {
            defer { retrying.remove(id); if sessions[id] === previous { hosts[id]?.video.canRetry = true } }
            let descriptor = previous.descriptor
            guard await DeviceReadiness.isReady(device: descriptor.device, toolchain: toolchain) else {
                guard sessions[id] === previous, !quitting else { return }
                status.stringValue = "Android is unavailable or still booting. Connect the device, then try again."
                if previous.appMovedToDisplay != nil { hosts[id]?.video.statusMessage = status.stringValue }
                return
            }
            guard sessions[id] === previous, !quitting else { return }
            var configuration = descriptor.configuration
            if let backend { configuration.backend = backend }
            let successor = await launch(device: descriptor.device, app: descriptor.application, configuration: configuration, readinessChecked: true,replacing:id,replacementReason:"retry_replacement")
            hideLauncherIfUsable(successor)
        }
    }
    func close(_ id: UUID, reason: String = "close_control") {
        sessionErrors.removeValue(forKey: id)
        reconnectRetries.removeValue(forKey: id)
        recoveryWaitingForWake.remove(id)
        let session = sessions.removeValue(forKey: id)
        session?.recordClientEvent("session_close", details: ["reason": reason])
        if let host = hosts.removeValue(forKey: id) { host.onClose = nil; host.close() }
        if let session {
            session.stop(reason: reason); retiring[id] = session
            Task { [weak self] in
                await session.stopAndWait()
                self?.retiring.removeValue(forKey: id)
                if session.descriptor.configuration.mirrorDeviceScreen { self?.syncPhoneMirror() }
            }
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
        guard launcherUI != nil else { return }
        let visible=visibleSessions
        let presentation=visible.values.map {LauncherSessionPresentation(controller:self,session:$0)}.sorted {$0.id.uuidString<$1.id.uuidString}
        let external = visibleLaunchedApps
        let externalPresentation = external.map(\.presentation)
        guard presentation != sessionPresentation || externalPresentation != launchedAppPresentation else {updateLauncherPresentation();return}
        sessionPresentation=presentation
        launchedAppPresentation=externalPresentation
        for view in sessionList.arrangedSubviews {sessionList.removeArrangedSubview(view);view.removeFromSuperview()}
        if visible.isEmpty && external.isEmpty {sessionList.addArrangedSubview(LauncherUI.sessionEmptyLabel())}
        for (id,session) in visible.sorted(by:{$0.value.descriptor.application.name.localizedStandardCompare($1.value.descriptor.application.name) == .orderedAscending}) {
            let row=LauncherUI.sessionCard(controller:self,id:id,session:session)
            sessionList.addArrangedSubview(row);row.widthAnchor.constraint(equalTo:sessionList.widthAnchor).isActive=true
        }
        for app in external {
            let row = LauncherUI.launchedAppCard(controller: self, app: app)
            sessionList.addArrangedSubview(row); row.widthAnchor.constraint(equalTo: sessionList.widthAnchor).isActive = true
        }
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
        var intents=Dictionary(pending.map {($0.id,$0)},uniquingKeysWith:{first,_ in first})
        for session in sessions.values {intents[session.descriptor.id]=session.descriptor}
        let values=intents.values.sorted {$0.id.uuidString<$1.id.uuidString}
        if let data = try? JSONEncoder().encode(values) { try? data.write(to: persistenceURL, options: .atomic) }
    }
    @objc func restoreAction() {
        guard restoreTask == nil,!quitting else {return}
        let restore=restorableSessions
        guard !restore.isEmpty else {return}
        restoreTask=Task {
            defer {restoreTask=nil;updateLauncherPresentation()}
            for descriptor in restore {
                guard !quitting,!Task.isCancelled else {break}
                if let device = devices.first(where: { $0.serial == descriptor.device.serial && $0.state == "device" }), await DeviceReadiness.isReady(device: device, toolchain: toolchain) {
                    guard !quitting,!Task.isCancelled else {break}
                    _ = await launch(device:device,app:descriptor.application,configuration:descriptor.configuration,readinessChecked:true,restoring:descriptor.id)
                } else if !quitting,!Task.isCancelled {status.stringValue = "Waiting for \(descriptor.device.model) to connect and finish booting before restoring \(descriptor.application.name)."}
            }
        }
    }
    @objc func openDiagnostics() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DroidAlly")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
        let report = "DroidAlly \(version)\nBundle: \(Bundle.main.bundleIdentifier ?? "unbundled")\nPID: \(getpid())\nADB: \(toolchain.adb)\nscrcpy: \(toolchain.scrcpy)\nserver: \(toolchain.server)\nDevices: \(devices)\nSessions: \(sessionStates)\nIcon recovery: \(iconRecoveryMessages)\n"
        try? report.write(to: dir.appendingPathComponent("diagnostics.txt"), atomically: true, encoding: .utf8)
        NSWorkspace.shared.open(dir)
    }
    @objc func createWrapper() {
        guard let device = selectedDevice, let app = selectedApp, !creatingWrapper else { return }
        guard managedNameRepair?.isRunning != true,!onboardingPending,!onboarding.isRunning else {status.stringValue="Wait for the current Mac app update to finish.";return}
        let chosenBackend = backend
        creatingWrapper = true;updateLauncherPresentation(); status.stringValue = "Loading Android icon and building \(app.name)'s Mac app…"
        wrapperTask = Task {
            defer { creatingWrapper = false; wrapperTask = nil;updateLauncherPresentation() }
            do {
                let lease=try DeviceOnboardingLease(root:managedCatalog.paths.privateRoot)
                defer {lease.release()}
                let png: Data
                if let cached = iconData[iconKey(device, app)] { png = cached }
                else { png = try await iconProvider.icon(device: device, application: app) }
                guard !quitting, !Task.isCancelled else { return }
                let qaDestination = CompanionQAScope.current?.root.appendingPathComponent("ManualApps", isDirectory: true)
                let url = try await MacAppWrapper.create(application: app, device: device, backend: chosenBackend, iconPNG: png, destinationRoot: qaDestination)
                status.stringValue = "Created or updated \(url.path). Existing launch settings are preserved; the previous generation is retained under .DroidAlly Backups."
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { status.stringValue = "Mac app was not changed: " + error.localizedDescription }
        }
    }
    var processedArguments = false
    var argumentLaunchInFlight = false
    func launchArgumentsIfNeeded() async {
        guard !processedArguments, !argumentLaunchInFlight, !quitting else { return }
        argumentLaunchInFlight=true; defer { argumentLaunchInFlight=false }
        guard !wrapperLaunchCancelled else {return}
        let options=launchOptions()
        func value(_ flag:String)->String? {options[["--launch":"package","--serial":"serial","--name":"name","--backend":"backend"][flag] ?? ""]}
        guard let package = value("--launch") else { processedArguments = true; return }
        if Bundle.main.bundleIdentifier?.hasPrefix("com.sloopworks.droidally.managed.") == true {
            let catalog=managedCatalog,bundleURL=Bundle.main.bundleURL,serial=value("--serial") ?? ""
            let permitted = await Task.detached { ((try? DroidAllyPreferences.load().bulkWrapperOnboardingEnabled) == true) && ((try? catalog.isLaunchAllowed(bundleURL:bundleURL,serial:serial,packageName:package)) == true) }.value
            guard !quitting else { return }
            guard permitted else { processedArguments=true; showLaunchProblem("This managed Android app is unavailable or device apps in Spotlight are disabled. Connect its authorized device and enable the feature in DroidAlly."); return }
        }
        let serial = value("--serial")
        guard let device = devices.first(where: { $0.state == "device" && (serial == nil || $0.serial == serial) }), readySerials.contains(device.serial) else {
            showLaunchProblem("Waiting for the authorized Android device to finish starting…")
            return
        }
        guard !wrapperLaunchCancelled else {return}
        processedArguments = true
        let app = applications.first(where: { $0.packageName == package }) ?? AndroidApplication(packageName: package, name: value("--name") ?? package)
        let launched = await launch(device: device, app: app, configuration: SessionConfiguration(backend: BackendKind(rawValue: value("--backend") ?? "native") ?? .native,showSystemDecorations:(try? DroidAllyPreferences.load().showAndroidSystemDecorations) ?? true), readinessChecked: true)
        hideLauncherIfUsable(launched)
    }
    func shutdownAndWait() async {
        quitting = true
        phoneMirror?.suspend()
        quickAccess.stop()
        wirelessReconnectTask?.cancel()
        appLaunchTask?.cancel(); appSessionTimer?.invalidate(); appSessionPollTask?.cancel()
        settingsWindowController?.close();launcherUI?.hostWindowClosed()
        await quickAccess.stopAndWait()
        await companion.shutdown()
        for task in deviceSelectionTasks.values {task.cancel()}
        if let preview=launchPreview {preview.onClose=nil;preview.close();launchPreview=nil}
        phoneDisplayControls.cancel(); managedNameRepair?.cancel(); restoreTask?.cancel(); onboardingAdmissionTask?.cancel(); onboarding.cancel()
        for session in Array(sessions.values)+Array(retiring.values) {session.stop(reason:"application_quit")}
        await audioControls.shutdown()
        if let task=onboardingAdmissionTask { await task.value }
        await onboarding.cancelAndWait()
        await managedNameRepair?.cancelAndWait()
        await phoneDisplayControls.cancelAndWait()
        save(); timer?.invalidate(); iconQueue.removeAll(); for task in iconTasks.values { task.cancel() }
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
        await phoneMirror?.stopAndWait()
        let owned = Array(sessions.values) + Array(retiring.values)
        for session in owned { session.stop(reason: "application_quit") }
        for session in owned { await session.stopAndWait() }
        retiring.removeAll()
    }
}

@MainActor
final class ClosureButton: NSButton {
    let handler: () -> Void
    init(title: String, handler: @escaping () -> Void) { self.handler = handler; super.init(frame: .zero); self.title = title; bezelStyle = .rounded; target = self; action = #selector(clicked) }
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    @objc func clicked() { handler() }
}
