import AppKit
import DroidAllyCore
import DroidAllyStreaming

/// Narrow injectable boundary for no-device AppKit verification. Production uses
/// the same device-wide router for native and external video sessions.
@MainActor protocol DeviceAudioRouting: AnyObject {
    var onStatusChange: ((String, DeviceAudioStatus) -> Void)? { get set }
    func reconcile(activeSerials: Set<String>, connectedSerials: Set<String>, snapshot: DeviceAudioPreferences.Snapshot)
    func retry(serial: String)
    func retry(serial: String, expectedRoute: DeviceAudioRoute, beforeRetry: @escaping @Sendable () throws -> Void) async throws
    func status(for serial: String) -> DeviceAudioStatus
    func shutdown() async
}

extension DeviceAudioRouter: DeviceAudioRouting {}

struct AudioPresentation: Equatable {
    let route: DeviceAudioRoute
    let phase: DeviceAudioPhase
    let message: String
    let canRetry: Bool
    let canUsePhone: Bool
    var observedRoute: DeviceAudioRoute?
    var preferenceActivity: String?

    var title: String {
        if let preferenceActivity { return preferenceActivity }
        switch phase {
        case .phone: return route == .phone ? "Phone audio" : "Audio waiting"
        case .starting: return route == .phone ? "Switching to phone…" : "Starting audio…"
        case .ready: return "Mac output initialized"
        case .shared: return "Shared device audio"
        case .failed: return "Audio unavailable"
        }
    }
}

/// Audio settings/failures never admit, stop or change a video session.
@MainActor final class AudioControls {
    typealias Snapshot = DeviceAudioPreferences.Snapshot
    typealias Admission = @Sendable () throws -> Void

    var onChange: ((String?) -> Void)?
    private let router: any DeviceAudioRouting
    private let loadSnapshot: @MainActor () async throws -> Snapshot
    private let saveSnapshot: @MainActor (String, DeviceAudioRoute, @escaping Admission) async throws -> Snapshot
    private var snapshot: Snapshot?
    private var activeSerials = Set<String>()
    private var connectedSerials = Set<String>()
    private var routedSerials = Set<String>()
    private var newSessions = Set<String>()
    private var preferenceError: String?
    private var mutationErrors: [String: String] = [:]
    private var readTask: Task<Void, Never>?
    private var writeTask: Task<Snapshot, Error>?
    private var writingSerial: String?
    private var revision = UUID()
    private var stopped = false

    convenience init(toolchain: Toolchain, router: (any DeviceAudioRouting)? = nil) {
        self.init(router: router ?? DeviceAudioRouter(toolchain: toolchain), loadSnapshot: {
            let worker = Task.detached(priority: .utility) { try DeviceAudioPreferences.loadSnapshot() }
            return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        }, saveSnapshot: { serial, route, beforeCommit in
            let worker = Task.detached(priority: .userInitiated) {
                try DeviceAudioPreferences.saveSnapshot(route, for: serial, beforeCommit: beforeCommit)
            }
            return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        })
    }

    init(router: any DeviceAudioRouting,
         loadSnapshot: @escaping @MainActor () async throws -> Snapshot,
         saveSnapshot: @escaping @MainActor (String, DeviceAudioRoute, @escaping Admission) async throws -> Snapshot) {
        self.router = router
        self.loadSnapshot = loadSnapshot
        self.saveSnapshot = saveSnapshot
        router.onStatusChange = { [weak self] serial, _ in
            guard let self, !self.stopped else { return }
            self.onChange?(serial)
        }
    }

