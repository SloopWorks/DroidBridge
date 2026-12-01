import AppKit
import Darwin
import DroidAllyCore

struct DeviceOnboardingProgress {
    var total = 0, completed = 0, created = 0, current = 0, running = 0, failed = 0
    var active: [String] = []
    var cancelled = false
    var message = "Ready to add all launchable apps from the selected device."
    var summary: String { "\(completed)/\(total) · \(created) added · \(current) current · \(running) running/skipped · \(failed) errors. " + message }
}

/// A durable admission lease, not a long-held filesystem lock. Expensive icon,
/// copy and signing work runs after the short metadata critical section exits.
struct DeviceOnboardingLease: Sendable {
    private struct Owner: Codable, Sendable {
        let pid: Int32
        let token: UUID
        let birth: UInt64?

        var isAlive: Bool {
            if let birth { return CompanionBrokerOwner(pid: pid, start: birth).isAlive }
            // Older builds record a PID and token. Preserve their claim as
            // long as the process might still exist.
            return kill(pid, 0) == 0 || errno == EPERM
        }
    }

    private let url: URL
    private let record: Owner

    @MainActor static func withLease<Value>(root: URL, _ operation: () async throws -> Value) async throws -> Value {
        let worker = Task.detached(priority: .userInitiated) { try acquire(root: root) }
        let lease = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        let result: Result<Value, Error>
        do {
            try Task.checkCancellation()
            result = .success(try await operation())
        } catch { result = .failure(error) }
        await lease.release()
        return try result.get()
    }

    private static func acquire(root: URL) throws -> Self {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("onboarding-owner.json")
        guard let process = CompanionBrokerOwner.live(getpid()) else {
            throw BridgeError.message("DroidAlly couldn’t verify this Mac process. Quit and reopen DroidAlly before retrying.")
        }
        let lease = Self(url: url, record: Owner(pid: process.pid, token: UUID(), birth: process.start))
        try lease.locked(timeout: 0.1) {
            if let owner = try readOwner(url), owner.isAlive {
                throw BridgeError.message("Another DroidAlly window is already updating Mac apps. Wait for that update to finish.")
            }
            try Task.checkCancellation()
            try JSONEncoder().encode(lease.record).write(to: url, options: .atomic)
        }
        return lease
    }

    private func release() async {
        // Release is mandatory even when the AppKit task was cancelled. Only
        // the token from this exact acquisition may be removed.
        await Task.detached(priority: .utility) {
            try? locked(timeout: 0.5) {
                guard try Self.readOwner(url)?.token == record.token else { return }
                try FileManager.default.removeItem(at: url)
            }
        }.value
    }

    private func locked(timeout: TimeInterval, _ body: () throws -> Void) throws {
        let lock = url.appendingPathExtension("lock")
        let fd = open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.unreadable(lock) }
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == geteuid(), metadata.st_mode & 0o022 == 0 else { throw Self.unreadable(lock) }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline, errno == EWOULDBLOCK || errno == EINTR else {
                throw BridgeError.message("Mac app setup is busy. Wait for the other update to finish, then try again.")
            }
            usleep(1_000)
        }
        try body()
    }

    private static func readOwner(_ url: URL) throws -> Owner? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw unreadable(url) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == geteuid(), metadata.st_mode & 0o022 == 0, metadata.st_size <= 4096,
              let data = try file.read(upToCount: 4097), data.count <= 4096,
              let owner = try? JSONDecoder().decode(Owner.self, from: data), owner.pid > 1 else { throw unreadable(url) }
        return owner
    }

    private static func unreadable(_ url: URL) -> BridgeError {
        .message("DroidAlly couldn’t verify \(url.lastPathComponent). Quit DroidAlly and its Android app windows first. If the problem persists, move that file aside in Finder, then reopen DroidAlly.\n\(url.deletingLastPathComponent().path)")
    }
}

@MainActor final class DeviceOnboardingController {
    private static let cancelledCohortMessage = "Cancelled. Choose Add All Device Apps again to resume. Completed Mac apps are preserved."

