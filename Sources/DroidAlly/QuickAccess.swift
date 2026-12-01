import AppKit
import DroidAllyCore

@MainActor final class QuickAccessController {
    enum Target: String, CaseIterable { case control, app, screen
        var title: String { switch self { case .control: return "DroidAlly control app"; case .app: return "Specific Android app"; case .screen: return "Current device screen" } }
    }
    private weak var launcher: LauncherController?
    private let hotKey = QuickAccessHotKey()
    private var editGeneration = UUID()
    private var pollTimer: Timer?
    private var connectedAdmission = false
    private var task: Task<Void, Never>?
    var message = ""
    private(set) var shortcutIssue: String?
    var isOpening: Bool { task != nil }
    static let openingMessage = "Opening Quick Access…"
    private(set) var preferences = QuickOpenPreferences()
    private var saveTask: Task<Void, Never>?
    private var backgroundServiceTask: Task<Void, Never>?
    private var saveAttempt: UUID?
    private(set) var persistenceIssue: String?
    var isSaving: Bool { saveAttempt != nil }
    private(set) var checkingBackgroundService = false
    var enabled: Bool { get { preferences.enabled } set { preferences.enabled = newValue; editGeneration = UUID() } }
    var target: Target { get { Target(rawValue: preferences.target) ?? .control } set { preferences.target = newValue.rawValue; editGeneration = UUID() } }
    var serial: String? { preferences.serial }
    var package: String? { preferences.package }
    var appName: String { preferences.appName ?? package ?? "No app chosen" }
    var deviceName: String { preferences.deviceName ?? serial ?? "No device chosen" }
    init(launcher: LauncherController) { self.launcher = launcher }
    func load() {
        let generation = editGeneration
        saveTask = Task { [weak self] in
            let loaded = await Task.detached { Result { try QuickOpenPreferences.load() } }.value
            guard let self, self.launcher?.quitting == false, self.editGeneration == generation else { return }
            switch loaded {
            case .success(let value):
                self.preferences = value
                self.configure()
                self.launcher?.settingsWindowController?.refresh()
                let upkeep = Task { [weak self] in
                    guard let self else { return }
                    await self.maintainBackgroundService(for: value, generation: generation)
                }
                self.backgroundServiceTask = upkeep
                await upkeep.value
                self.backgroundServiceTask = nil
            case .failure:
                self.persistenceIssue = "DroidAlly couldn’t read automatic opening settings. Check your choice, then retry saving."
            }
            self.launcher?.settingsWindowController?.refresh()
        }
    }
    private func maintainBackgroundService(for value: QuickOpenPreferences, generation: UUID) async {
        guard value.enabled, CompanionQAScope.current == nil, let launcher, !launcher.isWrapper else { return }
        let hostBundleURL = Bundle.main.bundleURL
        do {
            guard let host = try await Task.detached(priority: .utility, operation: {
                try QuickOpenHost.validateSavedInstallation(value.hostBundlePath, currentBundleURL: hostBundleURL)
            }).value, !Task.isCancelled, editGeneration == generation, !launcher.quitting else { return }
            checkingBackgroundService = true
            launcher.settingsWindowController?.refresh()
            try await DeviceOnboardingAgent.ensureInstalled(hostBundleURL: host, toolchain: launcher.toolchain,
                                                            paths: launcher.managedCatalog.paths, maintaining: value)
        } catch {
            if !Task.isCancelled, editGeneration == generation, !launcher.quitting {
                persistenceIssue = "DroidAlly couldn’t update automatic opening after quit. \(String(error.localizedDescription.prefix(260)))"
            }
        }
        checkingBackgroundService = false
    }
    func persist(confirming confirmation: String? = nil) {
        guard let launcher, !launcher.isWrapper, !launcher.quitting, !enabled || serial != nil else { return }
        let hostBundleURL = Bundle.main.bundleURL
        preferences.hostBundlePath = hostBundleURL.path
        let value = preferences
        let needsBackgroundSetup = value.enabled && CompanionQAScope.current == nil
        let predecessor = saveTask
        backgroundServiceTask?.cancel()
        let attempt = UUID()
        saveAttempt = attempt
        persistenceIssue = nil
        launcher.settingsWindowController?.refresh()
        saveTask = Task { [weak self, weak launcher] in
            await predecessor?.value
            guard let self, self.saveAttempt == attempt else { return }
            let checkedHost: URL
            do {
                checkedHost = try await Task.detached {
                    let host = needsBackgroundSetup ? try QuickOpenHost.validate(path: hostBundleURL.path) : hostBundleURL
                    _ = try QuickOpenPreferences.update(recoveringInvalidFile: true) { $0 = value }
                    return host
                }.value
            } catch {
                self.finishSave(attempt, issue: "DroidAlly couldn’t save automatic opening. \(String(error.localizedDescription.prefix(250)))")
                return
            }
            guard self.saveAttempt == attempt else { return }
            if needsBackgroundSetup, let launcher {
                do {
                    try await DeviceOnboardingAgent.ensureInstalled(hostBundleURL: checkedHost, toolchain: launcher.toolchain, paths: launcher.managedCatalog.paths)
                } catch {
                    self.finishSave(attempt, issue: "Your choice was saved. DroidAlly couldn’t set up automatic opening after quit. \(String(error.localizedDescription.prefix(250)))")
                    return
                }
            }
            self.finishSave(attempt, confirmation: confirmation)
        }
    }
    private func finishSave(_ attempt: UUID, confirmation: String? = nil, issue: String? = nil) {
        guard saveAttempt == attempt else { return }
        saveAttempt = nil
        persistenceIssue = issue
        if let confirmation { message = confirmation }
        launcher?.settingsWindowController?.refresh()
    }
    func configure() {
        task?.cancel()
        pollTimer?.invalidate(); pollTimer = nil
        hotKey.disable()
        shortcutIssue = nil
        connectedAdmission = false
        guard enabled, launcher?.isWrapper == false else { message = "Automatic opening is off. Your saved choice is kept."; return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.enabled, self.launcher?.timer != nil else { return }
                self.launcher?.refreshDevices()
            }
        }
        shortcutIssue = hotKey.enable(handler: { [weak self] in self?.open() })
        if serial == nil { message = "Select a connected device in DroidAlly, then choose Use Selected Device." }
        else { message = "Opens once when the saved device connects and is ready." }
        if shortcutIssue == nil { message += " ⇧⌘D opens Quick Access while DroidAlly is running." }
    }
    func saveSelection() {
        guard let launcher, !launcher.isWrapper, let device = launcher.selectedDevice else { message = "Select a connected device in DroidAlly first."; return }
        if target == .app {
            guard launcher.canLaunchSelectedApp, let app = launcher.selectedApp else { message = "Select an app in Apps, then choose it here."; return }
            preferences.package = app.packageName; preferences.appName = app.name
        } else if serial != device.serial {
            preferences.package = nil; preferences.appName = nil
        }
        editGeneration = UUID()
        preferences.serial = device.serial; preferences.deviceName = device.model.replacingOccurrences(of: "_", with: " ")
        connectedAdmission = false
        persist(confirming: "Saved \(target == .app ? appName : target == .control ? "DroidAlly control app" : "current screen") on \(deviceName).")
    }
    /// A readiness interruption does not steal focus again; a missing/offline
    /// transport re-arms the next explicit connection interval.
    func observe(devices: [AndroidDevice], ready: Set<String>) {
        guard enabled, launcher?.isWrapper == false, let serial else { connectedAdmission = false; return }
        if let host = preferences.hostBundlePath, URL(fileURLWithPath: host).standardizedFileURL.path != Bundle.main.bundleURL.standardizedFileURL.path {
            message = "Automatic opening belongs to another copy of DroidAlly. Save your choice in this copy’s Settings to use it instead."
            launcher?.settingsWindowController?.refresh(); return
        }
        guard let device = devices.first(where: { $0.serial == serial }) else {
            connectedAdmission = false
            message = "Waiting for \(deviceName). Reconnect it to open your saved target."
            launcher?.settingsWindowController?.refresh(); return
        }
        guard device.state == "device" else {
            connectedAdmission = false
            message = device.state == "unauthorized" ? "Allow USB debugging on \(deviceName) to open your saved target." : "Waiting for \(deviceName) (\(device.state)). Reconnect it if needed."
            launcher?.settingsWindowController?.refresh(); return
        }
        guard !connectedAdmission else { return }
        guard ready.contains(serial) else {
            message = "Waiting for Android to finish starting on \(deviceName)."
            launcher?.settingsWindowController?.refresh(); return
        }
        guard task == nil else { return }
        connectedAdmission = true
        open()
    }
    private func showControl() {
        guard let launcher else { return }
        launcher.showWindow(nil); launcher.window?.deminiaturize(nil); launcher.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    private func fail(_ text: String) {
        message = text; showControl(); launcher?.status.stringValue = text
        launcher?.settingsWindowController?.refresh()
    }
    func open(host: URL = Bundle.main.bundleURL) {
        guard enabled, let launcher, !launcher.quitting, !launcher.isWrapper else { return }
        if target == .control { message = "DroidAlly control app brought to front."; showControl(); return }
        guard task == nil else { return }
        guard let serial else { fail("Choose a device for Quick Access in Settings → General."); return }
        let requestedTarget = target, requestedPackage = package, requestedName = appName
        let requestGeneration = editGeneration
        let expectedMirrorID = requestedTarget == .screen ? launcher.sessions.values.first(where: {
            $0.descriptor.device.serial == serial && $0.descriptor.configuration.mirrorDeviceScreen && ($0.state == .running || $0.state == .starting)
        })?.descriptor.id : nil
        task = Task { [weak self, weak launcher] in
            guard let self else { return }
            defer {
                self.task = nil
                launcher?.settingsWindowController?.refresh()
            }
            guard let launcher else { return }
            @MainActor func requestIsCurrent() -> Bool {
                !Task.isCancelled && !launcher.quitting && self.editGeneration == requestGeneration &&
                    self.enabled && self.target == requestedTarget && self.serial == serial
            }
            guard requestIsCurrent() else { return }
            do {
                try AndroidDiscovery.validateSerial(serial)
                let result = try await ProcessRunner.run(launcher.toolchain.adb, arguments: ["devices", "-l"], environment: launcher.toolchain.environment, timeout: 4)
                guard requestIsCurrent() else { return }
                guard let device = AndroidDiscovery.parseDevices(result.output).first(where: { $0.serial == serial }) else { self.fail("\(self.deviceName) is disconnected. Reconnect it, then choose Window → Quick Access to retry."); return }
                guard device.state == "device" else { self.fail(device.state == "unauthorized" ? "Allow USB debugging on \(self.deviceName), then choose Window → Quick Access to retry." : "\(self.deviceName) is \(device.state). Reconnect it, then choose Window → Quick Access to retry."); return }
                let ready = await DeviceReadiness.isReady(device: device, toolchain: launcher.toolchain)
                guard requestIsCurrent() else { return }
                guard ready else { self.fail("\(self.deviceName) is still starting. Wait for Android, then choose Window → Quick Access to retry."); return }
                if requestedTarget == .app {
                    guard let requestedPackage else { self.fail("Choose an Android app in Settings → General."); return }
                    try AndroidDiscovery.validatePackage(requestedPackage)
                    let apps = try await launcher.discovery.applications(device: device)
                    guard requestIsCurrent(), self.package == requestedPackage else { return }
                    guard apps.contains(where: { $0.packageName == requestedPackage }) else { self.fail("\(requestedName) is no longer available on \(self.deviceName). Choose another app in Settings → General."); return }
                    guard launcher.appLaunchTask == nil else { self.fail("Another app is opening. Wait for it to finish, then choose Window → Quick Access to retry."); return }
                    launcher.openApp(device: device, app: AndroidApplication(packageName: requestedPackage, name: requestedName), backend: launcher.backend, host: host, admissionCheck: { [weak self] in
                        guard let self, self.editGeneration == requestGeneration, self.enabled, self.target == .app,
                              self.serial == serial, self.package == requestedPackage else { throw CancellationError() }
                    })
                } else {
                    if let expectedMirrorID, launcher.sessions[expectedMirrorID] == nil { return }
                    if let session = launcher.sessions.values.first(where: { $0.descriptor.device.serial == serial && $0.descriptor.configuration.mirrorDeviceScreen && ($0.state == .running || $0.state == .starting) }), let host = launcher.hosts[session.descriptor.id] {
                        host.showWindow(nil); host.window?.deminiaturize(nil); host.window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return
                    }
                    let config = SessionConfiguration(backend: .native, mirrorDeviceScreen: true)
                    NSApp.activate(ignoringOtherApps: true)
                    let session = await launcher.launch(device: device, app: AndroidApplication(packageName: "com.sloopworks.droidally.screen", name: "\(self.deviceName) — Current Screen"), configuration: config, readinessChecked: true, admissionCheck: { [weak self] in
                        guard let self, self.editGeneration == requestGeneration, self.enabled, self.target == .screen, self.serial == serial else { throw CancellationError() }
                    })
                    guard requestIsCurrent() else { return }
                    if session?.state == .stopped || session?.state == .stopping { return }
                    if session == nil || session?.state == .failed { self.fail("Couldn’t open the device screen. Open Sessions for details, then choose Window → Quick Access to retry.") }

                }
            } catch is CancellationError { }
            catch { guard requestIsCurrent() else { return }; self.fail("Quick Access couldn’t open: \(String(error.localizedDescription.prefix(300))). Choose Window → Quick Access to retry.") }
        }
        launcher.settingsWindowController?.refresh()
    }
    func stop() { task?.cancel(); backgroundServiceTask?.cancel(); pollTimer?.invalidate(); pollTimer = nil; hotKey.disable() }
    func stopAndWait() async {
        stop()
        await task?.value
        await saveTask?.value
    }
}