    func reconcile(activeSerials: Set<String>, connectedSerials: Set<String>) {
        guard !stopped else { return }
        let changed = self.activeSerials != activeSerials || self.connectedSerials != connectedSerials
        self.activeSerials = activeSerials
        self.connectedSerials = connectedSerials
        newSessions.formIntersection(activeSerials.intersection(connectedSerials))
        // Stop departed captures immediately. New captures wait for a fresh
        // snapshot so an older Mac choice cannot override Phone.
        let surviving = routedSerials.intersection(activeSerials).intersection(connectedSerials)
        if surviving != routedSerials, let snapshot {
            routedSerials = surviving
            router.reconcile(activeSerials: surviving, connectedSerials: connectedSerials, snapshot: snapshot)
        }
        if changed { onChange?(nil) }
        startPreferenceRead()
    }

    func hasActiveSession(for serial: String) -> Bool { activeSerials.contains(serial) }

    func refreshPreferenceSnapshot() async {
        startPreferenceRead()
        await readTask?.value
    }

    private func startPreferenceRead() {
        guard !stopped, readTask == nil, writeTask == nil else { return }
        let marker = revision
        readTask = Task { [weak self, loadSnapshot] in
            let result: Result<Snapshot, Error>
            do { result = .success(try await loadSnapshot()) }
            catch { result = .failure(error) }
            guard let self else { return }
            self.readTask = nil
            guard !self.stopped, !Task.isCancelled, marker == self.revision else { return }
            switch result {
            case .success(let current):
                let changed = self.snapshot != current || self.preferenceError != nil
                self.accept(current)
                if changed { self.onChange?(nil) }
            case .failure(let error):
                let issue = "Could not read audio settings. \(error.localizedDescription)"
                let changed = self.preferenceError != issue
                self.preferenceError = issue
                self.routedSerials.removeAll()
                if let snapshot = self.snapshot {
                    self.router.reconcile(activeSerials: [], connectedSerials: self.connectedSerials, snapshot: snapshot)
                }
                if changed { self.onChange?(nil) }
            }
        }
    }

    private func accept(_ current: Snapshot) {
        snapshot = current
        preferenceError = nil
        routedSerials = activeSerials.intersection(connectedSerials)
        router.reconcile(activeSerials: routedSerials, connectedSerials: connectedSerials, snapshot: current)
        let launches = newSessions
        newSessions.removeAll()
        for serial in launches where routedSerials.contains(serial) && current.route(for: serial) != .phone {
            let previous = router.status(for: serial)
            if previous.phase == .phone || previous.phase == .failed { router.retry(serial: serial) }
        }
    }

    func sessionStarted(serial: String) {
        guard !stopped, activeSerials.contains(serial), connectedSerials.contains(serial) else { return }
        // A deliberate app launch gets one attempt after the next fresh read.
        newSessions.insert(serial)
        startPreferenceRead()
    }

    func preferenceActionBlocker(for serial: String?) -> String? {
        if stopped { return "DroidAlly is closing." }
        if let writingSerial {
            return writingSerial == serial ? "Saving this device’s audio settings…" : "Saving audio settings for another device…"
        }
        return snapshot == nil && preferenceError == nil ? "Reading audio settings…" : nil
    }

    func setRoute(_ route: DeviceAudioRoute, serial: String, beforeCommit: @escaping Admission = {}) async throws {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        try AndroidDiscovery.validateSerial(serial)
        guard writeTask == nil else {
            throw CompanionBoundaryError("audio_settings_busy", "DroidAlly is saving another audio setting. Try again when it finishes.", retryable: true)
        }
        try beforeCommit()
        revision = UUID()
        writingSerial = serial
        mutationErrors.removeValue(forKey: serial)
        let work = Task { [saveSnapshot] in
            try await saveSnapshot(serial, route) {
                try Task.checkCancellation()
                try beforeCommit()
            }
        }
        writeTask = work
        onChange?(nil)
        defer {
            writeTask = nil
            writingSerial = nil
            if !stopped { onChange?(nil) }
        }
        do {
            let committed = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
            if !stopped { accept(committed) }
        } catch {
            if !stopped, !(error is CancellationError) {
                mutationErrors[serial] = "Could not save this device’s audio route. \(error.localizedDescription)"
            }
            throw error
        }
    }

