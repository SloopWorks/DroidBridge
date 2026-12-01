import Foundation
import Darwin
import CoreGraphics
import DroidAllyCore

/// A client reported by the supervisor is only usable while its original
/// kernel identity and both links in its parent chain still match.
struct SupervisedSessionClient: Sendable {
    let child: CompanionBrokerOwner
    let guardian: CompanionBrokerOwner?

    private static func kernelProcess(_ pid: Int32) -> (owner: CompanionBrokerOwner, parent: UInt32)? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.stride
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size,
              info.pbi_uid == geteuid(), info.pbi_status != SZOMB else { return nil }
        return (.init(pid: pid, start: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec), info.pbi_ppid)
    }

    init?(childPID: Int32, guardianPID: Int32?, supervisorPID: Int32) {
        guard supervisorPID > 1, let child = Self.kernelProcess(childPID) else { return nil }
        if let guardianPID {
            guard let guardProcess = Self.kernelProcess(guardianPID), guardProcess.parent == UInt32(supervisorPID),
                  child.parent == UInt32(guardianPID) else { return nil }
            guardian = guardProcess.owner
        } else {
            guard child.parent == UInt32(supervisorPID) else { return nil }
            guardian = nil
        }
        self.child = child.owner
    }

    func isLive(supervisedBy pid: Int32) -> Bool {
        Self(childPID: child.pid, guardianPID: guardian?.pid, supervisorPID: pid).map {
            $0.child == child && $0.guardian == guardian
        } == true
    }
}