    let toolchain: Toolchain
    let catalog: ManagedAppCatalog
    let hostBundleURL: URL
    var onProgress: ((DeviceOnboardingProgress) -> Void)?
    private(set) var progress = DeviceOnboardingProgress()
    private(set) var isRunning = false
    private(set) var capturedSerial: String?
    private(set) var failures: [String] = []
    private(set) var omittedFailures = 0
    private var cohort: Task<Void,Never>?
    private var cancelled = false
    private var applications: [AndroidApplication] = []
    private var cursor = 0
    private var active: [String:String] = [:]
    init(toolchain: Toolchain, catalog: ManagedAppCatalog = ManagedAppCatalog(), hostBundleURL: URL = Bundle.main.bundleURL) {
        self.toolchain=toolchain; self.catalog=catalog; self.hostBundleURL=hostBundleURL
    }
    func begin(device: AndroidDevice, applications: [AndroidApplication], backend: BackendKind) throws {
        guard !isRunning else { throw BridgeError.message("Device app onboarding is already running") }
        var seen = Set<String>()
        self.applications = applications.filter { seen.insert($0.packageName).inserted }
        cursor=0; cancelled=false; isRunning=true; active.removeAll(); failures.removeAll(); omittedFailures=0; capturedSerial=device.serial
        progress=DeviceOnboardingProgress(); progress.total=self.applications.count
        progress.message="Checking Mac app setup…"; publish()
        cohort = Task { [self] in
            defer { isRunning=false; active.removeAll(); publish() }
            do {
                try await DeviceOnboardingLease.withLease(root: catalog.paths.privateRoot) {
                    guard try await DroidAllyPreferences.loadOffMain().bulkWrapperOnboardingEnabled else {
                        throw BridgeError.message("Enable device apps in Spotlight in Settings, then choose Add All Device Apps again.")
                    }
                    try Task.checkCancellation()
                    progress.message = "Preparing background device availability…"; publish()
                    try await DeviceOnboardingAgent.ensureInstalled(hostBundleURL:hostBundleURL,toolchain:toolchain,paths:catalog.paths)
                    try Task.checkCancellation()
                    let (version, build, existing) = try await Task.detached { [catalog, hostBundleURL] in
                        let info = Bundle(url: hostBundleURL)?.infoDictionary ?? [:]
                        let version = info["CFBundleShortVersionString"] as? String ?? "0.1.2"
                        let build = info["CFBundleVersion"] as? String ?? "3"
                        let records = try catalog.records().filter { $0.deviceSerial == device.serial }
                        return (version, build, Dictionary(records.map { ($0.packageName, $0) }, uniquingKeysWith: { first, _ in first }))
                    }.value
                    await withTaskGroup(of:Void.self) { group in
                        for _ in 0..<2 { group.addTask { await self.worker(device:device,backend:backend,existing:existing,version:version,build:build) } }
                    }
                    if cancelled { throw CancellationError() }
                    try Task.checkCancellation()
                    let monitor = ManagedAvailabilityMonitor(toolchain:toolchain,catalog:catalog)
                    let result = await monitor.cycle()
                    for message in result.messages { retainDetail("Background availability: "+String(message.prefix(600))) }
                    progress.message = cancelled ? Self.cancelledCohortMessage : (result.messages.isEmpty ? "Finished. \(result.pendingRegistrations) Spotlight updates pending in the background." : "Finished with availability warnings. Open Onboarding Details. The background agent will retry.")
                }
            } catch is CancellationError {
                cancelled = true
                progress.message = Self.cancelledCohortMessage
            } catch {
                progress.message = error.localizedDescription
            }
        }
    }
    private func next() async -> AndroidApplication? {
        guard !cancelled, !Task.isCancelled, cursor < applications.count else { return nil }
        guard (try? await DroidAllyPreferences.loadOffMain().bulkWrapperOnboardingEnabled) == true else { cancelled=true;return nil }
        guard !cancelled, !Task.isCancelled, cursor < applications.count else { return nil }
        defer { cursor += 1 }; return applications[cursor]
    }
    private func checkOnboardingEnabled() async throws {
        let enabled = try await DroidAllyPreferences.loadOffMain().bulkWrapperOnboardingEnabled
        guard enabled, !cancelled, !Task.isCancelled else { throw CancellationError() }
    }
    static func runningPaths() async -> Set<String> {
        let urls = NSWorkspace.shared.runningApplications.compactMap(\.bundleURL)
        return await Task.detached(priority: .utility) {
            Set(urls.map { $0.standardizedFileURL.resolvingSymlinksInPath().path })
        }.value
    }
    private func worker(device: AndroidDevice, backend: BackendKind, existing: [String:ManagedAppRecord], version: String, build: String) async {
        let provider = AndroidIconProvider(toolchain:toolchain)
        while let app = await next() {
            active[app.packageName]=app.name; publish()
            var reservation: ManagedAppReservation?
            do {
                let running = await Self.runningPaths()
                try Task.checkCancellation()
                if let record=existing[app.packageName] {
                    if running.contains(record.bundleURL.standardizedFileURL.resolvingSymlinksInPath().path) { progress.running += 1; finish(app); continue }
                    if try await Task.detached(operation: { try self.catalog.isCurrent(record,hostVersion:version,hostBuild:build,backend:record.backend,name:record.name) }).value { progress.current += 1; finish(app); continue }
                }
                let saved=existing[app.packageName]
                let requestedApp=AndroidApplication(packageName:app.packageName,name:saved?.name ?? app.name)
                let requestedBackend=saved?.backend ?? backend
                let claim = try await Task.detached { try self.catalog.reserve(device:device,application:requestedApp,backend:requestedBackend,runningBundlePaths:running,adoptManualWrappers:true) }.value
                reservation=claim
                let icon = try await provider.icon(device:device,application:claim.application)
                try await checkOnboardingEnabled()
                _ = try await MacAppWrapper.createManaged(application:claim.application,device:device,backend:claim.backend,iconPNG:icon,reservation:claim,hostBundleURL:hostBundleURL)
                let nowRunning = await Self.runningPaths()
                try await checkOnboardingEnabled()
                _ = try await Task.detached { try self.catalog.commit(claim,runningBundlePaths:nowRunning) }.value
                reservation=nil; progress.created += 1
            } catch ManagedAppCatalogError.running { progress.running += 1 }
              catch ManagedAppCatalogError.busy { progress.running += 1 }
              catch { if error is CancellationError { cancelled=true } else { progress.failed += 1; retainFailure(app,error.localizedDescription) } }
            if let reservation { try? await Task.detached { try self.catalog.abandon(reservation) }.value }
            finish(app)
        }
    }
    private func retainFailure(_ app: AndroidApplication, _ message: String) {
        let line = "\(app.name) [\(app.packageName)]: \(message.prefix(600))"
        retainDetail(line); progress.message=line
    }
    func recordMaintenanceMessage(_ message:String) {retainDetail(message)}
    func recordCancelledAdmission(applicationCount: Int) {
        guard !isRunning else { return }
        progress = DeviceOnboardingProgress()
        progress.total = applicationCount
        progress.message = "Cancelled before adding any Mac apps. Choose Add All Device Apps to try again."
        capturedSerial = nil
        failures.removeAll()
        omittedFailures = 0
        cancelled = true
        publish()
    }
    private func retainDetail(_ line:String) {
        if failures.count == 100 { failures.removeFirst(); omittedFailures += 1 }
        failures.append(line)
    }
    private func finish(_ app: AndroidApplication) { active.removeValue(forKey:app.packageName); progress.completed += 1; publish() }
    private func publish() { progress.active=Array(active.values).sorted(); progress.cancelled=cancelled; onProgress?(progress) }
    func cancel() {
        guard isRunning else { return }
        cancelled=true; cohort?.cancel(); progress.message = "Cancelling. Waiting for current setup work to finish…"; publish()
    }
    func cancelAndWait() async { cancel(); if let cohort { await cohort.value }; cohort=nil }
}