    func retry(serial: String, expectedRoute: DeviceAudioRoute, beforeRetry: @escaping Admission = {}) async throws {
        guard !stopped else { throw CancellationError() }
        await refreshPreferenceSnapshot()
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        if let issue = preferenceActionBlocker(for: serial) ?? preferenceError {
            throw CompanionBoundaryError("audio_settings_unavailable", issue, retryable: true)
        }
        guard let current = snapshot, current.route(for: serial) == expectedRoute, expectedRoute != .phone else {
            throw CompanionBoundaryError("audio_route_changed", "The audio route changed. Choose the desired route before retrying.")
        }
        try beforeRetry()
        try await router.retry(serial: serial, expectedRoute: expectedRoute, beforeRetry: beforeRetry)
        guard !stopped else { return }
        mutationErrors.removeValue(forKey: serial)
        onChange?(serial)
    }

    func presentation(for serial: String?) -> AudioPresentation {
        guard let serial else {
            return AudioPresentation(route: .mac, phase: .phone,
                message: "Select a device to choose its audio output.", canRetry: false, canUsePhone: false)
        }
        let route = snapshot?.route(for: serial) ?? .phone
        if let activity = preferenceActionBlocker(for: serial) {
            return AudioPresentation(route: route, phase: .starting,
                message: writingSerial == nil ? "DroidAlly is checking the saved route." : "The previous route stays selected until the save finishes.",
                canRetry: false, canUsePhone: false, preferenceActivity: activity)
        }
        let capacityFallback = snapshot?.routes[serial] == nil && (snapshot?.occupiedDeviceCount ?? 0) >= DroidAllyPreferences.maximumAudioDevices
        let connected = connectedSerials.contains(serial)
        if let error = mutationErrors[serial] {
            return AudioPresentation(route: route, phase: .failed,
                message: error + " Choose the route again to retry the save.", canRetry: false, canUsePhone: route != .phone,
                preferenceActivity: "Couldn’t save audio settings")
        }
        if let error = preferenceError {
            return AudioPresentation(route: route, phase: .failed,
                message: error + " Video sessions continue independently.", canRetry: true, canUsePhone: route != .phone)
        }
        if capacityFallback {
            let current = router.status(for: serial)
            let explanation = "Audio settings already contain \(DroidAllyPreferences.maximumAudioDevices) devices. Phone routing is requested without adding a saved preference. Mac capture will not start for this device."
            if current.phase == .failed {
                return AudioPresentation(route: .phone, phase: .failed,
                    message: explanation + " " + current.message, canRetry: true, canUsePhone: false)
            }
            let applying = current.route != .phone || current.phase == .starting || current.phase == .shared
            return AudioPresentation(route: .phone, phase: applying ? .starting : .phone,
                message: explanation + (applying ? " Releasing the previous device-wide Mac audio route; changes may take a moment." : " Audio follows Android’s normal output."), canRetry: false, canUsePhone: false,
                observedRoute: connected && !applying ? .phone : nil)
        }
        if route == .phone {
            let current = router.status(for: serial)
            if current.phase == .failed {
                return AudioPresentation(route: route, phase: .failed,
                    message: current.message + " Video sessions continue independently.", canRetry: true, canUsePhone: false)
            }
            let applying = current.route != .phone || current.phase == .starting || current.phase == .shared
            return AudioPresentation(route: route, phase: applying ? .starting : .phone,
                message: applying ? "Phone selected. Releasing the device-wide Mac audio route; changes may take a moment." : "Phone route selected. Audio follows Android’s normal output.", canRetry: false, canUsePhone: false,
                observedRoute: connected && !applying ? .phone : nil)
        }
        guard connected else {
            return AudioPresentation(route: route, phase: .phone,
                message: "Waiting for this device to connect and finish starting.", canRetry: false, canUsePhone: true)
        }
        guard activeSerials.contains(serial) else {
            return AudioPresentation(route: route, phase: .phone,
                message: "\(route == .macAndPhone ? "Mac + Phone" : "Mac") selected. Audio starts when an app is running.", canRetry: false, canUsePhone: true)
        }
        let current = router.status(for: serial)
        if current.route != route {
            return AudioPresentation(route: route, phase: .starting,
                message: "Updating the device-wide audio route. Another DroidAlly process may still be releasing the previous route.", canRetry: false, canUsePhone: true)
        }
        return AudioPresentation(route: route, phase: current.phase, message: current.message,
            canRetry: current.phase == .failed, canUsePhone: current.phase == .failed,
            observedRoute: [.ready, .shared].contains(current.phase) ? current.route : nil)
    }

