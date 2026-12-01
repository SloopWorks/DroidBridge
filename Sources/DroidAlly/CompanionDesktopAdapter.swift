import AppKit
import DroidAllyCore
import DroidAllyStreaming

struct CompanionCatalogIdentity: Equatable {
    let deviceID: String
    let trustID: String
}

struct CompanionDesktopDevice: Equatable {
    let id: String, name: String, serial: String
    let aliases: [String], capabilities: Set<String>
    let connected: Bool, paired: Bool
    let profile: CompanionPerformanceProfile
    let trustID: String?
    let catalogChangeToken: String?
    let error: String?
    init?(_ value: CompanionJSON) {
        guard let o = value.object, let id = o["device_id"]?.string, UUID(uuidString: id) != nil,
              let serial = o["serial"]?.string, (try? AndroidDiscovery.validateSerial(serial)) != nil else { return nil }
        self.id = id; self.serial = serial; name = String((o["device_name"]?.string ?? "Android phone").prefix(256))
        aliases = o["aliases"]?.array?.compactMap(\.string) ?? [serial]
        capabilities = Set(o["capabilities"]?.array?.compactMap(\.string) ?? [])
        connected = o["connected"]?.bool == true; paired = o["paired"]?.bool == true
        profile = CompanionPerformanceProfile(rawValue: o["profile"]?.string ?? "balanced") ?? .balanced
        trustID = o["trust_id"]?.string.flatMap { UUID(uuidString: $0)?.uuidString.lowercased() }
        catalogChangeToken = o["catalog_change_token"]?.string.flatMap { UUID(uuidString: $0)?.uuidString.lowercased() }
        error = o["connection_error"]?.string
    }
}

struct CompanionDesktopPendingPairing: Equatable {
    let id: String, serial: String, phase: String
    let expires: Date
    init?(_ value: CompanionJSON) {
        guard let object = value.object, let id = object["device_id"]?.string, UUID(uuidString: id) != nil,
              let serial = object["serial"]?.string, (try? AndroidDiscovery.validateSerial(serial)) != nil,
              let phase = object["phase"]?.string, ["staged", "committed"].contains(phase),
              let expiry = object["expires"]?.number, expiry.isFinite else { return nil }
        self.id = id; self.serial = serial; self.phase = phase; expires = Date(timeIntervalSinceReferenceDate: expiry)
    }
}

enum CompanionAudioReceipt {
    case confirmed(DeviceAudioPhase)
    case savedForNextSession
    case superseded
    case failed(String)
    case timedOut
    case interrupted

    static func observe(_ requested: DeviceAudioRoute, state: AudioPresentation, sessionActive: Bool) -> Self? {
        if state.phase == .failed { return .failed(state.message) }
        guard state.route == requested else { return .superseded }
        if state.observedRoute == requested {
            switch state.phase {
            case .phone where requested == .phone: return .confirmed(.phone)
            case .ready where requested != .phone: return .confirmed(.ready)
            case .shared where requested != .phone: return .confirmed(.shared)
            default: break
            }
        }
        // A Phone request can still be waiting for another Mac owner to release
        // capture after the local app session has closed.
        return !sessionActive && requested != .phone ? .savedForNextSession : nil
    }

    func result(route: DeviceAudioRoute, preferenceSaved: Bool) throws -> [String: CompanionJSON] {
        let wireRoute: CompanionJSON = .string(route == .macAndPhone ? "mac_and_phone" : route.rawValue)
        let phase: String, code: String, message: String
        switch self {
        case .confirmed(let observedPhase):
            return ["route": wireRoute, "phase": .string(observedPhase.rawValue)]
        case .savedForNextSession:
            phase = "saved_for_next_session"; code = "audio_session_required"
            message = preferenceSaved ? "Audio starts when an Android app is running." : "Open an Android app on this Mac, then retry audio."
        case .superseded:
            phase = "output_not_confirmed"; code = "audio_superseded"
            message = "A newer selection changed the audio route. Check the current route before retrying."
        case .failed(let reason):
            phase = "output_not_confirmed"; code = "audio_unavailable"; message = reason
        case .timedOut:
            phase = "output_not_confirmed"; code = "audio_output_not_confirmed"
            message = "Audio output remains unconfirmed. Check the Mac’s output volume and device connection, then retry or choose Phone."
        case .interrupted:
            phase = "output_not_confirmed"; code = "audio_interrupted"
            message = "Audio confirmation was interrupted. Check the current route on the Mac before retrying."
        }
        guard preferenceSaved else { throw CompanionBoundaryError(code, message) }
        return ["route": wireRoute, "phase": .string(phase), "intent_committed": .bool(true),
                "output_confirmed": .bool(false), "message": .string(String(message.prefix(350)))]
    }
}

/// AppKit's sole adapter to the per-user broker. It never creates a phone HTTP
/// client or handles long-lived phone credentials. Optional broker work runs
/// after immediate wrapper presentation and cannot gate video startup.
@MainActor final class CompanionDesktopAdapter {
    weak var launcher: LauncherController?
    let broker: CompanionBrokerIPCClient
    let fetchRelease: () async throws -> CompanionReleaseMetadata
    private let installBroker: (URL, URL) async throws -> Void
    private(set) var devices: [CompanionDesktopDevice] = []
    private(set) var pendingPairings: [CompanionDesktopPendingPairing] = []
    private(set) var sessionSnapshot: [[String: CompanionJSON]] = []
    private(set) var statusMessage = "Companion not connected. Existing Android app windows work independently."
    private enum BrokerSetup: Equatable {
        case idle, installing, verifying, failed(String)