@MainActor
public final class BridgeSession {
    public let descriptor: SessionDescriptor
    private var externalClient: SupervisedSessionClient?
    public var externalApplicationPID:Int32? {
        guard let externalClient, let process, process.isRunning,
              externalClient.isLive(supervisedBy: process.processIdentifier) else { return nil }
        return externalClient.child.pid
    }
    public var onExternalWindowFrame: ((CGRect) -> Void)?
    private var externalWindowTask: Task<Void,Never>?
    public var externalWindowFrame: CGRect?
    public var onStartupProgress: ((String) -> Void)?
    public private(set) var startupProgress: String?
    public var onFrame: ((CGImage) -> Void)?
    public var onState: ((SessionState,String?) -> Void)?
    public var onMetrics: ((SessionMetrics) -> Void)?
    public private(set) var state: SessionState = .stopped
    public private(set) var externalWindowClosedNormally = false
    public private(set) var recoveryReason: SessionRecoveryReason?
    public private(set) var appMovedToDisplay: Int32?
    public private(set) var metrics = SessionMetrics()
    public private(set) var logURL: URL
    public var eventLogURL: URL { logURL.appendingPathExtension("jsonl") }
    public static var logDirectory: URL {
        CompanionQAScope.current?.logDirectory
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DroidAlly", isDirectory: true)
    }
    private let toolchain: Toolchain
    private var process: Process?
    private var externalPortLease: ScrcpyPortLease?
    private var canonicalAliasLease: CanonicalAliasLease?
    #if DEBUG
    var testingAliasAdmission: (@MainActor () async throws -> CanonicalAliasLease?)?
    var testingFallbackPortDirectory: URL?
    #endif
    private var logHandle: FileHandle?
    private var transport: NativeTransport?
    private var frameMailbox: FrameMailbox?
    private var appDisplayTask: Task<Void, Never>?
    var forwardedEndpoint: String? { forward }
    private var forward: String?
    private var remotePath: String?
    private var receiptURL: URL?
    private var generation = UUID()
    private var cleanupTasks: [UUID:Task<Void,Never>] = [:]
    private var startupInFlight = 0
    private var startupWaiters: [CheckedContinuation<Void,Never>] = []
    private var admissionOpen = true
    private var startupTerminalMessage: String?
    public init(descriptor: SessionDescriptor, toolchain: Toolchain) {
        self.descriptor = descriptor; self.toolchain = toolchain
        let directory = Self.logDirectory
        try? FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        logURL = directory.appendingPathComponent("session-\(descriptor.id.uuidString).log")
    }
    private func transition(_ value: SessionState, _ message: String? = nil) {
        state = value
        if value != .starting { startupProgress = nil }
        var event: [String:Any] = ["state":value.rawValue]
        if let message { event["message"] = message }
        appendEvent(event)
        onState?(value,message)
    }
    private func reportStartupProgress(_ message: String) {
        guard state == .starting, startupProgress != message else { return }
        startupProgress = message
        onStartupProgress?(message)
    }
    private func appendEvent(_ fields: [String:Any]) {
        var event: [String:Any] = ["timestamp":ISO8601DateFormatter().string(from:Date()),"session":descriptor.id.uuidString,"backend":descriptor.configuration.backend.rawValue,"device":descriptor.device.serial,"package":descriptor.application.packageName]
        fields.forEach { event[$0.key] = $0.value }
        let eventURL = eventLogURL
        if !FileManager.default.fileExists(atPath:eventURL.path) { FileManager.default.createFile(atPath:eventURL.path,contents:Data()) }
        if let data = try? JSONSerialization.data(withJSONObject:event,options:[.sortedKeys]), let handle = try? FileHandle(forWritingTo:eventURL) {
            _ = try? handle.seekToEnd(); try? handle.write(contentsOf:data+Data([10])); try? handle.close()
        }
    }
    /// Small client lifecycle facts help distinguish a hidden Mac window from
    /// Android transport failure. Never accepts images, text input or app data.
    public func recordClientEvent(_ event: String, details: [String: String]) {
        guard event.range(of: "^[a-z_]{1,64}$", options: .regularExpression) != nil,
              details.count <= 16,
              details.allSatisfy({ $0.key.utf8.count <= 64 && $0.value.utf8.count <= 512 }) else { return }
        appendEvent(["event": event, "details": details])
    }
    public func start() async throws {
        guard admissionOpen else { throw CancellationError() }
        guard state == .stopped || state == .failed else { return }
        guard descriptor.application.packageName.range(of:"^[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z0-9_]+)+$",options:.regularExpression) != nil, descriptor.application.packageName.utf8.count <= 255 else { throw BridgeError.message("Invalid Android package name") }
        try AndroidDiscovery.validateSerial(descriptor.device.serial)
        let c = descriptor.configuration
        guard (160...4096).contains(c.width), (160...4096).contains(c.height), (72...640).contains(c.density) else { throw BridgeError.message("Display size must be 160–4096 pixels and density 72–640 dpi") }
        guard (15...60).contains(c.maximumFramesPerSecond) else { throw BridgeError.message("Frame rate must be between 15 and 60 fps") }
        startupInFlight += 1
        defer {
            startupInFlight -= 1
            if startupInFlight == 0 { let waiters = startupWaiters; startupWaiters.removeAll(); waiters.forEach { $0.resume() } }
        }
        let token = UUID(); generation = token; transition(.starting)
        do {
            try await CompanionWirelessReconnect.shared.checkKnownSerial(adb: toolchain.adb, serial: descriptor.device.serial)
            try check(token)
            let admittedAlias: CanonicalAliasLease?
            let checkAliasCurrent: @Sendable () async throws -> Void = { [weak self] in
                guard let self else { throw CancellationError() }
                try await self.check(token)
            }
            #if DEBUG
            if let testingAliasAdmission {admittedAlias=try await testingAliasAdmission()}
            else {admittedAlias=try await CanonicalAliasAdmission.acquire(serial:descriptor.device.serial,checkCurrent:checkAliasCurrent)}
            #else
            admittedAlias=try await CanonicalAliasAdmission.acquire(serial:descriptor.device.serial,checkCurrent:checkAliasCurrent)
            #endif
            try check(token)
            canonicalAliasLease = admittedAlias
            reportStartupProgress("Preparing Android connection…")
            let sdk = try await adb(["shell","getprop","ro.build.version.sdk"])
            try check(token)
            guard let api = Int(sdk.output.trimmingCharacters(in:.whitespacesAndNewlines)), api > 0 else {
                throw BridgeError.message("Cannot verify this device's Android version. DroidAlly requires Android 13 (API 33) or later to keep the software keyboard hidden.")
            }
            guard api >= AndroidDiscovery.minimumStreamingAPI else {
                throw BridgeError.message(AndroidDiscovery.streamingUpgradeGuidance(apiLevel: api))
            }
            let videoReadiness = await DeviceVideoReadiness.probe(device: descriptor.device, toolchain: toolchain)
            try check(token)
            if videoReadiness == .sleeping { throw SessionConnectionError.sleeping }
            let version = try await ProcessRunner.run(toolchain.scrcpy, arguments:["--version"],environment:toolchain.environment)
            guard version.output.contains("scrcpy 5.0.1") else { throw BridgeError.message("DroidAlly requires the bundled scrcpy 5.0.1 client and server") }
            try check(token)
            if !c.mirrorDeviceScreen {
                reportStartupProgress("Opening \(descriptor.application.name)…")
                var hasLaunchActivity = false
                let package = descriptor.application.packageName
                for category in AndroidDiscovery.launchActivityCategories {
                    let activities = try await adb(["shell", "cmd", "package", "query-activities", "--components", "-a",
                                                    "android.intent.action.MAIN", "-c", category, "-p", package])
                    try check(token)
                    if AndroidDiscovery.hasActivityComponent(activities.output, package: package) {
                        hasLaunchActivity = true
                        break
                    }
                }
                guard hasLaunchActivity else {
                    throw BridgeError.message("Android couldn’t open this app. Check that it’s enabled on the device, then refresh Apps and try again.")
                }
            }
            let startup = try await ScrcpyStartupLease.acquire(serial: descriptor.device.serial, onContention: { @MainActor [weak self] in
                guard let self, self.generation == token, !Task.isCancelled else { return }
                self.reportStartupProgress("Waiting for another Android window on this device to start. DroidAlly will continue automatically.")
            }, checkCurrent: { [weak self] in
                guard let self else { throw CancellationError() }
                try await self.check(token)
            })
            // Native and fallback share this device lease. It covers display
            // initialization only and must never be inherited by scrcpy.
            defer { withExtendedLifetime(startup) {} }
            try Task.checkCancellation(); try check(token)
            if descriptor.configuration.backend == .scrcpy { try await startExternal(token:token) }
            else { try await startNative(token:token) }
        } catch {
            if generation == token {
                end(reason: "startup_failure", finalState: .failed, message: error.localizedDescription,
                    recovery: (error as? SessionConnectionError)?.recoveryReason)
            }
            else if state == .failed, let startupTerminalMessage { throw BridgeError.message(startupTerminalMessage) }
            throw error
        }
    }
    private func check(_ token: UUID) throws { if generation != token { throw CancellationError() } }
    private func spawn(_ executable: String, arguments: [String], token: UUID) throws {
        FileManager.default.createFile(atPath:logURL.path,contents:Data())
        let file = try FileHandle(forWritingTo:logURL); logHandle = file
        let sibling = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("DroidAllySupervisor").path
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("Runtime/bin/DroidAllySupervisor").path
        let explicit = ProcessInfo.processInfo.environment["DROIDALLY_SUPERVISOR"]
        let paths = [explicit,bundled,sibling,FileManager.default.currentDirectoryPath + "/.build/debug/DroidAllySupervisor",FileManager.default.currentDirectoryPath + "/.build/release/DroidAllySupervisor"].compactMap { $0 }
        guard let supervisor = paths.first(where:{ FileManager.default.isExecutableFile(atPath:$0) }) else { throw BridgeError.message("DroidAllySupervisor is missing; rebuild or reinstall DroidAlly") }
        var supervised = ["--parent",String(getpid())] + (canonicalAliasLease?.supervisorArguments ?? [])
        if descriptor.configuration.backend == .scrcpy {supervised += ["--terminal-output","1"]}
        if descriptor.configuration.backend == .native {
            supervised += ["--adb",toolchain.adb,"--serial",descriptor.device.serial]
            if let forward {
                supervised += ["--forward",forward]
                guard let socket = Self.remoteSocket(remotePath) else { throw BridgeError.message("Cannot verify the native session's exact Android socket") }
                supervised += ["--forward-remote",socket]
            }
            if let remotePath { supervised += ["--remote",remotePath] }
        }
        supervised += ["--",executable] + arguments
        let process = Process(); process.executableURL = URL(fileURLWithPath:supervisor); process.arguments = supervised
        var environment = ProcessInfo.processInfo.environment; toolchain.environment.forEach { environment[$0.key] = $0.value }
        environment["SCRCPY_SERVER_PATH"] = toolchain.server; environment["ADB"] = toolchain.adb
        process.environment = environment; process.standardOutput = file; process.standardError = file
        process.standardInput = externalPortLease?.inheritedInput ?? FileHandle.nullDevice
        process.terminationHandler = { [weak self] terminated in
            Task { @MainActor in
                guard let self, self.generation == token, self.state == .running || self.state == .starting else { return }
                let code = terminated.terminationStatus
                let reason = terminated.terminationReason == .uncaughtSignal ? "signal \(code)" : "exit status \(code)"
                let beforeReady = self.state == .starting
                let beforeFrame = beforeReady && self.descriptor.configuration.backend == .native
                let message = beforeFrame
                    ? "Native session process ended before the first decoded video frame (\(reason)). See \(self.logURL.path)"
                    : beforeReady ? "Fallback session process ended before Android confirmed the application display (\(reason)). See \(self.logURL.path)" : "Session process exited (\(reason)). See \(self.logURL.path)"
                if beforeReady { self.startupTerminalMessage = message }
                let clean = code == 0 && terminated.terminationReason == .exit && !beforeReady && self.descriptor.configuration.backend == .scrcpy
                // An upstream SDL window closing normally is an explicit end.
                // Unexpected child exits are finite recovery candidates.
                self.externalWindowClosedNormally = clean
                self.end(reason: "session_process_exit", finalState: clean ? .stopped : .failed,
                         message: clean ? nil : message, recovery: clean ? nil : .processExited)
            }
        }
        try process.run(); self.process = process
    }
    private func startExternal(token: UUID) async throws {
        var config = descriptor.configuration
        let placement=externalWindowFrame.flatMap { frame -> CGRect? in
            guard [frame.minX,frame.minY,frame.width,frame.height].allSatisfy({$0.isFinite}), (240...4096).contains(frame.width),(240...4096).contains(frame.height) else {return nil}
            return frame
        }
        // Pinned 5.0.1 forbids --window-width/height with --flex-display.
        // Its initial content points come from new-display dimensions instead.
        if let frame=placement {config.width=Int(frame.width)/2*2;config.height=Int(frame.height)/2*2}
        let lease = try acquireFallbackPort(); externalPortLease = lease
        var args = ["--serial",descriptor.device.serial,"--no-audio","--window-title=DroidAlly · \(descriptor.application.name)","--max-fps=\(config.maximumFramesPerSecond)","--video-codec=h264","--no-power-on"]
        if config.mirrorDeviceScreen { args.append("--display-id=0") }
        else { args += ["--keep-active", "--display-ime-policy=hide", "--new-display=\(config.width)x\(config.height)/\(config.density)", "--flex-display", "--start-app=\(descriptor.application.packageName)"] }
        // Buttonless hover can crash Android 15's virtual-display dispatcher
        // or prevent Android 17 clicks. Pinned scrcpy suppresses only that
        // motion; clicks, drags and scrolling remain enabled, like native input.
        args.append("--no-mouse-hover")
        if !config.mirrorDeviceScreen && !config.showSystemDecorations { args.append("--no-vd-system-decorations") }
        args.append("--port=\(lease.port)")
        if let frame=placement {
            args += ["--window-x=\(Int(frame.minX))","--window-y=\(Int(frame.minY))"]
        }
        reportStartupProgress(config.mirrorDeviceScreen ? "Waiting for Android video…" : "Waiting for \(descriptor.application.name) to appear…")
        try spawn(toolchain.scrcpy,arguments:args,token:token)
        let launchLog = AppDisplayWatch.LaunchLog(url: logURL, package: descriptor.application.packageName)
        let deadline=ProcessInfo.processInfo.systemUptime+15
        while ProcessInfo.processInfo.systemUptime<deadline {
            try Task.checkCancellation();try check(token)
            let readiness = try await launchLog.poll()
            try Task.checkCancellation();try check(token)
            if readiness.rendered && (config.mirrorDeviceScreen || readiness.display != nil) {
                transition(.running); trackExternalWindow(token:token)
                if let display = readiness.display { watchAppDisplay(token: token, display: display) }
                return
            }
            try await Task.sleep(for:.milliseconds(50))
        }
        let readiness = await DeviceVideoReadiness.probe(device: descriptor.device, toolchain: toolchain)
        try check(token)
        if readiness == .sleeping { throw SessionConnectionError.sleeping }
        throw BridgeError.message("Android did not confirm the fallback application and video renderer within 15 seconds. See \(logURL.path)")
    }