    func shutdown() async {
        guard !stopped else { return }
        stopped = true
        router.onStatusChange = nil
        readTask?.cancel()
        writeTask?.cancel()
        await router.shutdown()
        await readTask?.value
        _ = try? await writeTask?.value
        activeSerials.removeAll()
        connectedSerials.removeAll()
    }
}

extension LauncherController {
    /// A menu follows the focused native session, then a wrapper's immutable
    /// identity. Sidebar actions always use the explicitly selected device.
    func deviceForControlsMenu() -> AndroidDevice? {
        if let keyWindow = NSApp.keyWindow, let focused = hosts.values.first(where: { $0.window === keyWindow }) {
            return focused.session.descriptor.device
        }
        if isWrapper, let serial = preferredSerial {
            return devices.first(where: { $0.serial == serial })
                ?? sessions.values.first(where: { $0.descriptor.device.serial == serial })?.descriptor.device
                ?? AndroidDevice(serial: serial, model: "Android device")
        }
        return selectedDevice
    }

    func pollAudioControls(newSessionSerial: String? = nil) {
        guard !quitting else { return }
        var active = Set(sessions.values.filter { $0.state == .running && sessionStates[$0.descriptor.id] != "disconnected" }.map { $0.descriptor.device.serial })
        // Main's phone dashboard also controls independent wrappers. Their
        // broker-verified running sessions participate in the same device-wide
        // shared audio lease; no new connection or phone authority is inferred.
        if !isWrapper {
            active.formUnion(companion.sessionSnapshot.filter { $0["phase"]?.string == "running" }.compactMap { $0["serial"]?.string }.filter { readySerials.contains($0) })
            for app in launchedApps.values {
                guard !app.application.isTerminated, app.process.owner.isAlive,
                      readySerials.contains(app.device.serial), let snapshot = app.snapshot,
                      Date().timeIntervalSince(snapshot.updatedAt) < 30,
                      snapshot.sessions.contains(where: { $0.state == .running }) else { continue }
                active.insert(app.device.serial)
            }
        }
        audioControls.reconcile(activeSerials: active, connectedSerials: readySerials)
        if let newSessionSerial { audioControls.sessionStarted(serial: newSessionSerial) }
    }

    @objc func audioRouteChanged(_ sender: NSPopUpButton) {
        guard let value = sender.selectedItem?.representedObject as? String,
              let route = DeviceAudioRoute(rawValue: value) else { return }
        setAudioRoute(route, presentedSerial: launcherUI?.displayedAudioSerial, device: selectedDevice)
    }

