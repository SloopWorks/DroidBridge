import AppKit
import DroidAllyCore

@MainActor struct LaunchedDesktopApp {
    let application: NSRunningApplication
    let process: DesktopAppProcess
    let device: AndroidDevice
    let app: AndroidApplication
    let backend: BackendKind
    var snapshot: DesktopAppSessionSnapshot?
    var statusUnavailable = false
    let observedAt = Date()

    mutating func sample(_ read: DesktopAppSessionRead?, at now: Date) {
        if case .snapshot(let current) = read, current.process == process,
           current.serial == device.serial, current.packageName == app.packageName, current.backend == backend {
            let fresh = now.timeIntervalSince(current.updatedAt) < 30
            snapshot = fresh ? current : nil
            statusUnavailable = !fresh
            return
        }
        // A failed read is inconclusive. A successful miss, or an expired
        // last-known snapshot, can no longer support the displayed session.
        if (read == .missing && snapshot != nil) || now.timeIntervalSince(snapshot?.updatedAt ?? observedAt) >= 30 {
            snapshot = nil
            statusUnavailable = true
        }
    }

    var phase: String {
        if statusUnavailable { return "Status unavailable — open app" }
        guard let sessions = snapshot?.sessions, !sessions.isEmpty else { return "Connecting in app window" }
        if sessions.contains(where: { $0.state == .recovering }) { return "Waiting to reconnect" }
        if sessions.contains(where: { $0.state == .failed }) { return "Needs attention — open app" }
        if sessions.contains(where: { $0.state == .running }) { return "Running" }
        if sessions.contains(where: { $0.state == .starting }) { return "Starting" }
        if sessions.contains(where: { $0.state == .stopped }) { return "Session ended — open app" }
        return "Connecting in app window"
    }
    var presentation: String {
        "\(process.owner.pid):\(process.owner.start):\(phase):" + (snapshot?.sessions.map { "\($0.id):\($0.state):\($0.backend?.rawValue ?? "")" }.joined(separator: ",") ?? "")
    }
    var actualBackend: BackendKind { snapshot?.sessions.first(where: { $0.state == .running })?.backend ?? snapshot?.sessions.first?.backend ?? backend }
}

extension LauncherController {
    var visibleLaunchedApps: [LaunchedDesktopApp] {
        let aliases = selectedDevice.map { Set(companion.device(for: $0.serial)?.aliases ?? [$0.serial]) }
        return launchedApps.values.filter { !$0.application.isTerminated && (aliases?.contains($0.device.serial) ?? true) }
            .sorted { $0.app.name.localizedStandardCompare($1.app.name) == .orderedAscending }
    }
    var launchedSessionIDs: Set<String> {
        Set(launchedApps.values.flatMap { $0.snapshot?.sessions.map { $0.id.uuidString.lowercased() } ?? [] })
    }

    func trackAppLaunch(_ application: NSRunningApplication, owner: CompanionBrokerOwner, device: AndroidDevice, app: AndroidApplication, backend: BackendKind) {
        guard let url = application.bundleURL, let identifier = application.bundleIdentifier else { return }
        let process = DesktopAppProcess(owner: owner, bundleURL: url.standardizedFileURL, bundleIdentifier: identifier)
        if launchedApps[owner.pid]?.process != process {
            launchedApps[owner.pid] = LaunchedDesktopApp(application: application, process: process, device: device, app: app, backend: backend)
        }
        startAppSessionMonitoring()
        pollLaunchedApps(); updateSessions()
    }