    private func acquireFallbackPort() throws -> ScrcpyPortLease {
        #if DEBUG
        if let testingFallbackPortDirectory { return try ScrcpyPortLease.acquire(directory: testingFallbackPortDirectory) }
        #endif
        return try ScrcpyPortLease.acquire()
    }

    private struct NativeDisplayAdmission {
        let display: Int32
        let snapshot: AppDisplayWatch.Snapshot?
    }

    /// A decoded frame may show Android's starting window. Keep launch
    /// admission through a brief best-effort check of the owned activity.
    /// Dumpsys is optional; its absence cannot fail an otherwise live stream.
    private func nativeDisplayAdmission(token: UUID, launchLog: AppDisplayWatch.LaunchLog) async throws -> NativeDisplayAdmission? {
        let package = descriptor.application.packageName
        var display: Int32?
        for attempt in 0..<4 {
            try Task.checkCancellation(); try check(token)
            display = (try? await launchLog.poll())?.display
            if display != nil { break }
            if attempt < 3 { try await Task.sleep(for: .milliseconds(150)) }
        }
        guard let display else { return nil }
        try Task.checkCancellation(); try check(token)
        var snapshot = await AppDisplayWatch.probe(adb: toolchain.adb, environment: toolchain.environment,
                                                   serial: descriptor.device.serial, package: package, timeout: 0.75)
        try Task.checkCancellation(); try check(token)
        if snapshot?.displays.contains(display) == true, snapshot?.drawnDisplays.contains(display) == false {
            // Allow one retry for a responsive device that is still drawing.
            // A failed first probe should not add pressure to Android services.
            try await Task.sleep(for: .milliseconds(350))
            try check(token)
            if let next = await AppDisplayWatch.probe(adb: toolchain.adb, environment: toolchain.environment,
                                                      serial: descriptor.device.serial, package: package, timeout: 0.75) {
                snapshot = next
            }
        }
        try Task.checkCancellation(); try check(token)
        return NativeDisplayAdmission(display: display, snapshot: snapshot)
    }

