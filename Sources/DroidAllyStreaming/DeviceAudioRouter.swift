import Foundation
import CryptoKit
import CoreAudio
import Darwin
import DroidAllyCore

/// One device-wide player, independent of video backend. The supervisor owns the
/// advisory lock so a GUI crash cannot admit a successor before audio teardown.
@MainActor public final class DeviceAudioRouter {
    public var onStatusChange: ((String,DeviceAudioStatus)->Void)?
    private let toolchain: Toolchain
    private let directory: URL
    private let supervisor: String
    private let outputAvailable: () -> Bool
    private let startupTimeout: TimeInterval
    private let preferencesURL: URL
    private let preferencePaths: ManagedAppsPaths
    private var active:Set<String>=[], connected:Set<String>=[]
    private var routes:[String:DeviceAudioRoute]=[:], statuses:[String:DeviceAudioStatus]=[:]
    private var occupiedDeviceCount = 0
    private var preferences: DeviceAudioPreferences.Snapshot?
    private var appliedControls: [String: RouteControl] = [:]
    private var pendingControls: Set<String> = []
    private var pendingRetries: [String: RouteControl] = [:]
    private var controlTask: Task<Void, Never>?
    private var explicitRetries: [String: Task<Void, Error>] = [:]
    private var tasks:[String:Task<Void,Never>]=[:], revisions:[String:Int]=[:]
    private var closing=false