    func startAppSessionMonitoring() {
        guard !isWrapper else { return }
        if appSessionTimer == nil {
            appSessionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in self?.pollLaunchedApps() }
            }
        }
        pollLaunchedApps()
    }

    func pollLaunchedApps() {
        guard !quitting, appSessionPollTask == nil else { return }
        let oldCount = launchedApps.count
        launchedApps = launchedApps.filter { !$0.value.application.isTerminated && $0.value.process.owner.isAlive }
        if oldCount != launchedApps.count { updateSessions(); pollAudioControls() }
        // After management-app restart, only live AppKit identities supply PIDs.
        // Registry files are presentation, never launch or process authority.
        let live = NSWorkspace.shared.runningApplications.filter { application in
            guard application.processIdentifier != getpid(), let identifier = application.bundleIdentifier else { return false }
            return ["com.sloopworks.droidally.launcher.", "com.sloopworks.droidally.managed.", "com.sloopworks.droidally.wrapper."].contains(where: identifier.hasPrefix)
        }.prefix(256)
        var observed: [DesktopAppProcess: NSRunningApplication] = [:]
        var expected = Set(launchedApps.values.map(\.process))
        for application in live {
            guard let url = application.bundleURL, let identifier = application.bundleIdentifier,
                  let owner = CompanionBrokerOwner.live(application.processIdentifier) else { continue }
            let process = DesktopAppProcess(owner: owner, bundleURL: url.standardizedFileURL, bundleIdentifier: identifier)
            observed[process] = application
            expected.insert(process)
        }
        let store = desktopAppSessionStore
        guard !expected.isEmpty else { return }
        let identities = expected
        appSessionPollTask = Task { [weak self] in
            guard let self else { return }
            defer { self.appSessionPollTask = nil }
            let read = Task.detached { try store.readBatch(expected: identities) }
            let reads = try? await withTaskCancellationHandler(operation: { try await read.value }, onCancel: { read.cancel() })
            guard !self.quitting, !Task.isCancelled else { return }
            var changed = false
            let now = Date()
            for (pid, var tracked) in self.launchedApps where identities.contains(tracked.process) {
                let previous = tracked.presentation
                tracked.sample(reads?[tracked.process], at: now)
                self.launchedApps[pid] = tracked
                changed = changed || tracked.presentation != previous
            }
            for (process, result) in reads ?? [:] {
                let pid = process.owner.pid
                guard self.launchedApps[pid] == nil, let application = observed[process],
                      !application.isTerminated, process.owner.isAlive,
                      case .snapshot(let snapshot) = result, now.timeIntervalSince(snapshot.updatedAt) < 30,
                      self.isOwnedAppSnapshot(snapshot) else { continue }
                let name = snapshot.sessions.first?.name ?? snapshot.packageName
                self.launchedApps[pid] = LaunchedDesktopApp(application: application, process: process,
                    device: AndroidDevice(serial: snapshot.serial, model: self.devices.first(where: { $0.serial == snapshot.serial })?.model ?? snapshot.serial),
                    app: AndroidApplication(packageName: snapshot.packageName, name: name), backend: snapshot.backend, snapshot: snapshot)
                changed = true
            }
            if changed {
                self.updateSessions()
                self.pollAudioControls()
                self.companion.windowController?.refreshLocalSessions()
            }
        }
    }

    private func isOwnedAppSnapshot(_ snapshot: DesktopAppSessionSnapshot) -> Bool {
        let url = snapshot.process.bundleURL, identifier = snapshot.process.bundleIdentifier
        let app = AndroidApplication(packageName: snapshot.packageName, name: snapshot.packageName)
        let device = AndroidDevice(serial: snapshot.serial, model: snapshot.serial)
        if identifier == MacAppWrapper.onDemandIdentifier(device: device, application: app, backend: snapshot.backend) {
            return url.deletingLastPathComponent().standardizedFileURL.path == AppLaunchResolver.directory(device: device, app: app, backend: snapshot.backend).standardizedFileURL.path
        }
        let manual = CompanionQAScope.current?.root.appendingPathComponent("ManualApps") ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/DroidAlly Apps")
        if identifier == "com.sloopworks.droidally.wrapper." + snapshot.packageName { return url.deletingLastPathComponent().standardizedFileURL.path == manual.standardizedFileURL.path }
        if identifier == ManagedAppCatalog.bundleIdentifier(serial: snapshot.serial, packageName: snapshot.packageName) {
            return [managedCatalog.paths.activeRoot, managedCatalog.paths.privateRoot].contains { url.path.hasPrefix($0.standardizedFileURL.path + "/") }
        }
        return false
    }

    private func launchedAppForAction(_ target: DesktopAppProcess) -> LaunchedDesktopApp? {
        guard !quitting else { return nil }
        guard let tracked = launchedApps[target.owner.pid], tracked.process == target,
              target.owner.isAlive, !tracked.application.isTerminated,
              tracked.application.processIdentifier == target.owner.pid,
              tracked.application.bundleURL?.standardizedFileURL.path == target.bundleURL.standardizedFileURL.path,
              tracked.application.bundleIdentifier == target.bundleIdentifier else {
            status.stringValue = "This Mac app session changed. Use its current card in Sessions or reopen it from Apps."
            return nil
        }
        return tracked
    }

    func focusLaunchedApp(_ target: DesktopAppProcess) {
        Task { [weak self] in
            // Sessions can replace a row at the same PID before this task runs.
            guard let self, self.launchedAppForAction(target) != nil else { return }
            let canReopen = await AppLaunchResolver.canReopenRunningWrapper(target.bundleURL, identifier: target.bundleIdentifier, host: Bundle.main.bundleURL)
            guard !self.quitting else { return }
            guard let tracked = self.launchedAppForAction(target) else {
                if !canReopen { self.status.stringValue = AppLaunchResolver.wrapperUpdateGuidance(target.bundleIdentifier) }
                return
            }
            guard !self.runningAppLaunches().contains(where: { $0.identifier == target.bundleIdentifier && $0.url.standardizedFileURL.path != target.bundleURL.standardizedFileURL.path }) else {
                self.status.stringValue = "Another copy of \(tracked.app.name) is running. Quit that copy before reopening this app."
                return
            }
            if !canReopen {
                let shown = target.owner.isAlive && tracked.application.activate(options: .activateAllWindows)
                let guidance = AppLaunchResolver.wrapperUpdateGuidance(target.bundleIdentifier)
                self.status.stringValue = (shown ? "This Mac app needs the current DroidAlly runtime. "
                    : "Couldn’t bring this Mac app forward. It needs the current DroidAlly runtime. ") + guidance
                return
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = false
            if let scope = CompanionQAScope.current {
                configuration.arguments = ["--companion-qa-root", scope.root.path, "--serial", tracked.device.serial] + DesktopUsage.shared.wrapperArguments
            }
            do {
                let opened = try await NSWorkspace.shared.openApplication(at: target.bundleURL, configuration: configuration)
                guard !self.quitting else { return }
                guard opened.bundleURL?.standardizedFileURL.path == target.bundleURL.standardizedFileURL.path,
                      opened.bundleIdentifier == target.bundleIdentifier else {
                    self.status.stringValue = "macOS opened a different copy of \(tracked.app.name). Quit that copy and try Open App again."
                    return
                }
            } catch {
                guard !self.quitting else { return }
                self.status.stringValue = "Couldn’t open \(tracked.app.name). \(error.localizedDescription) Use Apps to try reopening it."
            }
        }
    }

    func closeLaunchedApp(_ target: DesktopAppProcess) {
        guard let tracked = launchedAppForAction(target) else { return }
        if tracked.application.terminate() {
            status.stringValue = "Asked \(tracked.app.name) to close."
        } else {
            status.stringValue = "Couldn’t close \(tracked.app.name). Switch to that Mac app and choose Quit."
        }
    }

    /// The local snapshot is presentation only, independent of companion pairing.
    /// Serialize/coalesce writes so late state callbacks cannot reorder them.
    func publishWrapperSessions() {
        guard isWrapper, !quitting, Bundle.main.bundleURL.pathExtension == "app" else { return }
        wrapperSessionDirty = true
        guard wrapperSessionTask == nil else { return }
        wrapperSessionTask = Task { [weak self] in
            guard let self else { return }
            defer { self.wrapperSessionTask = nil }
            while self.wrapperSessionDirty, !self.quitting {
                self.wrapperSessionDirty = false
                let options = self.launchOptions()
                guard let serial = options["serial"], let package = options["package"],
                      let identifier = Bundle.main.bundleIdentifier, let owner = CompanionBrokerOwner.live(getpid()) else { return }
                let process = DesktopAppProcess(owner: owner, bundleURL: Bundle.main.bundleURL.standardizedFileURL, bundleIdentifier: identifier)
                let backend = BackendKind(rawValue: options["backend"] ?? "native") ?? .native
                let rows = self.sessions.values.filter { $0.descriptor.device.serial == serial && $0.descriptor.application.packageName == package }.prefix(32).map { session in
                    let state = self.sessionStates[session.descriptor.id] == "disconnected" ? DesktopAppSession.State.recovering : (DesktopAppSession.State(rawValue: session.state.rawValue) ?? .failed)
                    let name = String(session.descriptor.application.name.filter { !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }.prefix(128))
                    return DesktopAppSession(id: session.descriptor.id, name: name.isEmpty ? String(package.prefix(128)) : name, state: state, backend: session.descriptor.configuration.backend)
                }
                let producer = self.wrapperSessionProducer, store = self.desktopAppSessionStore
                do {
                    let published = try await Task.detached {
                        let current = try producer ?? store.begin(process: process, serial: serial, packageName: package, backend: backend)
                        _ = try store.publish(current, sessions: rows)
                        return current
                    }.value
                    self.wrapperSessionProducer = published
                } catch { return } // Optional presentation must never gate video.
            }
        }
    }
}