        var canReadStatus: Bool {
            switch self {
            case .idle, .verifying: return true
            case .installing, .failed: return false
            }
        }
    }
    private var brokerSetup = BrokerSetup.idle
    private var brokerConnectionIssue: String?
    var brokerUnavailableMessage: String? {
        switch brokerSetup {
        case .idle: return brokerConnectionIssue
        case .installing: return "Setting up DroidAlly’s local companion service on this Mac…"
        case .verifying: return "Waiting for DroidAlly’s local companion service to respond…"
        case .failed(let message): return message
        }
    }
    var showsBrokerSetup: Bool { brokerSetup != .idle }
    var canRetryBrokerSetup: Bool {
        guard case .failed = brokerSetup, !stopped, let launcher, !launcher.quitting, !launcher.isWrapper else { return false }
        return true
    }
    private(set) var statusEpoch = UUID()
    private(set) var hostRegistrationMessage = ""
    private var rejectedHostBundle: URL?
    var hostRegistrationInProgress: Bool { hostRegistration != nil }
    var hostRegistrationRequiresNewCopy: Bool { rejectedHostBundle == Bundle.main.bundleURL.standardizedFileURL }
    var canRetryHostRegistration: Bool {
        brokerUnavailableMessage == nil && canRegisterHost(bundleURL: Bundle.main.bundleURL)
    }
    var onChange: (() -> Void)?
    var windowController: CompanionWindowController?
    private lazy var catalogSync = CompanionCatalogSync(request: { [weak self] operation, payload in
        guard let self else { throw CancellationError() }
        return try await self.readCurrentStatus(operation, payload: payload).data
    }, deliver: { [weak self] demand, snapshot in
        guard let self else { return }
        if demand.consumer == "launcher" {
            guard let trustID = demand.phone.trustID else { return }
            let origin = CompanionCatalogIdentity(deviceID: demand.phone.id, trustID: trustID)
            self.launcher?.acceptCompanionCatalog(serial: demand.serial, origin: origin, apps: snapshot.apps)
        } else { self.windowController?.acceptCatalog(snapshot, phone: demand.phone, complete: true) }
    }, report: { [weak self] demand, message in
        if demand.consumer == "companion" { self?.windowController?.catalogStatus(message, phone: demand.phone) }
        else if let trustID = demand.phone.trustID {
            let origin = CompanionCatalogIdentity(deviceID: demand.phone.id, trustID: trustID)
            self?.launcher?.reportCompanionCatalogStatus(message, serial: demand.serial, origin: origin)
        }
    }, progress: { [weak self] demand, snapshot in
        if demand.consumer == "companion" { self?.windowController?.acceptCatalog(snapshot, phone: demand.phone, complete: false) }
    }, isVisible: { [weak self] demand in
        self?.catalogDemands.contains { $0.origin == demand.origin && $0.consumer == demand.consumer && $0.serial == demand.serial } == true
    })
    private var lifecycle: Task<Void, Never>?
    private var brokerInstallation: Task<Void, Never>?
    private var hostRegistration: Task<Void, Never>?
    private var commands: [String: Task<Void, Never>] = [:]
    private struct AudioBinding {
        let deviceID: String
        let trustID: String?
        let serial: String
    }
    private var audioCommits: [String: AudioBinding] = [:]
    private var stoppingSessions = Set<String>()
    var isFinishingSessionStop: Bool { !stoppingSessions.isEmpty }
    private var receipts: [String: (String, [String: CompanionJSON])] = [:]
    private var receiptOrder: [String] = []
    private var lastStatusMS = -Double.infinity
    private var statusRequestRevision: UInt64 = 0
    private var appliedStatusRevision: UInt64 = 0
    private var lastPublishMS = -Double.infinity
    private var publishRevision: UInt64 = 0
    private var markedSessionFingerprint: [String]?
    private var stopped = false
    private var started = false
    private let generation: Double = 1
    private var publishedDeviceIDs = Set<String>()
    private var brokerSupportsLocalSessionStop = false
    private struct OfflinePublication: Equatable { let trustID: String?; let revision: UInt64 }
    private var offlinePublications: [String: OfflinePublication] = [:]
    private var commandWakeup: NSObjectProtocol?
    private var commandPollInFlight = false
    private var lastCommandPollMS = -Double.infinity

    init(launcher: LauncherController, broker: CompanionBrokerIPCClient = CompanionBrokerIPCClient(),
         fetchRelease: @escaping () async throws -> CompanionReleaseMetadata = {
             if BetaAccessPackagedPolicy.requiresActivation { return try await CompanionReleaseMetadata.fetchBeta() }
             return try await CompanionReleaseMetadata.fetch()
         },
         installBroker: @escaping (URL, URL) async throws -> Void = { executable, adb in
             try await CompanionBrokerInstaller.ensureInstalled(executable: executable, adb: adb)
         }) {
        self.launcher = launcher
        self.broker = broker
        self.fetchRelease = fetchRelease
        self.installBroker = installBroker
    }