    public convenience init(toolchain:Toolchain) {
        self.init(toolchain:toolchain,directory:CompanionQAScope.current?.audioDirectory ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/DroidAlly/AudioRoutes.noindex"),supervisor:Self.defaultSupervisor(),outputAvailable:Self.hasOutputDevice)
    }
    // Injectable paths/output check support isolated executable lifecycle tests.
    public init(toolchain:Toolchain,directory:URL,supervisor:String,outputAvailable:@escaping ()->Bool,startupTimeout:TimeInterval=20,
                preferencesURL: URL = DeviceAudioPreferences.defaultURL, preferencePaths: ManagedAppsPaths = .userDefault) {
        self.toolchain=toolchain; self.directory=directory; self.supervisor=supervisor
        self.outputAvailable=outputAvailable; self.startupTimeout=startupTimeout
        self.preferencesURL = preferencesURL; self.preferencePaths = preferencePaths
    }
    public func status(for serial:String)->DeviceAudioStatus {
        let route = route(for: serial)
        if preferences != nil, route == .phone, connected.contains(serial), appliedControls[serial] == nil,
           !(statuses[serial]?.route == .phone && statuses[serial]?.phase == .failed) {
            return DeviceAudioStatus(route: .phone, phase: .starting, message: "Checking for a device-wide audio owner…")
        }
        return statuses[serial] ?? DeviceAudioStatus(route:route,phase:.phone,message:"Audio starts when an Android app is running. Routing applies to the whole device.")
    }
    public func reconcile(activeSerials:Set<String>,connectedSerials:Set<String>,routes:[String:DeviceAudioRoute]) {
        guard !closing else {return}
        let requests=Set(self.routes.keys).union(routes.keys).union(activeSerials)
        let count = DeviceAudioPreferences.capacityCount(routes, paths: preferencePaths)
        applyRoutes(routes, count: count, active: activeSerials, connected: connectedSerials, requests: requests)
        for serial in requests {
            let route = route(for: serial)
            do {
                let control = RouteControl(key: try CanonicalAliasAdmission.audioKey(for: serial, paths: preferencePaths), route: route)
                try Self.updateControl(control, directory: directory, retry: false)
                if route == .phone && tasks[serial] == nil { publishPhoneStatus(serial, key: control.key) }
                startIfNeeded(serial)
            } catch { set(serial, route, .failed, "Cannot update device audio request: \(error.localizedDescription)") }
        }
    }

    public func reconcile(activeSerials: Set<String>, connectedSerials: Set<String>, snapshot: DeviceAudioPreferences.Snapshot) {
        guard !closing else { return }
        let previous = preferences
        let requested = Set(activeSerials.intersection(connectedSerials)).union(connectedSerials.filter { snapshot.route(for: $0) == .phone })
        let changed = previous.flatMap { prior in
            prior == snapshot ? nil : Set(prior.routes.keys).union(snapshot.routes.keys).filter { prior.route(for: $0) != snapshot.route(for: $0) }
        } ?? []
        let relevant = requested.union(changed).union(tasks.keys)
        applyRoutes(snapshot.routes, count: snapshot.occupiedDeviceCount, active: activeSerials,
                    connected: connectedSerials, requests: relevant)
        preferences = snapshot
        if previous != snapshot {
            for (serial, applied) in appliedControls where (try? snapshot.audioKey(for: serial)) != applied.key || snapshot.route(for: serial) != applied.route {
                appliedControls.removeValue(forKey: serial)
                // An alias transfer invalidates capture just as a route change does.
                tasks[serial]?.cancel()
                if activeSerials.contains(serial), connectedSerials.contains(serial) {
                    set(serial, snapshot.route(for: serial), .starting, "Updating device-wide audio routing…")
                }
            }
        }
        appliedControls = appliedControls.filter { requested.contains($0.key) }
        for serial in requested.union(changed) {
            if appliedControls[serial] == nil || snapshot.route(for: serial) == .phone {
                pendingControls.insert(serial)
            }
        }
        drainControls()
    }

    private func applyRoutes(_ routes: [String: DeviceAudioRoute], count: Int, active: Set<String>,
                             connected: Set<String>, requests: Set<String>) {
        for serial in requests where route(for: serial) != Self.effectiveRoute(serial, routes, count) {
            revisions[serial, default: 0] += 1
        }
        self.active = active
        self.connected = connected
        self.routes = routes
        occupiedDeviceCount = count
        for (serial, task) in tasks where !active.contains(serial) || !connected.contains(serial) { task.cancel() }
    }

    public func retry(serial:String) {
        guard !closing else {return}
        if let preferences {
            let route = preferences.route(for: serial)
            guard active.contains(serial), connected.contains(serial), route != .phone,
                  let key = try? preferences.audioKey(for: serial) else { return }
            pendingRetries[serial] = RouteControl(key: key, route: route)
            pendingControls.insert(serial)
            drainControls()
            return
        }
        do {
            let control = RouteControl(key: try CanonicalAliasAdmission.audioKey(for: serial, paths: preferencePaths), route: route(for: serial))
            try Self.updateControl(control, directory: directory, retry: true)
        } catch {set(serial,route(for:serial),.failed,"Cannot submit audio Retry: \(error.localizedDescription)");return}
        revisions[serial,default:0] += 1
        startIfNeeded(serial)
    }

    public func retry(serial: String, expectedRoute: DeviceAudioRoute,
                      beforeRetry: @escaping @Sendable () throws -> Void) async throws {
        try Task.checkCancellation()
        guard !closing else { throw CancellationError() }
        guard explicitRetries[serial] == nil else {
            throw CompanionBoundaryError("audio_retry_busy", "An audio retry for this device is already being submitted.", retryable: true)
        }
        guard let preferences, expectedRoute != .phone, preferences.route(for: serial) == expectedRoute else {
            throw Self.routeChanged()
        }
        let expected = RouteControl(key: try preferences.audioKey(for: serial), route: expectedRoute)
        let directory = self.directory, preferencesURL = self.preferencesURL, paths = preferencePaths
        let work = Task.detached(priority: .userInitiated) {
            try DeviceAudioPreferences.withCurrentSnapshot(url: preferencesURL, paths: paths) { current in
                guard try expected.matches(current, serial: serial) else { throw Self.routeChanged() }
                try Self.updateControl(expected, directory: directory, retry: true, beforeWrite: beforeRetry)
            }
        }
        explicitRetries[serial] = work
        defer { explicitRetries.removeValue(forKey: serial) }
        try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
        guard !closing, let current = self.preferences, (try? expected.matches(current, serial: serial)) == true else { return }
        appliedControls[serial] = expected
        markRetryRequested(serial, route: expectedRoute)
        startIfNeeded(serial)
    }

    private func markRetryRequested(_ serial: String, route: DeviceAudioRoute) {
        revisions[serial, default: 0] += 1
        set(serial, route, .starting, "Retrying device-wide audio…")
    }

    nonisolated private static func routeChanged() -> CompanionBoundaryError {
        CompanionBoundaryError("audio_route_superseded", "The device audio route changed before Retry. Refresh the device audio settings and try again.")
    }

    private struct RouteControl: Hashable, Sendable {
        let key: String
        let route: DeviceAudioRoute

        func matches(_ snapshot: DeviceAudioPreferences.Snapshot, serial: String) throws -> Bool {
            guard snapshot.route(for: serial) == route else { return false }
            return try snapshot.audioKey(for: serial) == key
        }
    }

    private struct ControlRequest: Sendable {
        let serial: String
        let control: RouteControl
        let retry: Bool
    }

    private enum ControlOutcome: Sendable {
        case applied(DeviceAudioStatus?)
        case superseded
        case failed(String)
    }

    private struct ControlUpdate: Sendable {
        let request: ControlRequest
        let outcome: ControlOutcome
    }

    private func drainControls() {
        guard !closing, controlTask == nil, let preferences, !pendingControls.isEmpty else { return }
        let requests = pendingControls, retries = pendingRetries, applied = appliedControls
        pendingControls.removeAll(keepingCapacity: true)
        pendingRetries.removeAll(keepingCapacity: true)
        let directory = self.directory, preferencesURL = self.preferencesURL, paths = preferencePaths
        let work = Task.detached(priority: .utility) {
            Self.prepareControls(requests, retries: retries, snapshot: preferences, applied: applied, directory: directory,
                                 preferencesURL: preferencesURL, paths: paths)
        }
        controlTask = Task { [weak self] in
            let outcomes = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            guard let self else { return }
            self.controlTask = nil
            guard !self.closing, let current = self.preferences else { return }
            for update in outcomes {
                let request = update.request, serial = request.serial, control = request.control
                guard (try? control.matches(current, serial: serial)) == true else { continue }
                switch update.outcome {
                case .applied(let phoneStatus):
                    if self.connected.contains(serial) { self.appliedControls[serial] = control }
                    if request.retry { self.markRetryRequested(serial, route: control.route) }
                    if let phoneStatus, self.tasks[serial] == nil {
                        self.publishPhoneStatus(serial, observed: phoneStatus)
                    }
                    self.startIfNeeded(serial)
                case .superseded:
                    self.appliedControls.removeValue(forKey: serial)
                    self.tasks[serial]?.cancel()
                    self.set(serial, control.route, .phone, "The saved device audio route changed. Waiting for the updated settings.")
                case .failed(let message):
                    self.set(serial, control.route, .failed, "Cannot update device audio request: \(message)")
                }
            }
            self.drainControls()
        }
    }

    nonisolated private static func prepareControls(_ requests: Set<String>, retries: [String: RouteControl],
                                                    snapshot: DeviceAudioPreferences.Snapshot,
                                                    applied: [String: RouteControl], directory: URL,
                                                    preferencesURL: URL, paths: ManagedAppsPaths) -> [ControlUpdate] {
        let plans = requests.compactMap { serial -> ControlRequest? in
            guard let key = try? snapshot.audioKey(for: serial) else { return nil }
            let control = RouteControl(key: key, route: snapshot.route(for: serial))
            return ControlRequest(serial: serial, control: control, retry: retries[serial] == control)
        }
        let writes = plans.filter { $0.retry || applied[$0.serial] != $0.control }
        var outcomes: [String: ControlOutcome] = [:]
        if !writes.isEmpty {
            do {
                try DeviceAudioPreferences.withCurrentSnapshot(url: preferencesURL, paths: paths) { current in
                    for (control, aliases) in Dictionary(grouping: writes, by: \.control) {
                        let valid = aliases.filter { (try? control.matches(current, serial: $0.serial)) == true }
                        for item in aliases { outcomes[item.serial] = .superseded }
                        guard !valid.isEmpty else { continue }
                        let outcome: ControlOutcome
                        do {
                            try updateControl(control, directory: directory, retry: valid.contains(where: \.retry))
                            outcome = .applied(nil)
                        } catch { outcome = .failed(error.localizedDescription) }
                        for item in valid { outcomes[item.serial] = outcome }
                    }
                }
            } catch {
                for plan in writes { outcomes[plan.serial] = .failed(error.localizedDescription) }
            }
        }
        var phoneStates: [RouteControl: DeviceAudioStatus] = [:]
        return plans.map { plan in
            var outcome = outcomes[plan.serial] ?? .applied(nil)
            if case .applied = outcome, plan.control.route == .phone {
                let status = phoneStates[plan.control] ?? phoneAudioStatus(directory: directory, key: plan.control.key)
                phoneStates[plan.control] = status
                outcome = .applied(status)
            }
            return ControlUpdate(request: plan, outcome: outcome)
        }
    }

    public func shutdown() async {
        closing=true; active=[]
        pendingControls.removeAll(); pendingRetries.removeAll(); controlTask?.cancel()
        let retries = Array(explicitRetries.values); retries.forEach { $0.cancel() }
        let pending=Array(tasks.values); pending.forEach {$0.cancel()}
        for task in pending {await task.value}
        for retry in retries { _ = try? await retry.value }
        await controlTask?.value
        tasks.removeAll()
    }
    private func startIfNeeded(_ serial:String) {
        guard tasks[serial]==nil,active.contains(serial),connected.contains(serial),!closing,
              preferences == nil || appliedControls[serial]?.route == route(for: serial) else {return}
        tasks[serial]=Task { [weak self] in
            guard let self else {return}
            await self.run(serial)
            self.tasks[serial]=nil
            if !self.closing && self.active.contains(serial) && self.connected.contains(serial) {self.startIfNeeded(serial)}
        }
    }
    private func set(_ serial:String,_ route:DeviceAudioRoute,_ phase:DeviceAudioPhase,_ message:String) {
        let value=DeviceAudioStatus(route:route,phase:phase,message:message)
        guard statuses[serial] != value else {return}
        statuses[serial]=value; onStatusChange?(serial,value)
    }
    nonisolated private static func effectiveRoute(_ serial:String,_ routes:[String:DeviceAudioRoute],_ count:Int)->DeviceAudioRoute {
        routes[serial] ?? (count >= DroidAllyPreferences.maximumAudioDevices ? .phone : .mac)
    }
    private func route(for serial:String)->DeviceAudioRoute {Self.effectiveRoute(serial,routes,occupiedDeviceCount)}
    private func run(_ serial:String) async {
        var blockedRevision:Int?
        var blockedRetry:String?
        while !Task.isCancelled && active.contains(serial) && connected.contains(serial) && !closing {
            let route=route(for:serial), revision=revisions[serial,default:0]
            guard let key = captureKey(serial) else { break }
            if route == .phone {
                await refreshPhoneStatus(serial, key: key)
            } else if blockedRevision != revision || blockedRetry != retryToken(key) {
                let outcome=await play(serial:serial,key:key,route:route,revision:revision)
                if outcome == .failed {blockedRevision=revision;blockedRetry=retryToken(key)}
                // Lease contention is polled at a bounded cadence, not treated as
                // a crash/restart. Only the lock winner can spawn a client.
            }
            do {try await Task.sleep(nanoseconds:1_000_000_000)} catch {break}
        }
        if !closing {
            if route(for:serial) == .phone {
                if let key = captureKey(serial) { await refreshPhoneStatus(serial, key: key) }
            }
            else {set(serial,route(for:serial),.phone,"Audio stopped; no connected Android app session in this host.")}
        }
    }

    private func captureKey(_ serial: String) -> String? {
        if preferences != nil {
            guard let control = appliedControls[serial], control.route == route(for: serial) else { return nil }
            return control.key
        }
        return try? CanonicalAliasAdmission.audioKey(for: serial, paths: preferencePaths)
    }

    private func captureIsCurrent(_ serial: String, key: String, route: DeviceAudioRoute) async throws -> Bool {
        guard preferences != nil else { return true }
        let expected = RouteControl(key: key, route: route)
        let preferencesURL = self.preferencesURL, paths = preferencePaths
        let work = Task.detached(priority: .utility) {
            try DeviceAudioPreferences.withCurrentSnapshot(url: preferencesURL, paths: paths) {
                try expected.matches($0, serial: serial)
            }
        }
        let current = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
        try Task.checkCancellation()
        return current && !closing && active.contains(serial) && connected.contains(serial)
    }

    private func refreshPhoneStatus(_ serial: String, key: String) async {
        let directory = self.directory
        let status = await Task.detached(priority: .utility) { Self.phoneAudioStatus(directory: directory, key: key) }.value
        guard !closing, route(for: serial) == .phone, captureKey(serial) == key else { return }
        publishPhoneStatus(serial, observed: status)
    }

    private func publishPhoneStatus(_ serial: String, key: String) {
        publishPhoneStatus(serial, observed: Self.phoneAudioStatus(directory: directory, key: key))
    }

    private func publishPhoneStatus(_ serial: String, observed: DeviceAudioStatus) {
        if observed.phase == .phone && routes[serial] == nil && occupiedDeviceCount >= DroidAllyPreferences.maximumAudioDevices {
            set(serial, .phone, .phone, "Phone audio. Audio settings already contain 32 devices; this device cannot start Mac capture until a setting slot is available. Existing settings were preserved.")
        } else {
            set(serial, observed.route, observed.phase, observed.message)
        }
    }

    nonisolated private static func phoneAudioStatus(directory: URL, key: String) -> DeviceAudioStatus {
        do {
            let owner = try ownerReceipt(directory: directory, key: key)
            if owner.busy {
                return DeviceAudioStatus(route: owner.receipt?.route ?? .mac, phase: .shared, message: "Another DroidAlly host is releasing or updating device-wide audio. Phone routing is requested.")
            }
            return DeviceAudioStatus(route: .phone, phase: .phone, message: "Phone audio. No DroidAlly audio owner was active at the last check.")
        } catch {
            return DeviceAudioStatus(route: .phone, phase: .failed, message: "Cannot verify device audio ownership: \(error.localizedDescription)")
        }
    }
    private enum Outcome {case changed, shared, failed}
    private struct FailureReceipt:Codable {let tag:String}
    private struct Control:Codable {let route:DeviceAudioRoute,token:String}
    nonisolated private static func updateControl(_ control: RouteControl, directory: URL, retry: Bool,
                                                  beforeWrite: () throws -> Void = {}) throws {
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let path=directory.appendingPathComponent(control.key+".control.lock")
        let fd=open(path.path,O_CREAT|O_RDWR|O_CLOEXEC|O_NOFOLLOW,0o600)
        guard fd>=0 else {throw BridgeError.message("Cannot open audio request lock")}
        defer {close(fd)}
        var metadata=stat()
        guard fstat(fd,&metadata)==0,metadata.st_mode&S_IFMT==S_IFREG,metadata.st_uid==getuid(),metadata.st_mode&0o777==0o600,flock(fd,LOCK_EX|LOCK_NB)==0 else {throw BridgeError.message("Audio request is busy or has invalid ownership. Try again.")}
        let retryURL = directory.appendingPathComponent(control.key+".retry")
        let prior=(try? Self.readBounded(retryURL,limit:256)).flatMap {try? JSONDecoder().decode(Control.self,from:$0)}
        if !retry,prior?.route == control.route {return}
        let data = try JSONEncoder().encode(Control(route: control.route, token: UUID().uuidString))
        try Task.checkCancellation()
        try beforeWrite()
        try data.write(to: retryURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:retryURL.path)
    }
    private func retryToken(_ key:String)->String {
        let url = directory.appendingPathComponent(key+".retry")
        guard let data=try? Self.readBounded(url,limit:256),let control=try? JSONDecoder().decode(Control.self,from:data) else {return "initial"}
        return control.token
    }
    private struct Receipt:Codable {
        let token:String,ownerPID:Int32,supervisorPID:Int32,route:DeviceAudioRoute,phase:DeviceAudioPhase
    }

    private func showSharedOwner(_ receipt: Receipt?, serial: String, requested: DeviceAudioRoute) {
        guard let receipt, receipt.phase == .ready else {
            set(serial, receipt?.route ?? requested, .starting, "Waiting for the other DroidAlly audio owner to confirm output.")
            return
        }
        let name = receipt.route == .macAndPhone ? "Mac + Phone" : "Mac"
        set(serial, receipt.route, .shared, "Another DroidAlly host initialized \(name) audio. Routing is device-wide.")
    }

    private func play(serial:String,key:String,route:DeviceAudioRoute,revision:Int) async -> Outcome {
        var child:Process?, lease:ScrcpyPortLease?, output:FileHandle?
        var aliasLease:CanonicalAliasLease?
        let token=UUID().uuidString
        let scid=String(format:"%08x",UInt32.random(in:1...0x7fffffff))
        let retry=retryToken(key)
        let failureTag=SHA256.hash(data:Data((route.rawValue+":"+retry).utf8)).map {String(format:"%02x",$0)}.joined()
        let failureURL=directory.appendingPathComponent(key+".failed.json")
        let lock=directory.appendingPathComponent(key+".lock")
        let receiptURL=directory.appendingPathComponent(token+".json")
        let log=directory.appendingPathComponent(token+".log")
        var ownReceipt=false
        var outcome:Outcome = .failed
        var failureMessage:String?
        do {
            if let bytes=try? Self.readBounded(failureURL,limit:4096),let previous=try? JSONDecoder().decode(FailureReceipt.self,from:bytes),previous.tag==failureTag {
                set(serial,route,.failed,"Another DroidAlly audio attempt failed for this route. Video continues. Retry or choose Phone.")
                return .failed
            }
            try AndroidDiscovery.validateSerial(serial)
            aliasLease = try await CanonicalAliasAdmission.acquire(serial:serial, paths: preferencePaths)
            try Task.checkCancellation()
            guard try await captureIsCurrent(serial, key: key, route: route), revisions[serial,default:0] == revision else { return .changed }
            let owner=try Self.ownerReceipt(directory: directory, key: key)
            if owner.busy {
                showSharedOwner(owner.receipt, serial: serial, requested: route)
                return .shared
            }
            guard outputAvailable() else {throw BridgeError.message("No Mac audio output is available. Select an output in System Settings → Sound, then Retry, or choose Phone.")}
            guard FileManager.default.isExecutableFile(atPath:toolchain.audioClient),FileManager.default.isExecutableFile(atPath:supervisor) else {throw BridgeError.message("The DroidAlly audio client or supervisor is unavailable. Reinstall DroidAlly, or choose Phone.")}
            set(serial,route,.starting,"Connecting device-wide audio…")
            let sdk=try await ProcessRunner.run(toolchain.adb,arguments:["-s",serial,"shell","getprop","ro.build.version.sdk"],environment:toolchain.environment,timeout:5)
            guard let api=Int(sdk.output.trimmingCharacters(in:.whitespacesAndNewlines)),api>=33 else {throw BridgeError.message("Device audio routing requires Android 13 or newer. Choose Phone.")}
            try Task.checkCancellation()
            let artifactsDirectory=directory
            try await Task.detached {try DeviceAudioArtifacts.prepare(artifactsDirectory)}.value
            try Task.checkCancellation()
            guard try await captureIsCurrent(serial, key: key, route: route), revisions[serial,default:0]==revision else {return .changed}
            lease=try ScrcpyPortLease.acquire()
            guard let lease else {throw BridgeError.message("No audio transport port available")}
            try Self.writeReceipt(Receipt(token:token,ownerPID:getpid(),supervisorPID:0,route:route,phase:.starting),receiptURL)
            FileManager.default.createFile(atPath:log.path,contents:nil,attributes:[.posixPermissions:0o600])
            output=try FileHandle(forWritingTo:log)
            let process=Process(); child=process
            process.executableURL=URL(fileURLWithPath:supervisor)
            process.arguments=["--parent",String(getpid())] + (aliasLease?.supervisorArguments ?? []) + ["--owner-lock",lock.path,"--owner-token",token,"--failure-file",failureURL.path,"--failure-tag",failureTag,"--terminal-output","1","--adb",toolchain.adb,"--serial",serial,"--forward","tcp:\(lease.port)","--forward-remote","localabstract:scrcpy_\(scid)","--remote","/data/local/tmp/droidally-audio-\(scid).jar","--",toolchain.audioClient]+Self.arguments(serial:serial,route:route,port:lease.port)
            var environment=ProcessInfo.processInfo.environment.merging(toolchain.environment) {$1}
            environment["DROIDALLY_AUDIO_SCID"]=scid
            process.environment=environment
            process.standardInput=lease.inheritedInput; process.standardOutput=output; process.standardError=output
            try process.run()
            try Self.writeReceipt(Receipt(token:token,ownerPID:getpid(),supervisorPID:process.processIdentifier,route:route,phase:.starting),receiptURL)
            let deadline=ProcessInfo.processInfo.systemUptime+startupTimeout
            var ready=false
            while !Task.isCancelled && !closing && active.contains(serial) && connected.contains(serial) && revisions[serial,default:0]==revision {
                let text=try await Self.readLog(log)
                try Task.checkCancellation()
                guard !closing,active.contains(serial),connected.contains(serial),revisions[serial,default:0]==revision else {break}
                if text.contains("\"event\":\"supervisor_failure_latched\"") {throw BridgeError.message("A previous device audio attempt failed. Retry or choose Phone.")}
                if text.contains("\"event\":\"supervisor_owner_busy\"") {
                    let other=(try? Self.ownerReceipt(directory: directory, key: key))?.receipt
                    showSharedOwner(other, serial: serial, requested: route)
                    outcome = .shared; break
                }
                if !ownReceipt && text.contains("\"event\":\"supervisor_owner_acquired\"") {
                    try Self.writeReceipt(Receipt(token:token,ownerPID:getpid(),supervisorPID:process.processIdentifier,route:route,phase:.starting),receiptURL)
                    ownReceipt=true
                }
                if !ready && ownReceipt && Self.hasInitializedOutput(text) {
                    ready=true
                    try Self.writeReceipt(Receipt(token:token,ownerPID:getpid(),supervisorPID:process.processIdentifier,route:route,phase:.ready),receiptURL)
                    set(serial,route,.ready,route == .mac ? "Mac audio output initialized. Applies to all device audio; audibility depends on Android audio and Mac volume." : "Mac + Phone output initialized. Android apps may refuse playback capture.")
                }
                guard process.isRunning else {throw BridgeError.message(Self.failureMessage(text,route:route))}
                if ready && !outputAvailable() {throw BridgeError.message("Mac audio output disappeared. Select a Sound output and Retry, or choose Phone.")}
                if !ready && ProcessInfo.processInfo.systemUptime>=deadline {throw BridgeError.message("Audio output did not initialize within \(Int(startupTimeout)) seconds. Check Android audio permission/device state and Mac Sound output, then Retry, or choose Phone.")}
                try await Task.sleep(nanoseconds:ready ? 500_000_000 : 100_000_000)
            }
            if outcome != .shared {outcome = .changed}
        } catch {
            if !Task.isCancelled && !closing && revisions[serial,default:0]==revision {
                failureMessage="Audio unavailable: \(error.localizedDescription) Video continues. Retry or choose Phone."
                outcome = .failed
            } else {outcome = .changed}
        }
        // The supervisor forwards a single stop reason to its cleanup guard.
        // A normal termination after SIGUSR1 can suppress the shared failure latch.
        if let child { await Self.drain(child, signal: failureMessage == nil ? SIGTERM : SIGUSR1) }
        if let failureMessage {
            let diagnostics=(try? await Self.readLog(log)) ?? ""
            let artifactsDirectory=directory
            var reported=failureMessage
            do {try await Task.detached {try DeviceAudioArtifacts.saveFailure(artifactsDirectory,token:token,text:failureMessage+"\n"+diagnostics)}.value}
            catch {reported += " The diagnostic log could not be retained: \(error.localizedDescription)"}
            if !closing,!Task.isCancelled,revisions[serial,default:0]==revision {set(serial,route,.failed,reported)}
        }
        try? output?.close()
        // Keep the inherited port pinned until the supervisor finishes cleanup.
        withExtendedLifetime(lease) {}
        withExtendedLifetime(aliasLease) {}
        if (try? Self.readReceipt(receiptURL).token)==token {try? FileManager.default.removeItem(at:receiptURL)}
        try? FileManager.default.removeItem(at:log)
        return outcome
    }
    /// The PTY makes stdout timely but the pinned client may prefix a LOGI line
    /// with an OSC window title. Strip only complete terminal control sequences;
    /// initialization still requires an exact complete client INFO line.
    nonisolated static func hasInitializedOutput(_ text:String)->Bool {
        let input=Array(text.utf8)
        guard input.count<=262_144 else {return false}
        var output=[UInt8]();output.reserveCapacity(input.count)
        var index=0
        while index<input.count {
            guard input[index]==0x1b else {output.append(input[index]);index+=1;continue}
            guard index+1<input.count else {return false}
            if input[index+1]==0x5d { // OSC: BEL or ESC backslash terminator
                index+=2
                var complete=false
                while index<input.count {
                    if input[index]==0x07 {index+=1;complete=true;break}
                    if input[index]==0x1b,index+1<input.count,input[index+1]==0x5c {index+=2;complete=true;break}
                    index+=1
                }
                guard complete else {return false}
            } else if input[index+1]==0x5b { // CSI parameters, intermediates, final
                index+=2
                while index<input.count,(0x30...0x3f).contains(input[index]) {index+=1}
                while index<input.count,(0x20...0x2f).contains(input[index]) {index+=1}
                guard index<input.count,(0x40...0x7e).contains(input[index]) else {return false}
                index+=1
            } else {return false}
        }
        let normalized=String(decoding:output,as:UTF8.self)
        return normalized.components(separatedBy:"\n").dropLast().contains {
            $0.trimmingCharacters(in:.whitespacesAndNewlines)=="INFO: DROIDALLY_AUDIO_OUTPUT_READY"
        }
    }
    nonisolated public static func arguments(serial:String,route:DeviceAudioRoute,port:UInt16)->[String] {
        guard route != .phone else {return []}
        var args=["--serial",serial,"--port",String(port),"--force-adb-forward","--no-video","--no-control","--no-window","--no-power-on","--require-audio","--audio-codec=raw"]
        args += route == .macAndPhone ? ["--audio-source=playback","--audio-dup"] : ["--audio-source=output"]
        return args
    }
    private static func readLog(_ url:URL) async throws ->String {
        try await Task.detached {
            let handle=try FileHandle(forReadingFrom:url);defer {try? handle.close()}
            let bytes=try handle.read(upToCount:262_145) ?? Data()
            guard bytes.count<=262_144 else {throw BridgeError.message("Audio diagnostics exceeded the bounded log size. Retry or choose Phone.")}
            return String(decoding:bytes,as:UTF8.self)
        }.value
    }
    nonisolated private static func ownerReceipt(directory: URL, key: String) throws ->(busy:Bool,receipt:Receipt?) {
        let path=directory.appendingPathComponent(key+".lock")
        let fd=open(path.path,O_RDONLY|O_CLOEXEC|O_NOFOLLOW)
        if fd<0 {if errno==ENOENT {return (false,nil)};throw BridgeError.message("Cannot open audio owner lock")}
        defer {close(fd)}
        var metadata=stat()
        guard fstat(fd,&metadata)==0,metadata.st_mode&S_IFMT==S_IFREG,metadata.st_uid==getuid(),metadata.st_mode&0o777==0o600 else {throw BridgeError.message("Invalid audio owner lock")}
        if flock(fd,LOCK_EX|LOCK_NB)==0 {return (false,nil)}
        guard errno==EWOULDBLOCK else {throw BridgeError.message("Cannot inspect audio ownership")}
        var bytes=[UInt8](repeating:0,count:37)
        let count=pread(fd,&bytes,37,0)
        guard count==36,let token=String(bytes:bytes.prefix(36),encoding:.utf8),UUID(uuidString:token) != nil else {return (true,nil)}
        let receipt=try? Self.readReceipt(directory.appendingPathComponent(token+".json"))
        var verify=[UInt8](repeating:0,count:37)
        guard pread(fd,&verify,37,0)==36,bytes==verify else {return (true,nil)}
        return (true,receipt.flatMap {$0.token==token && kill($0.supervisorPID,0)==0 ? $0 : nil})
    }
    nonisolated private static func readBounded(_ url:URL,limit:Int) throws ->Data {
        let fd=open(url.path,O_RDONLY|O_CLOEXEC|O_NOFOLLOW)
        guard fd>=0 else {throw BridgeError.message("Audio status is unavailable")}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? handle.close()}
        var metadata=stat()
        guard fstat(fd,&metadata)==0,metadata.st_mode&S_IFMT==S_IFREG,metadata.st_uid==getuid(),metadata.st_size<=limit else {throw BridgeError.message("Invalid audio status file")}
        let bytes=try handle.read(upToCount:limit+1) ?? Data()
        guard bytes.count<=limit else {throw BridgeError.message("Audio status changed beyond the size limit")}
        return bytes
    }
    nonisolated private static func readReceipt(_ url:URL) throws ->Receipt {
        let bytes=try readBounded(url,limit:4096)
        return try JSONDecoder().decode(Receipt.self,from:bytes)
    }
    private static func writeReceipt(_ receipt:Receipt,_ url:URL) throws {
        try JSONEncoder().encode(receipt).write(to:url,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:url.path)
    }
    private static func drain(_ process: Process, signal: Int32) async {
        await Task.detached {
            if process.isRunning { kill(process.processIdentifier, signal) }
            let deadline=ProcessInfo.processInfo.systemUptime+20
            while process.isRunning && ProcessInfo.processInfo.systemUptime<deadline {usleep(20_000)}
            if process.isRunning {kill(process.processIdentifier,SIGKILL)}
            process.waitUntilExit()
        }.value
    }
    private static func failureMessage(_ log:String,route:DeviceAudioRoute)->String {
        let diagnostics=log.split(whereSeparator:\.isNewline).filter {$0.contains("ERROR:") || $0.contains("WARN:")}.suffix(3).joined(separator:" ")
        return diagnostics.isEmpty ? "The audio player stopped before or during playback. Check Mac Sound output and Android capture support." : String(diagnostics.suffix(1000))
    }
    private static func defaultSupervisor()->String {
        let optionalCandidates:[String?]=[ProcessInfo.processInfo.environment["DROIDALLY_SUPERVISOR"],Bundle.main.resourceURL?.appendingPathComponent("Runtime/bin/DroidAllySupervisor").path,URL(fileURLWithPath:CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("DroidAllySupervisor").path,FileManager.default.currentDirectoryPath+"/.build/debug/DroidAllySupervisor"]
        let candidates=optionalCandidates.compactMap {$0}
        return candidates.first {FileManager.default.isExecutableFile(atPath:$0)} ?? candidates.last!
    }
    private static func hasOutputDevice()->Bool {
        var address=AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultOutputDevice,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
        var device=AudioDeviceID(0),size=UInt32(MemoryLayout<AudioDeviceID>.size)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),&address,0,nil,&size,&device)==noErr && device != kAudioObjectUnknown
    }
}