    private func watchAppDisplay(token: UUID, display: Int32? = nil, admission: NativeDisplayAdmission? = nil,
                                 launchLog: AppDisplayWatch.LaunchLog? = nil) {
        guard !descriptor.configuration.mirrorDeviceScreen else { return }
        let package = descriptor.application.packageName
        let serial = descriptor.device.serial, tools = toolchain
        appDisplayTask = Task { [weak self] in
            var owned = admission?.display ?? display
            // Native video can arrive before the server's app launch receipt.
            if let launchLog {
                for _ in 0..<25 where owned == nil {
                    guard !Task.isCancelled, self?.generation == token else { return }
                    owned = (try? await launchLog.poll())?.display
                    if owned == nil { try? await Task.sleep(for: .milliseconds(200)) }
                }
            }
            guard let owned, self?.generation == token, self?.state == .running, !Task.isCancelled else { return }
            self?.appendEvent(["event": "app_display_bound", "display": owned])
            var watch = AppDisplayWatch()
            var initialSamples = 0
            var useAdmissionSample = admission != nil
            while !Task.isCancelled, self?.generation == token, self?.state == .running {
                let snapshot: AppDisplayWatch.Snapshot?
                if useAdmissionSample {
                    snapshot = admission?.snapshot
                    useAdmissionSample = false
                } else {
                    snapshot = await AppDisplayWatch.probe(adb: tools.adb, environment: tools.environment, serial: serial, package: package)
                }
                guard !Task.isCancelled, self?.generation == token, self?.state == .running else { return }
                if let moved = watch.observe(snapshot, ownedDisplay: owned), let self {
                    self.appendEvent(["event": "app_moved_to_display", "from_display": owned, "to_display": moved.display, "task_id": moved.task.id])
                    self.appMovedToDisplay = moved.display
                    let message = moved.display == 0 ? "This app is now on your phone." : "Android moved this app to another display."
                    self.end(reason: "android_task_moved", finalState: .failed, message: message)
                    return
                }
                initialSamples += 1
                let samplingInitialPlacement = !watch.hasObservedOwnedTask && initialSamples < 8
                do { try await Task.sleep(for: watch.candidate != nil || samplingInitialPlacement ? .milliseconds(350) : .seconds(3)) }
                catch { return }
            }
        }
    }
    /// Public window metadata only, scoped to the exact supervised child PID.
    /// No screen pixels, accessibility permission or unrelated titles are read.
    private func trackExternalWindow(token:UUID) {
        guard let supervisor=process else {return}
        let url=logURL,parent=getpid(),supervisorPID=supervisor.processIdentifier
        externalWindowTask=Task { [weak self] in
            var child: SupervisedSessionClient?
            var previous:CGRect?
            while !Task.isCancelled {
                guard let self,self.generation==token,self.state == .running,supervisor.isRunning else {return}
                let result=await Task.detached(priority:.utility) { () -> (SupervisedSessionClient?,CGRect?) in
                    var candidate = child
                    if candidate == nil, let handle = try? FileHandle(forReadingFrom: url) {
                        defer {try? handle.close()}
                        let data=(try? handle.read(upToCount:8192)) ?? Data()
                        for line in String(decoding:data,as:UTF8.self).split(separator:"\n") {
                            guard let event = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                                  event["event"] as? String == "supervisor_started", event["parent"] as? Int32 == parent,
                                  let pid = event["child"] as? Int32 else { continue }
                            let guardian = event["guard"] as? Int32
                            if event["guard"] != nil && guardian == nil { continue }
                            // Never turn a guarded receipt into a direct-child receipt.
                            candidate = SupervisedSessionClient(childPID: pid, guardianPID: guardian, supervisorPID: supervisorPID)
                            break
                        }
                    }
                    guard let candidate, candidate.isLive(supervisedBy: supervisorPID) else { return (nil,nil) }
                    let pid = candidate.child.pid
                    guard let windows=CGWindowListCopyWindowInfo(.optionAll,kCGNullWindowID) as? [[String:Any]] else {return (candidate,nil)}
                    for info in windows where (info[kCGWindowOwnerPID as String] as? Int32) == pid && (info[kCGWindowLayer as String] as? Int)==0 {
                        if let dictionary=info[kCGWindowBounds as String] as? [String:Any],let bounds=CGRect(dictionaryRepresentation:dictionary as CFDictionary),[bounds.minX,bounds.minY,bounds.width,bounds.height].allSatisfy({$0.isFinite}),bounds.width>=240,bounds.height>=240,bounds.width<=8192,bounds.height<=8192 {return (candidate,bounds)}
                    }
                    return (candidate,nil)
                }.value
                guard self.generation==token,!Task.isCancelled else {return}
                if child == nil { child = result.0 }
                self.externalClient=result.0
                if let bounds=result.1,bounds != previous {previous=bounds;self.onExternalWindowFrame?(bounds)}
                do {try await Task.sleep(for:.milliseconds(500))} catch {return}
            }
        }
    }
    private func adb(_ arguments: [String]) async throws -> ProcessResult {
        do { return try await ProcessRunner.run(toolchain.adb,arguments:["-s",descriptor.device.serial]+arguments,environment:toolchain.environment) }
        catch {
            // Confirm transport loss rather than classifying arbitrary command,
            // package or permission errors by matching their human-readable text.
            let state = try? await ProcessRunner.run(toolchain.adb, arguments: ["-s",descriptor.device.serial,"get-state"], environment: toolchain.environment, timeout: 2, allowNonZeroExit: true)
            if let state, state.status != 0 || state.output.trimmingCharacters(in: .whitespacesAndNewlines) != "device" {
                throw SessionConnectionError.interrupted("Android connection became unavailable. \(error.localizedDescription)")
            }
            throw error
        }
    }
    private func startNative(token: UUID) async throws {
        reportStartupProgress(descriptor.configuration.mirrorDeviceScreen ? "Preparing device screen…" : "Preparing app display…")
        try Task.checkCancellation()
        try check(token)
        let scid = String(format:"%08x",UInt32.random(in:1...0x7fffffff))
        let pid = getpid()
        let receipt = SessionReceipt(ownerPID: pid, serial: descriptor.device.serial, scid: scid,
                                     ownerStart: CompanionBrokerOwner.live(pid)?.start)
        let localReceipt = try receipt.save()
        let remote = receipt.remote
        var stagingAlias = canonicalAliasLease
        var localForward: String?
        var forwardRequested = false
        var adopted = false
        do {
        // Finish an already-started remote write or forward allocation before
        // handling caller cancellation. Cleanup needs the exact allocated port.
        _ = try await Task { try await adb(["push", toolchain.server, remote]) }.value
        try Task.checkCancellation()
        try check(token)
        forwardRequested = true
        let result = try await Task { try await adb(["forward", "tcp:0", "localabstract:scrcpy_\(scid)"]) }.value
        guard let port = UInt16(result.output.trimmingCharacters(in:.whitespacesAndNewlines)), port > 0 else { throw BridgeError.message("ADB did not allocate a video port") }
        localForward = "tcp:\(port)"
        try Task.checkCancellation()
        try check(token)
        // Transfer all staged resources together. Once adopted, end() is their
        // sole cleanup owner and may wait for a live native input drain.
        receiptURL = localReceipt
        remotePath = remote
        forward = localForward
        adopted = true
        stagingAlias = nil
        appendEvent(["event": "native_resources", "scid": scid, "forward": "tcp:\(port)"])
        let c = descriptor.configuration
        var arguments = ["-s",descriptor.device.serial,"shell","CLASSPATH=\(remote)","app_process","/","com.genymobile.scrcpy.Server","5.0.1","scid=\(scid)","tunnel_forward=true","audio=false","control=true","video_codec=h264","max_fps=\(c.maximumFramesPerSecond)","video_bit_rate=6000000","clipboard_autosync=false","power_on=false","cleanup=true"]
        if c.mirrorDeviceScreen { arguments.append("display_id=0") }
        else { arguments += ["keep_active=true", "display_ime_policy=hide", "new_display=\(c.width)x\(c.height)/\(c.density)", "flex_display=true", "vd_system_decorations=\(c.showSystemDecorations)", "vd_destroy_content=true"] }
        try spawn(toolchain.adb,arguments:arguments,token:token)
        let transport = NativeTransport(); self.transport = transport
        let mailbox = FrameMailbox { [weak self] frame in
            guard let self, self.generation == token else { return }
            self.metrics.frames += frame.frames; self.metrics.bytes += frame.bytes
            self.metrics.width = frame.image.width; self.metrics.height = frame.image.height
            if self.state == .starting { self.transition(.running) }
            self.onFrame?(frame.image); self.onMetrics?(self.metrics)
        }
        frameMailbox = mailbox
        transport.onFrame = { [mailbox] image,bytes in mailbox.publish(image,bytes:bytes) }
        transport.onSize = { [weak self] width,height in Task { @MainActor in guard let self,self.generation == token else { return }; self.metrics.width = width; self.metrics.height = height } }
        transport.onDiagnostic = { [weak self] message in Task { @MainActor in
            guard let self, self.generation == token else { return }
            self.appendEvent(["event":"native_decoder_error","message":message])
        } }
        transport.onFailure = { [weak self] error in Task { @MainActor in
            guard let self,self.generation == token else { return }
            let diagnostic = self.transport?.startupDiagnostic ?? "video diagnostics unavailable"
            if self.state == .starting { self.startupTerminalMessage = "\(error.localizedDescription) (\(diagnostic))" }
            self.end(reason: "transport_failure", finalState: .failed, message: "\(error.localizedDescription) (\(diagnostic))",
                     recovery: (error as? SessionConnectionError)?.recoveryReason)
        } }
        reportStartupProgress(c.mirrorDeviceScreen ? "Waiting for Android video…" : "Waiting for \(descriptor.application.name) to appear…")
        try await transport.start(port:port,package:c.mirrorDeviceScreen ? nil : descriptor.application.packageName)
        try check(token)
        for _ in 0..<150 {
            try check(token)
            if state == .running {
                if !c.mirrorDeviceScreen {
                    let launchLog = AppDisplayWatch.LaunchLog(url: logURL, package: descriptor.application.packageName)
                    let admission = try await nativeDisplayAdmission(token: token, launchLog: launchLog)
                    try check(token)
                    let drawn = admission.map { $0.snapshot?.drawnDisplays.contains($0.display) == true } ?? false
                    appendEvent(["event": "native_startup_admission", "reported_drawn": drawn])
                    watchAppDisplay(token: token, admission: admission, launchLog: launchLog)
                }
                return
            }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        let readiness = await DeviceVideoReadiness.probe(device: descriptor.device, toolchain: toolchain)
        try check(token)
        if readiness == .sleeping { throw SessionConnectionError.sleeping }
        throw BridgeError.message("Android did not produce a decoded video frame within 15 seconds (\(transport.startupDiagnostic))")
        } catch {
            if !adopted {
                // An allocated forward with an unknown port can only be
                // identified later by the socket name in its recovery receipt.
                let cleanupReceipt = forwardRequested && localForward == nil ? nil : localReceipt
                cleanup(forward:localForward,remote:remote,receipt:cleanupReceipt,aliasLease:stagingAlias)
            }
            throw error
        }
    }
    nonisolated private static func remoteSocket(_ remote:String?) ->String? {
        guard let remote,remote.hasPrefix("/data/local/tmp/droidally-"),remote.hasSuffix(".jar") else {return nil}
        let scid=String(remote.dropFirst("/data/local/tmp/droidally-".count).dropLast(4))
        guard scid.range(of:"^[0-7][0-9a-f]{7}$",options:.regularExpression) != nil else {return nil}
        return "localabstract:scrcpy_"+scid
    }
    private func cleanup(forward: String?, remote: String?, receipt: URL? = nil,
                         process: Process? = nil, portLease: ScrcpyPortLease? = nil,
                         aliasLease: CanonicalAliasLease? = nil, inputDrain: Task<Void, Never>? = nil) {
        guard process != nil || inputDrain != nil || forward != nil || remote != nil || receipt != nil else { return }
        let tools = toolchain; let serial = descriptor.device.serial
        let taskID = UUID()
        cleanupTasks[taskID] = Task.detached(priority:.utility) {
            defer { withExtendedLifetime((portLease, aliasLease)) {} }
            if let inputDrain { await inputDrain.value }
            // The supervisor can remove the forward while terminating. Drain
            // input before asking it to stop. In the normal case the owner
            // finishes before we verify the fallback cleanup.
            if let process, process.isRunning {
                let owner = CompanionBrokerOwner.live(process.processIdentifier)
                process.terminate()
                let deadline = ContinuousClock.now + .seconds(20)
                while process.isRunning && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
                if process.isRunning, let owner, owner.isAlive {
                    kill(owner.pid, SIGKILL)
                    let reapDeadline = ContinuousClock.now + .seconds(1)
                    while process.isRunning && ContinuousClock.now < reapDeadline { try? await Task.sleep(for: .milliseconds(50)) }
                }
                // An unconfirmed exit leaves the receipt and the supervisor's
                // own cleanup leases in place for recovery.
                guard !process.isRunning else { return }
            }
            var complete = true
            if let forward {
                do {
                    guard let expected = Self.remoteSocket(remote) else {throw BridgeError.message("Missing native session socket identity")}
                    let list = try await ProcessRunner.run(tools.adb,arguments:["forward","--list"],environment:tools.environment,timeout:5)
                    let exact = list.output.components(separatedBy:.newlines).contains { line in let fields=line.split(whereSeparator:{$0.isWhitespace});return fields.count==3 && fields[0]==serial && fields[1]==forward && fields[2]==expected }
                    if exact {
                        let removal = try await ProcessRunner.run(tools.adb,arguments:["-s",serial,"forward","--remove",forward],environment:tools.environment,timeout:5,allowNonZeroExit:true)
                        if removal.status != 0 {
                            // The supervisor may have removed the same owned
                            // forward after our snapshot. Confirm absence; never
                            // retry removal against a rebound foreign endpoint.
                            let after = try await ProcessRunner.run(tools.adb,arguments:["forward","--list"],environment:tools.environment,timeout:5)
                            let remains = after.output.components(separatedBy:.newlines).contains { line in let fields=line.split(whereSeparator:{$0.isWhitespace});return fields.count==3 && fields[0]==serial && fields[1]==forward && fields[2]==expected }
                            if remains { throw BridgeError.message("Owned Android forward cleanup is pending") }
                        }
                    }
                } catch {complete=false}
            }
            if let remote {
                do { _ = try await ProcessRunner.run(tools.adb,arguments:["-s",serial,"shell","rm","-f",remote],environment:tools.environment,timeout:5) } catch { complete = false }
            }
            if complete, let receipt { try? FileManager.default.removeItem(at:receipt) }
        }
    }
    public func resize(width: Int, height: Int) {
        guard state == .running, !descriptor.configuration.mirrorDeviceScreen else { return }
        transport?.resize(width: width, height: height)
    }

    public func sendInput(_ event: AndroidInputEvent) {
        guard state == .running else { return }
        transport?.send(event)
    }
    /// Defers application termination until supervised processes and exact
    /// ADB resources have completed cleanup, including an earlier window close.
    public func stopAndWait() async {
        stop()
        while startupInFlight > 0 { await withCheckedContinuation { startupWaiters.append($0) } }
        while !cleanupTasks.isEmpty {
            let pending = cleanupTasks
            for (id,task) in pending { await task.value; cleanupTasks.removeValue(forKey:id) }
        }
    }
    public func stop(reason: String = "requested", releasingInput: Bool = true) {
        end(reason: reason, finalState: .stopped, releasingInput: releasingInput)
    }

    private func end(reason: String, finalState: SessionState, message: String? = nil,
                     recovery: SessionRecoveryReason? = nil, releasingInput: Bool = false) {
        // Closing an intent is terminal. A reconnect creates a new BridgeSession;
        // a previously queued start must never resurrect a closed window.
        admissionOpen = false
        guard state != .stopping else { return }
        recoveryReason = nil
        appDisplayTask?.cancel(); appDisplayTask = nil
        externalWindowTask?.cancel();externalWindowTask=nil;externalClient=nil
        guard state != .stopped || process != nil || forward != nil || remotePath != nil else { return }
        appendEvent(["event": "session_stop_requested", "reason": String(reason.prefix(128))])
        let drainLiveInput = releasingInput && state == .running && process?.isRunning != false
        generation = UUID(); transition(.stopping)
        frameMailbox?.cancel(); frameMailbox = nil
        let inputDrain: Task<Void, Never>?
        if drainLiveInput { inputDrain = transport?.stopGracefully() }
        else { transport?.stop(); inputDrain = nil }
        transport = nil
        let portLease = externalPortLease; externalPortLease = nil
        let aliasLease = canonicalAliasLease; canonicalAliasLease = nil
        let cleanupProcess = process
        process = nil; try? logHandle?.close(); logHandle = nil
        let cleanupForward = forward; let cleanupRemote = remotePath
        let cleanupReceipt = receiptURL
        forward = nil; remotePath = nil; receiptURL = nil
        cleanup(forward: cleanupForward, remote: cleanupRemote, receipt: cleanupReceipt,
                process: cleanupProcess, portLease: portLease, aliasLease: aliasLease, inputDrain: inputDrain)
        recoveryReason = recovery
        transition(finalState, message)
    }
}