    func start(installService: Bool = true) {
        guard !started else { return }; started = true
        commandWakeup = DistributedNotificationCenter.default().addObserver(forName: CompanionCommandWakeup.name, object: String(ProcessInfo.processInfo.processIdentifier), queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in try? await self?.pollCommands() }
        }
        if installService { startBrokerSetup() }
        lifecycle = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled, !self.stopped {
                guard self.brokerSetup.canReadStatus else {
                    try? await Task.sleep(for: .milliseconds(500))
                    continue
                }
                do {
                    if CompanionClock.nowMS() - self.lastStatusMS >= self.statusReadInterval * 1000 { try await self.refreshStatus() }
                    guard self.brokerUnavailableMessage == nil else {
                        try? await Task.sleep(for: .milliseconds(500))
                        continue
                    }
                    if CompanionClock.nowMS() - self.lastPublishMS >= self.statusWorkInterval * 1000 { try await self.publish() }
                    try await self.pollCommands()
                } catch {
                    // A publish or command error does not itself invalidate the
                    // status snapshot. Confirm reachability with a fresh status read.
                    if self.brokerUnavailableMessage == nil, !Task.isCancelled {
                        try? await self.refreshStatus()
                    }
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    func retryBrokerSetup() {
        guard canRetryBrokerSetup else { return }
        startBrokerSetup()
    }

    private func startBrokerSetup() {
        guard brokerInstallation == nil, let launcher, !launcher.isWrapper, !launcher.quitting else { return }
        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Runtime/bin/DroidAllyCompanionBroker")
        let development = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).deletingLastPathComponent().appendingPathComponent("DroidAllyCompanionBroker")
        let candidate = FileManager.default.isExecutableFile(atPath: executable.path) ? executable : development
        let adb = URL(fileURLWithPath: launcher.toolchain.adb)
        // A reply from before installation cannot certify the installed service.
        appliedStatusRevision = statusRequestRevision
        brokerConnectionIssue = nil
        brokerSetup = .installing
        brokerInstallation = Task { [weak self] in
            guard let self else { return }
            defer { self.brokerInstallation = nil }
            do {
                try await self.installBroker(candidate, adb)
                guard !Task.isCancelled, !self.stopped, self.launcher?.quitting == false else { return }
                self.brokerSetup = .verifying
                self.lastStatusMS = -Double.infinity
                self.brokerAvailabilityChanged()
                self.retryHostRegistration()
            } catch {
                guard !Task.isCancelled, !self.stopped, self.launcher?.quitting == false else { return }
                let detail = String(error.localizedDescription.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(250))
                self.brokerSetup = .failed("DroidAlly couldn’t set up its local companion service. \(detail) In Devices, choose Retry Local Service Setup.")
                self.brokerAvailabilityChanged()
            }
        }
        brokerAvailabilityChanged()
    }

    /// Fresh LaunchAgent bootstrap can precede its first usable IPC connection.
    /// This explicit mutation retries finitely; status reads never register a host.
    func retryHostRegistration(bundleURL: URL = Bundle.main.bundleURL) {
        guard canRegisterHost(bundleURL: bundleURL), let launcher else { return }
        hostRegistrationMessage = "Registering this installed Mac app for phone launch requests…"
        hostRegistration = Task { [weak self] in
            guard let self else { return }
            defer {
                self.hostRegistration = nil
                if !self.stopped { self.onChange?() }
            }
            for attempt in 0..<8 {
                guard !Task.isCancelled, !self.stopped, !launcher.quitting else { return }
                do {
                    let reply = try await self.broker.request(operation: "host_register", payload: ["app_path": .string(bundleURL.path)])
                    guard !Task.isCancelled, !self.stopped else { return }
                    guard reply.data["status"]?.string == "registered" else { throw CompanionBoundaryError("host_registration_unconfirmed", "The local service did not confirm Mac launch registration.") }
                    self.hostRegistrationMessage = "This installed DroidAlly app can reopen for phone launch requests."
                    return
                } catch {
                    guard !Task.isCancelled, !self.stopped else { return }
                    if let failure = error as? CompanionBoundaryError,
                       ["invalid_host_path", "unsafe_host_path", "invalid_host_bundle", "invalid_host_signature", "invalid_host_executable"].contains(failure.code) {
                        self.rejectedHostBundle = bundleURL.standardizedFileURL
                        self.hostRegistrationMessage = "DroidAlly couldn’t verify this running copy for phone launches. Quit this copy, reinstall DroidAlly in Applications, and open the installed app. Android app windows can still run here until you quit."
                        return
                    }
                    if attempt == 7 {
                        let detail = String(error.localizedDescription.prefix(250)).trimmingCharacters(in: CharacterSet(charactersIn: " ."))
                        self.hostRegistrationMessage = "Phone launch registration failed. \(detail). Keep DroidAlly open, then choose Retry Mac Launch Registration."
                        return
                    }
                    do { try await Task.sleep(nanoseconds: UInt64(min(2.0, 0.25 * pow(2.0, Double(attempt))) * 1_000_000_000)) }
                    catch { return }
                }
            }
        }
        onChange?()
    }

    private func canRegisterHost(bundleURL: URL) -> Bool {
        !stopped && brokerSetup.canReadStatus && !hostRegistrationInProgress && launcher?.isWrapper == false &&
            launcher?.quitting == false && bundleURL.pathExtension == "app" && rejectedHostBundle != bundleURL.standardizedFileURL
    }

    func refreshStatus() async throws {
        guard !stopped, brokerSetup.canReadStatus else { throw CancellationError() }
        statusRequestRevision += 1
        let revision = statusRequestRevision
        let reply: CompanionBrokerReply
        let snapshot: [CompanionJSON]
        do {
            reply = try await broker.request(operation: "status")
            guard let devices = reply.data["devices"]?.array else {
                throw CompanionBoundaryError("invalid_broker_status", "DroidAlly’s local service did not return device status.")
            }
            snapshot = devices
        } catch {
            guard !stopped, !Task.isCancelled, brokerSetup.canReadStatus else { throw CancellationError() }
            if revision > appliedStatusRevision {
                appliedStatusRevision = revision
                lastStatusMS = CompanionClock.nowMS()
                if brokerSetup == .verifying { brokerSetup = .idle }
                markStatusUnavailable()
            }
            throw error
        }
        guard !stopped, !Task.isCancelled, brokerSetup.canReadStatus else { throw CancellationError() }
        guard revision > appliedStatusRevision else { return }
        appliedStatusRevision = revision
        let recovered = brokerUnavailableMessage != nil
        if recovered {
            brokerSetup = .idle
            brokerConnectionIssue = nil
            statusEpoch = UUID()
            lastPublishMS = -Double.infinity
            offlinePublications.removeAll()
        }
        devices = snapshot.compactMap(CompanionDesktopDevice.init)
        let pairedDevices = Set(devices.filter(\.paired).map(\.id))
        publishedDeviceIDs.formIntersection(pairedDevices)
        offlinePublications = offlinePublications.filter { pairedDevices.contains($0.key) }
        cancelInvalidAudioCommits()
        brokerSupportsLocalSessionStop = reply.data["supports_local_session_stop"]?.bool == true
        pendingPairings = (reply.data["pending_pairings"]?.array ?? []).prefix(32).compactMap(CompanionDesktopPendingPairing.init)
        sessionSnapshot = (reply.data["sessions"]?.array ?? []).compactMap(\.object)
        lastStatusMS = CompanionClock.nowMS()
        let online = devices.filter(\.connected).count
        if online > 0 { statusMessage = "\(online) paired phone\(online == 1 ? "" : "s") connected" }
        else if !pendingPairings.isEmpty { statusMessage = "Phone approval needs local completion. In Connection, choose Finish Approved Pairing or Forget Pending Pairing." }
        else { statusMessage = "No paired companion connected. Existing Android app windows work independently." }
        launcher?.pollAudioControls()
        onChange?()
        if recovered || windowController == nil {launcher?.updateLauncherPresentation()}
        catalogVisibilityChanged()
    }
    private func markStatusUnavailable() {
        guard brokerConnectionIssue == nil else { return }
        let message = "DroidAlly can’t reach its local service on this Mac. Keep DroidAlly open while it retries. If this continues, quit and reopen DroidAlly."
        brokerConnectionIssue = message
        statusMessage = message
        brokerAvailabilityChanged()
    }
    private func brokerAvailabilityChanged() {
        statusEpoch = UUID()
        cancelInvalidAudioCommits()
        catalogVisibilityChanged()
        onChange?()
        launcher?.updateLauncherPresentation()
    }
    func readCurrentStatus(_ operation: String, payload: [String: CompanionJSON]) async throws -> CompanionBrokerReply {
        let epoch = statusEpoch
        guard !stopped, brokerUnavailableMessage == nil else { throw CancellationError() }
        let reply = try await broker.request(operation: operation, payload: payload)
        guard !stopped, !Task.isCancelled, statusEpoch == epoch else { throw CancellationError() }
        return reply
    }
    func device(for serial: String) -> CompanionDesktopDevice? { devices.first { $0.aliases.contains(serial) } }
    func catalogIdentity(for serial: String) -> CompanionCatalogIdentity? {
        guard !stopped, brokerUnavailableMessage == nil, let phone = device(for: serial),
              phone.connected, phone.paired, let trustID = phone.trustID else { return nil }
        return CompanionCatalogIdentity(deviceID: phone.id, trustID: trustID)
    }
    func configuration(_ value: SessionConfiguration, serial: String) -> SessionConfiguration { device(for: serial)?.profile.applying(to: value) ?? value }
    private var catalogDemands: [CompanionCatalogSync.Demand] {
        guard let launcher, !launcher.isWrapper, !stopped, brokerUnavailableMessage == nil else { return [] }
        var result: [CompanionCatalogSync.Demand] = []
        if launcher.deviceDiscoveryIssue == nil, launcher.window?.isVisible == true,
           launcher.window?.isMiniaturized != true, launcher.launcherUI?.currentSection == .apps,
           let device = launcher.selectedDevice, launcher.readySerials.contains(device.serial),
           launcher.hasCheckedAndroidAPI(for: device), launcher.unsupportedAppAPI == nil,
           let phone = self.device(for: device.serial) {
            result.append(.init(phone: phone, serial: device.serial, consumer: "launcher"))
        }
        if let panel = windowController, let id = panel.catalogDeviceID, let phone = devices.first(where: { $0.id == id }), let serial = (launcher.selectedDevice?.serial).flatMap({ phone.aliases.contains($0) ? $0 : nil }) ?? phone.aliases.first(where: { alias in launcher.devices.contains { $0.serial == alias && $0.state == "device" } }) {
            result.append(.init(phone: phone, serial: serial, consumer: "companion", receivesPartialCatalog: panel.catalogReceivesPartialResults))
        }
        return result
    }
    private var statusReadInterval: TimeInterval {
        if brokerUnavailableMessage != nil { return 1.5 }
        return catalogDemands.isEmpty ? statusWorkInterval : min(1, statusWorkInterval)
    }
    func catalogVisibilityChanged() {
        launcher?.reconcileCompanionAppCatalog(using: self)
        catalogSync.reconcile(catalogDemands)
    }
    func refreshCatalog(deviceID: String) { catalogSync.refresh(deviceID: deviceID, demands: catalogDemands) }
    var statusWorkInterval: TimeInterval {
        guard let launcher else { return CompanionPerformanceProfile.balanced.statusInterval }
        let serials = Set(launcher.sessions.values.map { $0.descriptor.device.serial } + [launcher.preferredSerial].compactMap { $0 })
        return devices.filter { phone in phone.connected && (!launcher.isWrapper || phone.aliases.contains(where: serials.contains)) }.map(\.profile.statusInterval).min() ?? CompanionPerformanceProfile.balanced.statusInterval
    }
    func markSessionsChanged() {
        guard let launcher else { return }
        let fingerprint = launcher.sessions.values.map { "\($0.descriptor.id.uuidString):\(launcher.sessionStates[$0.descriptor.id] ?? $0.state.rawValue)" }.sorted()
        guard fingerprint != markedSessionFingerprint else { return }
        markedSessionFingerprint = fingerprint; publishRevision &+= 1; lastPublishMS = -Double.infinity
    }
    func show() {
        launcher?.showWorkspace(.devices)
    }
    @discardableResult func ensureEmbeddedController() -> CompanionWindowController {
        if windowController == nil {windowController=CompanionWindowController(adapter:self,embedded:true)}
        return windowController!
    }

    private func publish() async throws {
        guard let launcher, !launcher.quitting else { return }
        let revision = publishRevision
        for phone in devices where phone.paired {
            let owned = launcher.sessions.values.filter { phone.aliases.contains($0.descriptor.device.serial) }
            let publishedBefore = publishedDeviceIDs.contains(phone.id)
            // Keep an offline owner visible and publish an empty set after its
            // last session closes. Older brokers still expect online reports.
            guard phone.connected || (brokerSupportsLocalSessionStop && (publishedBefore || !owned.isEmpty)) else { continue }
            // Main registers an empty cohort to receive Open. Wrappers register
            // only their immutable phone identity and owned sessions.
            let preferred = launcher.preferredSerial.flatMap { phone.aliases.contains($0) ? $0 : nil }
            guard !launcher.isWrapper || publishedBefore || !owned.isEmpty || preferred != nil else { continue }
            let offline = OfflinePublication(trustID: phone.trustID, revision: revision)
            if !phone.connected && offlinePublications[phone.id] == offline { continue }
            let serial = owned.first?.descriptor.device.serial ?? preferred ?? phone.serial
            let rows: [CompanionJSON] = owned.prefix(32).map { session in
                let d = session.descriptor
                let phase = launcher.sessionStates[d.id] == "disconnected" ? "reconnecting" : session.state.rawValue
                return .object(["session_id": .string(d.id.uuidString), "package_name": .string(d.application.packageName), "label": .string(d.application.name), "backend": .string(d.configuration.backend.rawValue), "phase": .string(phase)])
            }
            var payload: [String: CompanionJSON] = ["device_id": .string(phone.id), "serial": .string(serial),
                "role": .string(launcher.isWrapper ? "wrapper" : "launcher"), "command_protocol": .number(2),
                "supports_local_session_stop": .bool(true), "generation": .number(generation), "sessions": .array(rows)]
            if phone.connected {
                let audio = launcher.audioControls.presentation(for: serial)
                payload["audio_status"] = .object(["route": .string(audio.route == .macAndPhone ? "mac_and_phone" : audio.route.rawValue),
                    "phase": .string(audio.phase.rawValue), "message": .string(String(audio.message.prefix(512)))])
            }
            _ = try await broker.request(operation: "session_publish", payload: payload)
            publishedDeviceIDs.insert(phone.id)
            offlinePublications[phone.id] = phone.connected ? nil : offline
        }
        lastPublishMS = revision == publishRevision ? CompanionClock.nowMS() : -Double.infinity
    }
    private func pollCommands() async throws {
        guard brokerSetup == .idle, !publishedDeviceIDs.isEmpty, !commandPollInFlight, !stopped, CompanionClock.nowMS() - lastCommandPollMS >= 100 else { return }
        commandPollInFlight = true; lastCommandPollMS = CompanionClock.nowMS()
        defer { commandPollInFlight = false }
        let reply = try await broker.request(operation: "command_poll", payload: ["generation": .number(generation)])
        for value in reply.data["commands"]?.array ?? [] {
            guard let command = value.object, let id = command["id"]?.string, UUID(uuidString: id) != nil, commands[id] == nil else { continue }
            if let old = receipts[id] { try await acknowledge(id, status: old.0, result: old.1); continue }
            guard commands.count < 4 else { break }
            commands[id] = Task { [weak self] in
                guard let self else { return }
                defer {
                    self.commands.removeValue(forKey: id)
                    self.stoppingSessions.remove(id)
                    self.lastPublishMS = -Double.infinity
                }
                var status = "rejected", result: [String: CompanionJSON] = ["code": .string("cancelled")]
                do {
                    let admission = try await self.broker.request(operation: "command_admit", payload: ["command_id": .string(id), "generation": .number(self.generation)])
                    let phase = admission.data["status"]?.string ?? "unknown"
                    if phase == "accepted", admission.data["admitted"]?.bool == true, admission.data["execution_granted"]?.bool == true {
                        if command["kind"]?.string == "stop_session" { self.stoppingSessions.insert(id) }
                        result = try await self.apply(command, localSessionStop: admission.data["local_session_stop"])
                        status = "applied"
                    } else if phase == "accepted" {
                        // Admission is durable, but only its first one-time grant
                        // may execute. Another delivery cannot acknowledge or
                        // reject an effect that may already be in progress.
                        return
                    } else if ["applied", "rejected", "unknown"].contains(phase) {
                        // A durable prior outcome never causes an effect replay.
                        status = phase; result = admission.data["result"]?.object ?? [:]
                    } else { throw CompanionBoundaryError("command_not_admitted", "The local service did not admit this exact pending command.") }
                }
                catch { result = ["code": .string((error as? CompanionBoundaryError)?.code ?? "host_action_failed"), "message": .string(String(error.localizedDescription.prefix(350)))] }
                self.receipts[id] = (status, result); self.receiptOrder.append(id)
                if self.receiptOrder.count > 256 { self.receipts.removeValue(forKey: self.receiptOrder.removeFirst()) }
                if !self.stopped { do { try await self.acknowledge(id, status: status, result: result) } catch { /* Replay returns the saved result; action is never rerun. */ } }
            }
        }
    }
    private func acknowledge(_ id: String, status: String, result: [String: CompanionJSON]) async throws {
        let reply = try await broker.request(operation: "command_ack", payload: ["command_id": .string(id), "generation": .number(generation), "status": .string(status), "result": .object(result)])
        guard let canonical = reply.data["status"]?.string, ["applied", "rejected", "unknown"].contains(canonical) else { throw CompanionBoundaryError("invalid_command_receipt", "The local service did not confirm this action outcome.") }
        receipts[id] = (canonical, reply.data["result"]?.object ?? [:])
    }
    private func hasAudioBinding(_ binding: AudioBinding) -> Bool {
        guard brokerUnavailableMessage == nil, let launcher,
              launcher.devices.contains(where: { $0.serial == binding.serial && $0.state == "device" }) else { return false }
        return devices.contains { phone in
            phone.id == binding.deviceID && phone.connected && phone.paired && phone.trustID == binding.trustID &&
                phone.aliases.contains(binding.serial)
        }
    }
    private func cancelInvalidAudioCommits() {
        for (id, binding) in audioCommits where !hasAudioBinding(binding) {
            // Cancellation follows the existing command task to the storage
            // worker, which checks it immediately before publishing the write.
            commands[id]?.cancel()
        }
    }
    private func apply(_ command: [String: CompanionJSON], localSessionStop: CompanionJSON? = nil) async throws -> [String: CompanionJSON] {
        guard !stopped, !Task.isCancelled, let launcher, !launcher.quitting,
              let deviceID = command["device_id"]?.string,
              let kind = command["kind"]?.string, let payload = command["payload"]?.object else { throw CompanionBoundaryError("phone_unavailable", "The paired authorized Android device is unavailable.") }
        guard command["generation"]?.number == generation, let rawDeadline = command["continuous_deadline"]?.object,
              let bootID = rawDeadline["boot_id"]?.string, let issuedMS = rawDeadline["issued_ms"]?.number, let expiresMS = rawDeadline["expires_ms"]?.number,
              let deadline = try? CompanionCommandDeadline(issuedMS: issuedMS, expiresMS: expiresMS, bootID: bootID), deadline.isValid else { throw CompanionBoundaryError("command_expired", "This command expired or belongs to an older Mac owner.") }
        let checkAdmission: () throws -> Void = { [weak self] in
            guard let self, !self.stopped, !Task.isCancelled, !launcher.quitting, deadline.isValid else { throw CompanionBoundaryError("command_expired", "The request expired before DroidAlly could apply it.") }
        }
        if let localSessionStop {
            // Only the broker's admission response can carry this scope. A
            // similarly named phone command payload never enters this branch.
            guard kind == "stop_session", let grant = localSessionStop.object,
                  grant["device_id"]?.string == deviceID, publishedDeviceIDs.contains(deviceID),
                  let raw = payload["session_id"]?.string, let sessionID = UUID(uuidString: raw),
                  grant["session_id"]?.string.flatMap(UUID.init(uuidString:)) == sessionID,
                  let trust = grant["trust_id"]?.string, let trustID = UUID(uuidString: trust),
                  let grantedAliases = grant["aliases"]?.array, !grantedAliases.isEmpty else {
                throw CompanionBoundaryError("invalid_local_stop", "DroidAlly couldn’t verify the exact Mac session for Stop. Refresh Sessions and try again.")
            }
            if let phone = devices.first(where: { $0.id == deviceID }),
               !phone.paired || phone.trustID.flatMap(UUID.init(uuidString:)) != trustID {
                throw CompanionBoundaryError("trust_changed", "The saved pairing changed. Refresh Sessions before stopping this Mac app.")
            }
            return try await stopOwnedSession(sessionID, launcher: launcher, aliases: grantedAliases.compactMap(\.string), admissionCheck: checkAdmission)
        }
        // A persisted-command wake can precede the next periodic status read
        // after reconnect. Refresh that cache once; never replay an effect or
        // replace the independent authorized-ADB-device check with a hint.
        if brokerUnavailableMessage != nil || !devices.contains(where: { $0.id == deviceID && $0.connected && $0.paired }) {
            try await refreshStatus()
            try checkAdmission()
        }
        guard brokerUnavailableMessage == nil, let phone = devices.first(where: { $0.id == deviceID && $0.connected && $0.paired }),
              let device = launcher.devices.first(where: { phone.aliases.contains($0.serial) && $0.state == "device" }) else { throw CompanionBoundaryError("phone_unavailable", "The paired authorized Android device is unavailable.") }
        let audioBinding = AudioBinding(deviceID: deviceID, trustID: phone.trustID, serial: device.serial)
        func checkAudioAdmission() throws {
            try checkAdmission()
            guard hasAudioBinding(audioBinding) else {
                throw CompanionBoundaryError("phone_unavailable", "The paired authorized Android device is unavailable.")
            }
        }
        func applyAudioCommit(_ effect: () async throws -> Void) async throws {
            try checkAudioAdmission()
            guard let id = command["id"]?.string, commands[id] != nil else {
                throw CompanionBoundaryError("phone_unavailable", "The paired authorized Android device is unavailable.")
            }
            audioCommits[id] = audioBinding
            defer { audioCommits.removeValue(forKey: id) }
            try await effect()
        }
        let checkAudioCommit: @Sendable () throws -> Void = {
            try Task.checkCancellation()
            guard deadline.isValid else { throw CompanionBoundaryError("command_expired", "The request expired before DroidAlly could apply it.") }
        }
        if BetaAccessPackagedPolicy.requiresActivation,
           kind == "run_preset" || kind == "open_app" {
            try checkAdmission()
            try await launcher.betaAccess.requireAccess(showPanel: false)
            try checkAudioAdmission()
        }
        // Commands carry only the canonical phone ID; the explicit serial is
        // selected from that broker-verified alias set, never from the payload.
        switch kind {
        case "share_text", "share_url", "clipboard_text":
            let action = try CompanionShareAction.validated(kind: kind, payload: payload)
            guard let text = payload["text"]?.string else { throw CompanionBoundaryError("invalid_content", "Shared text is unavailable.") }
            try checkAdmission()
            switch action {
            case .send: return ["phase": .string("received_inbox")]
            case .copy:
                NSPasteboard.general.clearContents()
                guard NSPasteboard.general.setString(text, forType: .string) else { throw CompanionBoundaryError("clipboard_unavailable", "The Mac clipboard did not accept the shared text.") }
                return ["phase": .string("copied_on_mac")]
            case .open:
                guard let url = URL(string: text), NSWorkspace.shared.open(url) else { throw CompanionBoundaryError("open_failed", "The Mac did not accept the web link.") }
                return ["phase": .string("opened_on_mac")]
            }
        case "run_preset":
            let preset = try CompanionDesktopPreset(payload: payload)
            guard !launcher.isWrapper, let id = command["id"]?.string else { throw CompanionBoundaryError("launcher_unavailable", "Open the updated Mac launcher to use a desktop preset.") }
            var completed = 0, step = "profile", audioPreferenceSaved = false, audioOutputConfirmed = false
            let route = preset.audioRoute == "mac_and_phone" ? DeviceAudioRoute.macAndPhone : DeviceAudioRoute(rawValue: preset.audioRoute)!
            do {
                try checkAdmission()
                _ = try await broker.request(operation: "command_profile_commit", payload: ["device_id": .string(deviceID), "command_id": .string(id), "generation": .number(generation)])
                try await refreshStatus(); completed += 1
                step = "audio"
                try await applyAudioCommit {
                    try await launcher.audioControls.setRoute(route, serial: device.serial, beforeCommit: checkAudioCommit)
                }
                audioPreferenceSaved = true
                var child = command
                for package in preset.packages {
                    step = "app"
                    child["kind"] = .string("open_app"); child["payload"] = .object(["package_name": .string(package)])
                    try checkAdmission(); _ = try await apply(child); completed += 1
                }
                step = "audio_confirmation"
                let audio = try await waitForAudio(route, serial: device.serial, launcher: launcher, deadline: deadline,
                                                   preferenceSaved: true, checkObservation: checkAudioAdmission)
                guard audio["output_confirmed"]?.bool != false else {
                    return ["phase": .string("preset_partial"), "completed_steps": .number(Double(completed)), "failed_step": .string(step),
                            "intent_committed": .bool(true), "output_confirmed": .bool(false), "message": audio["message"] ?? .string("Audio preference saved. Check the Mac before repeating the preset.")]
                }
                audioOutputConfirmed = true
                completed += 1
                if preset.screenOff {
                    step = "phone_display"
                    child["kind"] = .string("set_screen_power"); child["payload"] = .object(["off": .bool(true)])
                    try checkAdmission(); _ = try await apply(child); completed += 1
                }
                return ["phase": .string("preset_completed"), "completed_steps": .number(Double(completed))]
            } catch {
                // Earlier effects remain real. Never turn a partially applied preset
                // into an automatic replay of its already-opened applications.
                var outcome: [String: CompanionJSON] = ["phase": .string("preset_partial"), "completed_steps": .number(Double(completed)), "failed_step": .string(step),
                    "code": .string((error as? CompanionBoundaryError)?.code ?? "preset_step_failed"), "message": .string(String(error.localizedDescription.prefix(350)))]
                if audioPreferenceSaved {
                    outcome["intent_committed"] = .bool(true)
                    outcome["output_confirmed"] = .bool(audioOutputConfirmed)
                }
                return outcome
            }
        case "open_app":
            guard !launcher.isWrapper, let package = payload["package_name"]?.string else { throw CompanionBoundaryError("launcher_unavailable", "Open DroidAlly on the Mac to launch an app.") }
            try AndroidDiscovery.validatePackage(package)
            let app = launcher.appsDeviceSerial == device.serial ? launcher.applications.first(where: { $0.packageName == package }) : nil
            let value = app ?? AndroidApplication(packageName: package, name: package)
            let config = configuration(SessionConfiguration(backend: launcher.backend, showSystemDecorations: (try? DroidAllyPreferences.load().showAndroidSystemDecorations) ?? true), serial: device.serial)
            guard let session = await launcher.launch(device: device, app: value, configuration: config, admissionCheck: checkAdmission), session.state == .running else { throw CompanionBoundaryError("launch_failed", "The Android app did not reach a running Mac window. See DroidAlly diagnostics.") }
            return ["session_id": .string(session.descriptor.id.uuidString), "phase": .string("running")]
        case "stop_session":
            guard let id = payload["session_id"]?.string.flatMap(UUID.init(uuidString:)) else { throw CompanionBoundaryError("session_unavailable", "This process no longer owns that Android session.") }
            return try await stopOwnedSession(id, launcher: launcher, aliases: phone.aliases, admissionCheck: checkAdmission)
        case "set_audio_route":
            let raw = payload["route"]?.string ?? payload["audio_route"]?.string ?? ""
            let route = raw == "mac_and_phone" ? DeviceAudioRoute.macAndPhone : DeviceAudioRoute(rawValue: raw)
            guard let route else { throw CompanionBoundaryError("invalid_route", "Choose Mac, Phone or Mac + Phone.") }
            if route != .phone, BetaAccessPackagedPolicy.requiresActivation {
                try await launcher.betaAccess.requireAccess(showPanel: false)
            }
            try await applyAudioCommit {
                try await launcher.audioControls.setRoute(route, serial: device.serial, beforeCommit: checkAudioCommit)
            }
            return try await waitForAudio(route, serial: device.serial, launcher: launcher, deadline: deadline,
                                          preferenceSaved: true, checkObservation: checkAudioAdmission)
        case "retry_audio":
            await launcher.audioControls.refreshPreferenceSnapshot()
            let route = launcher.audioControls.presentation(for: device.serial).route
            if route != .phone, BetaAccessPackagedPolicy.requiresActivation {
                try await launcher.betaAccess.requireAccess(showPanel: false)
            }
            try await applyAudioCommit {
                guard route != .phone else { throw CompanionBoundaryError("phone_audio_selected", "Phone audio is selected. Choose Mac or Mac + Phone before retrying Mac output.") }
                try await launcher.audioControls.retry(serial: device.serial, expectedRoute: route, beforeRetry: checkAudioCommit)
            }
            return try await waitForAudio(route, serial: device.serial, launcher: launcher, deadline: deadline,
                                          preferenceSaved: false, checkObservation: checkAudioAdmission)
        case "set_screen_power":
            guard let off = payload["off"]?.bool else { throw CompanionBoundaryError("invalid_screen_power", "The phone screen request must specify off as true or false.") }
            let power = PhoneDisplayPower(toolchain: launcher.toolchain)
            _ = try DroidAllyPreferences.update { preferences in if off { preferences.screenOffDeviceSerials.insert(device.serial) } else { preferences.screenOffDeviceSerials.remove(device.serial) } }
            let actual = try await (off ? power.setScreenOffIfRequested(device: device) : power.turnScreenOn(device: device))
            guard (off && actual == .offVerified) || (!off && actual == .onVerified) else { throw CompanionBoundaryError("screen_superseded", "A newer phone-screen request superseded this action.") }
            launcher.refreshSharedPreferences()
            launcher.pollPhoneDisplayControls()
            return ["state": .string(off ? "off" : "on"), "verified": .bool(true)]
        case "set_profile":
            guard let raw = payload["profile"]?.string, CompanionPerformanceProfile(rawValue: raw) != nil else { throw CompanionBoundaryError("invalid_profile", "Unsupported performance profile.") }
            guard let id = command["id"]?.string else { throw CompanionBoundaryError("invalid_command", "Missing admitted profile command.") }
            _ = try await broker.request(operation: "command_profile_commit", payload: ["device_id": .string(deviceID), "command_id": .string(id), "generation": .number(generation)])
            try await refreshStatus(); return ["profile": .string(raw), "applies_to": .string("new_sessions")]
        case "set_export":
            guard !launcher.isWrapper, let package = payload["package_name"]?.string, let selected = payload["selected"]?.bool else { throw CompanionBoundaryError("launcher_unavailable", "Open DroidAlly on the Mac to update Spotlight apps.") }
            try AndroidDiscovery.validatePackage(package)
            return try await launcher.applyCompanionExport(device: device, package: package, selected: selected, admissionCheck: checkAdmission)
        case "diagnostics_request": return ["broker": .string("connected"), "owned_sessions": .number(Double(launcher.sessions.count)), "content_included": .bool(false)]
        default: throw CompanionBoundaryError("unsupported_command", "This Mac does not support that companion action.")
        }
    }
    private func stopOwnedSession(_ id: UUID, launcher: LauncherController, aliases: [String],
                                  admissionCheck: () throws -> Void) async throws -> [String: CompanionJSON] {
        guard let session = launcher.sessions[id], aliases.contains(session.descriptor.device.serial) else {
            throw CompanionBoundaryError("session_unavailable", "This Mac app no longer owns that Android session. Refresh Sessions to see what’s running.")
        }
        try admissionCheck()
        launcher.close(id, reason: "companion_stop")
        await session.stopAndWait()
        return ["session_id": .string(id.uuidString), "phase": .string("stopped")]
    }

    private func waitForAudio(_ route: DeviceAudioRoute, serial: String, launcher: LauncherController,
                              deadline: CompanionCommandDeadline, preferenceSaved: Bool,
                              checkObservation: () throws -> Void) async throws -> [String: CompanionJSON] {
        let controls = launcher.audioControls
        let stopAt = min(deadline.expiresMS, CompanionClock.nowMS() + 24_000)
        var nextRead = -Double.infinity
        func observe() -> CompanionAudioReceipt? {
            CompanionAudioReceipt.observe(route, state: controls.presentation(for: serial), sessionActive: controls.hasActiveSession(for: serial))
        }
        while CompanionClock.nowMS() < stopAt {
            do { try checkObservation() }
            catch { return try CompanionAudioReceipt.interrupted.result(route: route, preferenceSaved: preferenceSaved) }
            // Reuse playback status, refresh shared intent at a bounded cadence,
            // and confirm terminal observations against a fresh preference read.
            if CompanionClock.nowMS() >= nextRead || observe() != nil {
                await controls.refreshPreferenceSnapshot()
                do { try checkObservation() }
                catch { return try CompanionAudioReceipt.interrupted.result(route: route, preferenceSaved: preferenceSaved) }
                guard CompanionClock.nowMS() < stopAt else { break }
                nextRead = CompanionClock.nowMS() + 1_000
                if let receipt = observe() { return try receipt.result(route: route, preferenceSaved: preferenceSaved) }
            }
            do { try await Task.sleep(for: .milliseconds(150)) }
            catch { return try CompanionAudioReceipt.interrupted.result(route: route, preferenceSaved: preferenceSaved) }
        }
        return try CompanionAudioReceipt.timedOut.result(route: route, preferenceSaved: preferenceSaved)
    }

    func shutdown() async {
        guard !stopped else { return }; stopped = true; lifecycle?.cancel(); brokerInstallation?.cancel(); hostRegistration?.cancel()
        if let commandWakeup { DistributedNotificationCenter.default().removeObserver(commandWakeup); self.commandWakeup = nil }
        catalogSync.shutdown(); windowController?.shutdown()
        for task in commands.values { task.cancel() }
        await broker.invalidate()
        for task in commands.values { await task.value }
        if let brokerInstallation { await brokerInstallation.value }
        if let lifecycle { await lifecycle.value }
        if let hostRegistration { await hostRegistration.value }
    }
}