    func setAudioRoute(_ route: DeviceAudioRoute, presentedSerial: String?, device: AndroidDevice?) {
        guard !quitting, let device, presentedSerial == device.serial else {
            updateAudioPresentation()
            return
        }
        if let blocker = audioControls.preferenceActionBlocker(for: device.serial) ?? (route != .phone ? liveDeviceControlBlocker(for: device) : nil) {
            status.stringValue = blocker
            updateAudioPresentation()
            return
        }
        // AppKit selects the clicked item before delivering the action. Keep
        // showing the accepted route while the worker saves the new choice.
        updateAudioPresentation()
        Task { [weak self] in
            guard let self, !self.quitting else { return }
            if route != .phone, let blocker = self.liveDeviceControlBlocker(for: device) {
                self.status.stringValue = blocker
                return
            }
            do {
                if route != .phone, BetaAccessPackagedPolicy.requiresActivation {
                    try await self.betaAccess.requireAccess()
                    guard !self.quitting, self.liveDeviceControlBlocker(for: device) == nil else { return }
                }
                try await self.audioControls.setRoute(route, serial: device.serial)
                if !self.quitting, self.status.stringValue.hasPrefix("Audio settings could not be saved.") {
                    self.status.stringValue = "Audio route saved."
                }
            } catch is CancellationError {
                return
            } catch {
                guard !self.quitting, self.deviceForControlsMenu()?.serial == device.serial else { return }
                self.status.stringValue = "Audio settings could not be saved. \(error.localizedDescription)"
            }
        }
    }

    func retryAudio(presentedSerial: String?, device: AndroidDevice?) {
        guard let device, presentedSerial == device.serial, liveDeviceControlBlocker(for: device) == nil else { return }
        let current = audioControls.presentation(for: device.serial)
        guard current.canRetry else { return }
        Task { [weak self] in
            guard let self, self.liveDeviceControlBlocker(for: device) == nil else { return }
            if current.route == .phone {
                await self.audioControls.refreshPreferenceSnapshot()
                return
            }
            do {
                if BetaAccessPackagedPolicy.requiresActivation {
                    try await self.betaAccess.requireAccess()
                    guard !self.quitting, self.liveDeviceControlBlocker(for: device) == nil else { return }
                }
                try await self.audioControls.retry(serial: device.serial, expectedRoute: current.route)
            }
            catch is CancellationError { return }
            catch {
                guard !self.quitting, self.deviceForControlsMenu()?.serial == device.serial else { return }
                self.status.stringValue = "Couldn’t retry audio. \(error.localizedDescription)"
            }
        }
    }

    @objc func retrySelectedAudio() {
        retryAudio(presentedSerial: launcherUI?.displayedAudioSerial, device: selectedDevice)
    }

    @objc func usePhoneAudio() {
        setAudioRoute(.phone, presentedSerial: launcherUI?.displayedAudioSerial, device: selectedDevice)
    }

    func updateAudioPresentation() {
        guard let launcherUI, !quitting else { return }
        let device = selectedDevice, presentation = audioControls.presentation(for: device?.serial)
        let blocker = liveDeviceControlBlocker(for: device)
        let preferenceBlocker = audioControls.preferenceActionBlocker(for: device?.serial)
        launcherUI.displayedAudioSerial = device?.serial
        for item in audioRoutePicker.itemArray {
            item.state = (item.representedObject as? String) == presentation.route.rawValue ? .on : .off
            item.isEnabled = device != nil && preferenceBlocker == nil && (blocker == nil || (item.representedObject as? String) == DeviceAudioRoute.phone.rawValue)
        }
        if let item = audioRoutePicker.itemArray.first(where: { ($0.representedObject as? String) == presentation.route.rawValue }) { audioRoutePicker.select(item) }
        audioRoutePicker.isEnabled = device != nil && preferenceBlocker == nil
        let routeHelp = preferenceBlocker ?? blocker
        audioRoutePicker.toolTip = routeHelp
        audioRoutePicker.setAccessibilityHelp(routeHelp)
        audioStatus.stringValue = presentation.title + "\n" + presentation.message
        if device != nil, let blocker { audioStatus.stringValue += "\n" + blocker }
        audioStatus.toolTip = audioStatus.stringValue
        audioRetry.isEnabled = presentation.canRetry && routeHelp == nil
        audioRetry.toolTip = routeHelp
        audioUsePhone.isEnabled = presentation.canUsePhone && device != nil
        audioRetry.isHidden = !presentation.canRetry
        audioUsePhone.isHidden = !presentation.canUsePhone || presentation.phase != .failed
    }
}
