import Foundation
import Darwin

public final class CompanionBrokerService: NSObject, NSXPCListenerDelegate {
    private let engine: CompanionBrokerEngine
    private let testNonce: String?
    public override convenience init() {
        self.init(
            directory: CompanionBrokerIPC.directory, nonce: nil, automaticReconnect: true,
            managedPaths: .userDefault, betaAccess: BetaAccessPackagedPolicy.makeBroker()
        )
    }
    public convenience init(directory: URL, nonce: String? = nil, automaticReconnect: Bool = true, managedPaths: ManagedAppsPaths = .userDefault) {
        self.init(directory: directory, nonce: nonce, automaticReconnect: automaticReconnect, managedPaths: managedPaths, betaAccess: .unrestricted())
    }
    init(directory: URL, nonce: String?, automaticReconnect: Bool, managedPaths: ManagedAppsPaths, betaAccess: BetaBrokerAccess) {
        engine = CompanionBrokerEngine(
            directory: directory, automaticReconnect: automaticReconnect, managedPaths: managedPaths, betaAccess: betaAccess
        )
        testNonce = nonce
        super.init()
        Task { await engine.start() }
    }
    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == geteuid(), let owner = CompanionBrokerOwner.live(connection.processIdentifier) else { return false }
        connection.exportedInterface = NSXPCInterface(with: CompanionBrokerXPCProtocol.self)
        connection.exportedObject = CompanionBrokerEndpoint(engine: engine, owner: owner, nonce: testNonce)
        connection.resume(); return true
    }
    public func shutdown() async { await engine.shutdown() }
}
private final class CompanionBrokerEndpoint: NSObject, CompanionBrokerXPCProtocol {
    let engine: CompanionBrokerEngine; let owner: CompanionBrokerOwner; let nonce: String?
    init(engine: CompanionBrokerEngine, owner: CompanionBrokerOwner, nonce: String?) { self.engine = engine; self.owner = owner; self.nonce = nonce }
    func exchange(_ request: Data, reply: @escaping (Data) -> Void) {
        guard request.count <= CompanionBrokerIPC.maximumBytes else { reply(Self.failure("payload_too_large")); return }
        Task {
            let result: CompanionBrokerReply
            do {
                let input = try JSONDecoder().decode(CompanionBrokerRequest.self, from: request)
                guard input.version == 1, input.operation.utf8.count <= 64,
                      CompanionBrokerIPC.constantTimeEqual(input.nonce, try nonce ?? CompanionBrokerIPC.nonce()), owner.isAlive else { throw CompanionBoundaryError("unauthorized_ipc", "Companion IPC authentication failed.") }
                result = await engine.exchange(input, owner: owner)
            } catch {
                result = .init(requestID: (try? JSONDecoder().decode(CompanionBrokerRequest.self, from: request).requestID) ?? UUID(), error: error as? CompanionBoundaryError ?? .init("invalid_request", "Invalid companion service request."))
            }
            let output = (try? JSONEncoder().encode(result)) ?? Self.failure("encoding_failed")
            reply(output.count <= CompanionBrokerIPC.maximumBytes ? output : Self.failure("response_too_large", requestID: result.requestID))
        }
    }
    static func failure(_ code: String, requestID: UUID = UUID()) -> Data { (try? JSONEncoder().encode(CompanionBrokerReply(requestID: requestID, error: .init(code, "Companion service rejected the request.")))) ?? Data() }
}
private struct BrokerDevice: Codable {
    let deviceID: String
    var name: String
    var aliases: [String]
    var preferredSerial: String
    var trustID: String?
    var epoch: String?
    var sequence: Int64
    var profile: String
    var exportSelection: [String: Bool]
    var enabled: Bool = true
    var lastError: String? = nil
    var catalogChangeToken: String? = nil
    var lastCatalogEventID: String? = nil
}
private struct BrokerInbox: Codable {
    let id: String; let deviceID: String; let kind: String; let created: Date
    var payload: [String: CompanionJSON]
    var trustID: String? = nil
}
private struct BrokerStopAll: Codable {
    let id: String; let deviceID: String; let children: [String]; let expires: Date; var delivered: Bool; let phoneReceipt: Bool?
    var terminalStatus: String? = nil
    var receiptSuppressed: Bool? = nil
}
private struct BrokerPendingAdmission: Codable {
    let id: UUID; let deviceID: String; let trustID: String; let serverPin: String; let serial: String; let expires: Date
    var deadlineBootID: String? = nil
    var deadlineMS: Double? = nil
    var phase: String
}
private struct BrokerStorage: Codable {
    var macID = UUID()
    var devices: [BrokerDevice] = []
    var registry = CompanionBrokerRegistry()
    var inbox: [BrokerInbox] = []
    var stopAll: [BrokerStopAll] = []
    var hostApplication: CompanionBrokerHostApplication?
    var localCommands: [String] = []
    var pendingAdmissions: [BrokerPendingAdmission] = []
    enum CodingKeys: String, CodingKey { case macID, devices, registry, inbox, stopAll, hostApplication, localCommands, pendingAdmissions }
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        macID = try c.decode(UUID.self, forKey: .macID); devices = try c.decode([BrokerDevice].self, forKey: .devices)
        registry = try c.decode(CompanionBrokerRegistry.self, forKey: .registry); inbox = try c.decode([BrokerInbox].self, forKey: .inbox)
        stopAll = try c.decodeIfPresent([BrokerStopAll].self, forKey: .stopAll) ?? []
        hostApplication = try c.decodeIfPresent(CompanionBrokerHostApplication.self, forKey: .hostApplication)
        localCommands = try c.decodeIfPresent([String].self, forKey: .localCommands) ?? []
        pendingAdmissions = try c.decodeIfPresent([BrokerPendingAdmission].self, forKey: .pendingAdmissions) ?? []
    }
}
private enum BrokerOwnedForward {
    case adb(CompanionForward)
    #if DEBUG
    case test(URL)
    #endif
    var baseURL:URL {
        switch self {
        case .adb(let forward):return forward.baseURL
        #if DEBUG
        case .test(let url):return url
        #endif
        }
    }
    func close() async throws {
        switch self {
        case .adb(let forward):try await forward.close()
        #if DEBUG
        case .test:break
        #endif
        }
    }
}
private struct BrokerTransport {
    let serial: String; let hello: CompanionHello; let forward: BrokerOwnedForward; let client: CompanionClient; let generation: UUID; let serverPin: String
    var verified: Bool
    var admissionExpiryMS = CompanionClock.nowMS() + 120_000
}
private enum BrokerTransferAction: String {
    case begin, status, chunk, download, commit, receipt, cancel

    static func resolve(_ operation: String, payload: [String: CompanionJSON]) -> Self? {
        if operation == "transfer_scoped" {
            return payload["action"]?.string.flatMap(Self.init(rawValue:))
        }
        guard operation.hasPrefix("transfer_") else { return nil }
        return Self(rawValue: String(operation.dropFirst("transfer_".count)))
    }

    var usesBulkLane: Bool { self == .chunk || self == .download || self == .commit }
    var isRead: Bool { self == .status || self == .download }
}
private struct BrokerPair {
    let id: String; let serial: String; let secret: String; let deviceID: String; let expires: Date
    let expiresContinuousMS: Double
    let deadlineBootID: String
    var isValid: Bool { deadlineBootID == CompanionClock.bootID && CompanionClock.nowMS() < expiresContinuousMS }
    let comparisonCode: String
    let macName: String
    let transportGeneration: UUID
    let serverPin: String
    let trustEpoch: UUID
}
private struct BrokerIPCCached {
    let request: CompanionBrokerRequest; let owner: CompanionBrokerOwner; let reply: CompanionBrokerReply?; let created: Date
}
private enum BrokerTerminalReceipt {
    case command(String), stopAll(String)

    var id: String {
        switch self { case .command(let id), .stopAll(let id): return id }
    }
}
private struct BrokerReconnectTarget {
    let deviceID: String
    let serial: String
    let trustID: String
    let epoch: UUID
}
/// Sole phone connection/credential owner. Persistent work survives GUI termination.
public actor CompanionBrokerEngine {
    private var storage = BrokerStorage() { didSet { journalNeedsEncoding = true } }
    private var journalNeedsEncoding = true
    private var transports: [String: BrokerTransport] = [:]
    private var connecting = Set<String>()
    private var pairings: [String: BrokerPair] = [:]
    private var pollers: [String: Task<Void, Never>] = [:]
    private var pollerTokens: [String: UUID] = [:]
    private var maintenance: Task<Void, Never>?
    private var phoneMaintenance: [String: Task<Void, Never>] = [:]
    private var discovery: Task<Void, Never>?
    private var reconnecting: [String: Task<Void, Never>] = [:]
    private var receiptRetry: [String: (attempt: Int, nextMS: Double)] = [:]
    private var retiringForwards: [UUID: BrokerOwnedForward] = [:]
    private var startingForwards: [UUID: BrokerOwnedForward] = [:]
    private var forwardRetries: [UUID: (attempt: Int, next: Date)] = [:]
    private var forwardReaper: Task<Void, Never>?
    #if DEBUG
    var retiringForwardCount: Int { retiringForwards.count }
    var queuedControlCount: Int { get async { await scheduler.waitingCount } }
    #endif
    private var receipts: [UUID: BrokerIPCCached] = [:]
    private var pending = Set<UUID>()
    private var cancelled = Set<UUID>()
    private let scheduler = BrokerScheduler()
    private var persistenceFailure = false
    private var persistedBytes: Data?
    private var notifiedCommands = Set<String>()
    private var persistedFingerprint: CompanionBrokerJournal.Fingerprint?
    private var stopping = false
    private var shutdownFinished = false
    private var iconCache: [String: Data] = [:]
    private var iconCacheOrder: [String] = []
    private var reconnectAttempts: [String: Int] = [:]
    private var retryAfter: [String: Double] = [:]
    private var lastDiscoveryMS = -Double.infinity
    private var publishedStates: [String: (generation: UUID, completedMS: Double, fingerprint: String)] = [:]
    private var trustEpochs: [String: UUID] = [:]
    private var hostBootstrap: Task<Void, Error>?
    private var audioStatuses: [String: (CompanionBrokerOwner, Int64, Date, [String: CompanionJSON])] = [:]
    private let catalog: ManagedAppCatalog
    private let directory: URL
    private let automaticReconnect: Bool
    private let betaAccess: BetaBrokerAccess
    private var initialized = false
    private var ownerLease: Int32 = -1
    #if DEBUG
    private var testingHooks:CompanionBrokerTestingHooks?
    init(directory:URL,automaticReconnect:Bool=false,managedPaths:ManagedAppsPaths,testingHooks:CompanionBrokerTestingHooks) {self.directory=directory;self.automaticReconnect=automaticReconnect;catalog=ManagedAppCatalog(paths:managedPaths);self.testingHooks=testingHooks;betaAccess = .unrestricted()}
    #endif
    public init(directory: URL = CompanionBrokerIPC.directory, automaticReconnect: Bool = true, managedPaths: ManagedAppsPaths = .userDefault) {
        self.directory = directory; self.automaticReconnect = automaticReconnect; catalog = ManagedAppCatalog(paths: managedPaths)
        betaAccess = .unrestricted()
    }
    init(directory: URL, automaticReconnect: Bool, managedPaths: ManagedAppsPaths, betaAccess: BetaBrokerAccess) {
        self.directory = directory; self.automaticReconnect = automaticReconnect; catalog = ManagedAppCatalog(paths: managedPaths)
        self.betaAccess = betaAccess
    }
    private var storageURL: URL { directory.appendingPathComponent("state.json") }
    public func start() async {
        do {
            try CompanionBrokerIPC.prepareDirectory(directory)
            if directory == CompanionBrokerIPC.directory { _ = try CompanionBrokerIPC.nonce(create: true) }
            ownerLease = open(directory.appendingPathComponent("owner.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
            var ownerInfo = stat()
            guard ownerLease >= 0, fstat(ownerLease, &ownerInfo) == 0, ownerInfo.st_uid == geteuid(), ownerInfo.st_mode & S_IFMT == S_IFREG, ownerInfo.st_mode & 0o077 == 0, flock(ownerLease, LOCK_EX | LOCK_NB) == 0 else { throw CompanionBoundaryError("broker_already_running", "Another companion broker already owns this user session.") }
            let fd = open(storageURL.path, O_RDONLY | O_NOFOLLOW)
            if fd >= 0 {
                defer { close(fd) }; var st = stat()
                guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_mode & S_IFMT == S_IFREG, st.st_mode & 0o077 == 0, st.st_size <= 4_194_304 else { throw CompanionBoundaryError("unsafe_broker_state", "Companion state has unsafe ownership or size.") }
                let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
                storage = try JSONDecoder().decode(BrokerStorage.self, from: data)
                guard storage.devices.count <= 32, storage.inbox.count <= 64, storage.pendingAdmissions.count <= 32, storage.registry.sessions.count <= 128 else { throw CompanionBoundaryError("invalid_broker_state", "Companion state exceeds its bounds.") }
                pruneRegistry()
            } else if errno != ENOENT { throw CompanionBoundaryError("unsafe_broker_state", "Companion state could not be opened safely.") }
            // Persist the Mac identity before any phone can approve it.
            try persist()
        } catch { persistenceFailure = true }
        if automaticReconnect && !persistenceFailure {
            #if DEBUG
            if testingHooks?.discoverDevices == nil { try? await CompanionForward.recoverAbandoned(adbPath: Toolchain().adb) }
            #else
            try? await CompanionForward.recoverAbandoned(adbPath: Toolchain().adb)
            #endif
        }
        initialized = true
        maintenance = Task { [weak self] in
            while !Task.isCancelled {
                await self?.maintain()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }
    public func shutdown() async {
        stopping = true
        await betaAccess.shutdown()
        let background = Array(phoneMaintenance.values) + Array(reconnecting.values)
        maintenance?.cancel(); discovery?.cancel()
        for task in background { task.cancel() }
        for task in pollers.values { task.cancel() }
        pollers.removeAll(); pollerTokens.removeAll()
        for task in background { await task.value }
        await discovery?.value
        for serial in Array(transports.keys) { _ = removeTransport(serial: serial) }
        for (generation, forward) in startingForwards { retiringForwards[generation] = forward }
        startingForwards.removeAll()
        let deadline = Date().addingTimeInterval(10)
        for (generation, forward) in retiringForwards {
            guard Date() < deadline else { break }
            _ = await retireForward(forward, generation: generation)
        }
        shutdownFinished = true
        releaseStoppedOwner()
    }
    private func releaseStoppedOwner() {
        guard stopping, shutdownFinished, pending.isEmpty else { return }
        if ownerLease >= 0 { flock(ownerLease, LOCK_UN); close(ownerLease); ownerLease = -1 }
    }
    public func exchange(_ input: CompanionBrokerRequest, owner: CompanionBrokerOwner) async -> CompanionBrokerReply {
        guard initialized else { return .init(requestID: input.requestID, error: .init("broker_starting", "Companion service is starting. Retry shortly.", retryable: true)) }
        guard !stopping else { return .init(requestID: input.requestID, error: .init("broker_stopping", "Companion service is stopping. Retry after it restarts.", retryable: true)) }
        if let receipt = receipts[input.requestID] {
            guard receipt.owner == owner, receipt.request.operation == input.operation, receipt.request.payload == input.payload else { return .init(requestID: input.requestID, error: .init("request_conflict", "A request identity was reused with different content.")) }
            // An execution grant is a one-time delivery, not a replayable
            // receipt. Recompute canonical state without granting it again.
            if input.operation != "command_admit", let reply = receipt.reply {
                if input.operation == "transfer_scoped" {
                    do { _ = try scopedTransferTrust(input.payload, deviceID: uuid(input.payload, "device_id")) }
                    catch let error as CompanionBoundaryError { return .init(requestID: input.requestID, error: error) }
                    catch { return .init(requestID: input.requestID, error: .init("invalid_request", "Invalid scoped transfer request.")) }
                }
                return reply
            }
        }
        guard !pending.contains(input.requestID), pending.count < 64 else { return .init(requestID: input.requestID, error: .init("request_pending", "Companion request is already running or the service is busy.", retryable: true)) }
        guard !persistenceFailure else { return .init(requestID: input.requestID, error: .init("broker_storage_unavailable", "Companion state is unavailable. Existing Android windows remain usable.")) }
        pending.insert(input.requestID)
        let result: CompanionBrokerReply
        do {
            let data = try await perform(input.operation, input.payload, requestID: input.requestID, owner: owner)
            result = .init(requestID: input.requestID, data: data)
        } catch {
            result = .init(requestID: input.requestID, error: error as? CompanionBoundaryError ?? .init("operation_failed", "Companion operation failed. Retry or inspect connection status.", retryable: true))
        }
        pending.remove(input.requestID)
        releaseStoppedOwner()
        if Self.remembersRequest(input) {
            // The same verified download can be acknowledged after reconnect.
            // Bind retries to the original request without freezing a failure.
            let failedTransferReceipt = BrokerTransferAction.resolve(input.operation, payload: input.payload) == .receipt && result.error != nil
            let reply = failedTransferReceipt ? nil : result
            receipts[input.requestID] = .init(request: input, owner: owner, reply: reply, created: Date())
            if receipts.count > 512 { for key in receipts.sorted(by: { $0.value.created < $1.value.created }).prefix(receipts.count - 512).map(\.key) { receipts.removeValue(forKey: key) } }
        }
        return result
    }
    private static func remembersRequest(_ input: CompanionBrokerRequest) -> Bool {
        // Admission is current authority, and browser callbacks contain a
        // single-use code. Neither belongs in the general IPC receipt cache.
        if BetaBrokerOperation(rawValue: input.operation) != nil { return false }
        if let action = BrokerTransferAction.resolve(input.operation, payload: input.payload) {
            return action != .chunk && action != .download && (input.operation != "transfer_scoped" || !action.isRead)
        }
        switch input.operation {
        case "catalog", "catalog_changes", "export_selection_get", "inbox_list", "command_poll", "notification_policy_get",
             "begin_pair", "clipboard_send", "share_send", "notification_reply", "notification_preferences", "transfer_scoped":
            // Recheck authority on current reads and avoid duplicating handoff
            // content or pairing secrets in the IPC receipt cache.
            return false
        case "command":
            switch input.payload["kind"]?.string {
            case "open_app", "stop_session", "set_audio_route", "set_profile", "diagnostics_request": return true
            default: return false
            }
        default: return true
        }
    }
    private func perform(_ operation: String, _ p: [String: CompanionJSON], requestID: UUID, owner: CompanionBrokerOwner) async throws -> [String: CompanionJSON] {
        if let operation = BetaBrokerOperation(rawValue: operation) {
            return try await betaAccess.exchange(operation, p, requestID: requestID, process: owner)
        }
        if operation == "status" { return status() }
        if operation == "host_register" {
            let path = try string(p, "app_path")
            let host = try await Task.detached(priority: .utility) { try CompanionBrokerHostApplication.register(path: path, owner: owner) }.value
            guard !stopping else { throw CancellationError() }
            guard owner.isAlive else { throw CompanionBoundaryError("host_exited", "The registering Mac application exited.") }
            storage.hostApplication = host
            try persist(); return ["status": .string("registered")]
        }
        if operation == "cancel" {
            let id = UUID(uuidString: try uuid(p, "request_id"))!
            cancelled.insert(id)
            if cancelled.count > 512, let oldest = cancelled.first { cancelled.remove(oldest) }
            await betaAccess.cancelStartRequest(id, process: owner)
            return ["status": .string("cancellation_requested")]
        }
        if operation == "connect" || operation == "retry" { return try await connect(serial: string(p, "serial")) }
        if operation == "begin_pair" { return try await beginPair(p) }
        if operation == "poll_pair" { return try await pollPair(p) }
        if operation == "session_publish" {
            let deviceID = try uuid(p, "device_id"), serial = try string(p, "serial")
            let generation = try integer(p, "generation")
            let commandProtocol = p["command_protocol"] == nil ? 1 : try integer(p, "command_protocol")
            guard [1, 2].contains(commandProtocol) else { throw CompanionBoundaryError("owner_update_required", "This Mac process uses an unsupported command protocol. Update DroidAlly and its wrappers.") }
            let supportsLocalStop = commandProtocol == 2 && p["supports_local_session_stop"]?.bool == true
            guard let device = storage.devices.first(where: { $0.deviceID == deviceID }), device.trustID != nil,
                  device.enabled || supportsLocalStop, device.aliases.contains(serial) else {
                throw CompanionBoundaryError("unverified_alias", "Connect and pair this phone before publishing companion sessions.")
            }
            try storage.registry.publish(owner: owner, generation: generation, role: string(p, "role"), deviceID: deviceID, serial: serial, values: (p["sessions"]?.array ?? []).compactMap(\.object), commandProtocol: Int(commandProtocol), supportsLocalSessionStop: supportsLocalStop)
            if let audio = p["audio_status"]?.object {
                guard let route = audio["route"]?.string, ["mac", "phone", "mac_and_phone"].contains(route), let phase = audio["phase"]?.string, ["phone", "starting", "ready", "shared", "failed", "unavailable"].contains(phase), (audio["message"]?.string?.utf8.count ?? 0) <= 2048 else { throw CompanionBoundaryError("invalid_audio_status", "Invalid Mac audio status metadata.") }
                audioStatuses[deviceID] = (owner, generation, Date(), audio)
            }
            try persist(); await publish(deviceID); return ["status": .string("published"), "generation": .number(Double(generation))]
        }
        if operation == "command_poll" {
            pruneRegistry()
            let generation = try integer(p, "generation")
            guard storage.registry.supportsCommandProtocol(owner: owner, generation: generation) else { throw CompanionBoundaryError("owner_update_required", "Open the updated DroidAlly app and update or recreate older wrappers before controlling their sessions.") }
            let page = try storage.registry.pollPage(owner: owner, generation: generation, requestID: requestID)
            if page.rejectedOversized { try persist() }
            return page.data
        }
        if operation == "command_admit" {
            let commandID = try uuid(p, "command_id")
            let generation = try integer(p, "generation")
            let command = storage.registry.commands.first { $0.id == commandID }
            let deviceID = command?.deviceID
            let localStopTrust = command?.localStopTrustID
            let admitsOfflineStop = command.map {
                $0.localStopTrustID != nil && storage.registry.host(owner: $0.owner, generation: $0.generation, deviceID: $0.deviceID)?.supportsLocalSessionStop == true
            } ?? false
            guard let device = storage.devices.first(where: { $0.deviceID == deviceID && ($0.enabled || admitsOfflineStop) }),
                  let admissionTrust = device.trustID, localStopTrust == nil || localStopTrust == admissionTrust else {
                throw CompanionBoundaryError("trust_changed", "The phone is no longer enabled and paired for this command.")
            }
            let wasAdmitted = command?.admitted == true
            if let command, localStopTrust != nil, command.status == "accepted", !wasAdmitted {
                guard let session = storage.registry.localStopSession(for: command), device.aliases.contains(session.serial) else {
                    throw CompanionBoundaryError("session_unavailable", "This exact Mac session has changed or closed. Refresh Sessions.")
                }
                guard admitsOfflineStop || verified(device.deviceID) != nil else {
                    throw CompanionBoundaryError("owner_update_required", "Close the Android app window directly, or update its Mac app to use Stop here.")
                }
            }
            let receipt = try storage.registry.admit(id: commandID, owner: owner, generation: generation)
            try persist()
            if receipt.status == "accepted", receipt.admitted == true, localStopTrust == nil, !storage.localCommands.contains(receipt.id) {
                let parent = storage.stopAll.first(where: { $0.children.contains(receipt.id) })
                if parent?.phoneReceipt != false, let transport = verified(receipt.deviceID) {
                    let phoneID = parent?.id ?? receipt.id
                    try await control(deviceID:receipt.deviceID) { try await transport.client.acknowledge(commandID: phoneID, status: "admitted") }
                }
            }
            guard !stopping else { throw CancellationError() }
            pruneRegistry()
            guard let current = storage.registry.commands.first(where: { $0.id == commandID }) else { throw CompanionBoundaryError("receipt_unavailable", "The command receipt is no longer available.") }
            let currentDevice = storage.devices.first { $0.deviceID == deviceID && ($0.enabled || admitsOfflineStop) }
            let ownerPresent = storage.registry.hosts.contains { $0.owner == owner && $0.generation == generation && $0.deviceID == deviceID && $0.commandProtocol == 2 }
            let localScope: [String: CompanionJSON]?
            if admitsOfflineStop, let currentDevice, let session = storage.registry.localStopSession(for: current),
               currentDevice.aliases.contains(session.serial), currentDevice.trustID == admissionTrust {
                localScope = ["device_id": .string(session.deviceID), "session_id": .string(session.sessionID),
                              "trust_id": .string(admissionTrust), "aliases": .array(currentDevice.aliases.map(CompanionJSON.string))]
            } else { localScope = nil }
            let executionGranted = !wasAdmitted && current.status == "accepted" && current.admitted == true &&
                current.owner == owner && current.generation == generation && ownerPresent &&
                currentDevice?.trustID == admissionTrust && current.continuousDeadline?.isValid == true &&
                (!admitsOfflineStop || localScope != nil)
            try persist()
            var result: [String: CompanionJSON] = ["status": .string(current.status), "admitted": .bool(current.admitted == true),
                                                 "execution_granted": .bool(executionGranted), "result": .object(current.result)]
            if executionGranted, let localScope { result["local_session_stop"] = .object(localScope) }
            return result
        }
        if operation == "command_ack" {
            let receipt = try storage.registry.acknowledge(id: uuid(p, "command_id"), owner: owner, generation: integer(p, "generation"), status: string(p, "status"), result: p["result"]?.object ?? [:])
            let isAggregateChild = storage.stopAll.contains(where: { $0.children.contains(receipt.id) })
            if isAggregateChild { resolveStopAll() }
            try persist()
            if !isAggregateChild, receipt.localStopTrustID == nil, !storage.localCommands.contains(receipt.id), let transport = verified(receipt.deviceID) {
                try await sendTerminalReceipt(.command(receipt.id), to: receipt.deviceID, generation: transport.generation)
            }
            return ["status": .string(receipt.status), "result": .object(receipt.result)]
        }
        let deviceID = try uuid(p, "device_id")
        if operation == "host_stop_session" {
            return try enqueueLocalStop(p, requestID: requestID, deviceID: deviceID, requester: owner)
        }
        if operation == "command_profile_commit" {
            let id = try uuid(p, "command_id"), generation = try integer(p, "generation")
            guard let command = storage.registry.commands.first(where: { $0.id == id && $0.deviceID == deviceID && $0.owner == owner && $0.generation == generation && $0.admitted == true && $0.status == "accepted" }),
                  ["set_profile", "run_preset"].contains(command.kind), command.continuousDeadline?.isValid == true,
                  let profile = command.payload["profile"]?.string, CompanionPerformanceProfile(rawValue: profile) != nil,
                  let expectedTrust = storage.devices.first(where: { $0.deviceID == deviceID && $0.enabled })?.trustID,
                  let transport = verified(deviceID) else { throw CompanionBoundaryError("stale_owner", "The exact admitted profile command is no longer current.") }
            let epoch = trustEpochs[deviceID]
            let receipt = try await control(deviceID:deviceID) {
                guard !self.stopping, self.trustEpochs[deviceID] == epoch,
                      self.storage.devices.contains(where: { $0.deviceID == deviceID && $0.enabled && $0.trustID == expectedTrust }),
                      self.verified(deviceID)?.generation == transport.generation,
                      self.storage.registry.commands.contains(where: { $0.id == id && $0.deviceID == deviceID && $0.owner == owner && $0.generation == generation && $0.admitted == true && $0.status == "accepted" && $0.continuousDeadline?.isValid == true }) else {
                    throw CompanionBoundaryError("stale_owner", "Pairing or command authority changed before the queued profile action was admitted.")
                }
                return try await transport.client.sendCommand(kind: "set_profile", payload: ["profile": .string(profile)], requestID: UUID(uuidString: id)!)
            }
            guard receipt.status == "applied" else { throw CompanionBoundaryError("profile_outcome_unknown", "The phone did not confirm the profile. Inspect the outcome before retrying the preset.") }
            guard storage.registry.commands.contains(where: { $0.id == id && $0.owner == owner && $0.generation == generation && $0.admitted == true && $0.status == "accepted" }),
                  !stopping, trustEpochs[deviceID] == epoch, verified(deviceID)?.generation == transport.generation,
                  let index = storage.devices.firstIndex(where: { $0.deviceID == deviceID && $0.enabled && $0.trustID == expectedTrust }) else { throw CompanionBoundaryError("profile_outcome_unknown", "The connection changed after the profile request; inspect its outcome before retrying.") }
            storage.devices[index].profile = profile; try persist()
            return ["profile": .string(profile), "applies_to": .string("new_sessions")]
        }
        if operation == "host_command" {
            let commandID = requestID.uuidString.lowercased()
            guard !storage.registry.isLocalStop(requestID: commandID) else {
                throw CompanionBoundaryError("request_conflict", "A local Stop identity cannot be reused for a different action.")
            }
            if storage.registry.commands.contains(where: { $0.id == commandID }) || storage.stopAll.contains(where: { $0.id == commandID }) {
                guard storage.localCommands.contains(commandID) else { throw CompanionBoundaryError("request_conflict", "A phone command identity cannot be reused for a local action.") }
            }
            guard storage.devices.contains(where: { $0.deviceID == deviceID && $0.trustID != nil }) else { throw CompanionBoundaryError("unpaired_device", "Pair this phone before controlling its Mac sessions.") }
            let kind = try string(p, "kind"), payload = p["payload"]?.object ?? [:]
            guard ["open_app", "stop_session", "stop_all", "set_audio_route", "retry_audio", "set_profile", "set_screen_power", "set_export", "diagnostics_request"].contains(kind) else { throw CompanionBoundaryError("unsupported_command", "Unsupported Mac session action.") }
            if kind == "stop_all" { try await enqueueStopAll(id: commandID, deviceID: deviceID, deadline: Date().addingTimeInterval(30), phoneReceipt: false); markLocalCommand(requestID); try persist(); return ["request_id": .string(commandID), "status": .string("accepted")] }
            let receipt = try await enqueueHost(id: requestID.uuidString, deviceID: deviceID, kind: kind, payload: payload)
            markLocalCommand(requestID)
            try persist()
            return ["request_id": .string(receipt.id), "status": .string(receipt.status), "result": .object(receipt.result)]
        }
        if operation == "recover_pairing" { return try await recoverPairing(deviceID) }
        if operation == "forget" {
            guard storage.devices.contains(where: { $0.deviceID == deviceID }) || storage.pendingAdmissions.contains(where: { $0.deviceID == deviceID }) else { throw CompanionBoundaryError("unknown_device", "This companion installation is not saved on this Mac.") }
            trustEpochs[deviceID] = UUID()
            reconnecting[deviceID]?.cancel()
            phoneMaintenance[deviceID]?.cancel()
            try CompanionCredentialStore.remove(deviceID: deviceID)
            for pending in storage.pendingAdmissions where pending.deviceID == deviceID { try CompanionPendingCredentialStore.remove(id:pending.id) }
            storage.pendingAdmissions.removeAll { $0.deviceID == deviceID }
            try catalog.forgetCompanionExportAuthority(deviceID: deviceID)
            if let index = storage.devices.firstIndex(where: { $0.deviceID == deviceID }) {
                storage.devices[index].trustID = nil; storage.devices[index].enabled = false; storage.devices[index].lastError = "pairing_forgotten"
                storage.devices[index].epoch = nil; storage.devices[index].sequence = 0
                storage.devices[index].catalogChangeToken = nil; storage.devices[index].lastCatalogEventID = nil
            }
            suppressPhoneReceipts(deviceID)
            audioStatuses.removeValue(forKey: deviceID)
            pairings = pairings.filter { $0.value.deviceID != deviceID }
            pollers.removeValue(forKey: deviceID)?.cancel()
            let owned = transports.values.filter { UUID(uuidString: $0.hello.deviceId)?.uuidString.lowercased() == deviceID }
            for transport in owned { removeTransport(serial: transport.serial) }
            try persist()
            var cleanupPending = false
            for transport in owned { if !(await retireForward(transport)) { cleanupPending = true } }
            return ["status": .string("forgotten"), "cleanup_pending": .bool(cleanupPending), "needs_phone_revoke": .bool(true), "retained": .string("App settings, wrappers and accepted export choices are retained. Revoke this old Mac trust on the phone, then approve a fresh pairing link.")]
        }
        if operation == "disconnect" {
            reconnecting[deviceID]?.cancel()
            phoneMaintenance[deviceID]?.cancel()
            if let i = storage.devices.firstIndex(where: { $0.deviceID == deviceID }) { storage.devices[i].enabled = false; try persist() }
            if let device = storage.devices.first(where: { $0.deviceID == deviceID }), let transport = removeTransport(serial: device.preferredSerial) { pollers.removeValue(forKey: deviceID)?.cancel(); _ = await retireForward(transport) }
            return ["status": .string("disconnected")]
        }
        if operation == "command_status" {
            let id = try uuid(p, "request_id")
            if let parent = storage.stopAll.first(where: { $0.id.lowercased() == id && $0.deviceID == deviceID }) {
                let children = storage.registry.commands.filter { $0.deviceID == deviceID && parent.children.contains($0.id) }
                let status = stopAllStatus(parent: parent, children: children) ?? "accepted"
                return ["request_id": .string(id), "status": .string(status), "result": .object(["sessions": .number(Double(parent.children.count))])]
            }
            guard let command = storage.registry.commands.first(where: { $0.id.lowercased() == id && $0.deviceID == deviceID }) else { throw CompanionBoundaryError("receipt_unavailable", "This Mac command receipt is unavailable.", retryable: true) }
            return ["request_id": .string(command.id), "status": .string(command.status), "result": .object(command.result)]
        }
        if ["catalog", "catalog_changes", "export_selection_get"].contains(operation), p["expected_trust_id"] != nil {
            let expected = try uuid(p, "expected_trust_id")
            guard storage.devices.contains(where: { $0.deviceID == deviceID && $0.trustID == expected }) else { throw CompanionBoundaryError("trust_changed", "The catalog belongs to an older phone pairing. Refresh the connection.") }
        }
        if operation == "export_selection_get" { return ["selection": .object(try catalog.companionExportSelection(deviceID: deviceID).mapValues(CompanionJSON.bool))] }
        if operation == "inbox_list" {
            let all = storage.inbox.filter { $0.deviceID == deviceID }
            var start = 0
            if let after = p["after_id"]?.string { guard let index = all.firstIndex(where: { $0.id == after }) else { throw CompanionBoundaryError("stale_cursor", "The inbox changed; refresh it.") }; start = index + 1 }
            var items: [BrokerInbox] = []
            for item in all.dropFirst(start).prefix(16) {
                guard ((try? JSONEncoder().encode(items + [item]).count) ?? Int.max) <= 180_224 else { break }
                items.append(item)
            }
            let next: CompanionJSON = start + items.count < all.count ? items.last.map { .string($0.id) } ?? .null : .null
            return ["items": try json(items), "next_cursor": next]
        }
        if operation == "inbox_clear" || operation == "inbox_clear_scoped" {
            // An older broker must reject the scoped operation rather than
            // silently ignore a trust field supplied to the legacy operation.
            if operation == "inbox_clear_scoped" {
                let expected = try uuid(p, "expected_trust_id")
                guard storage.devices.contains(where: { $0.deviceID == deviceID && $0.trustID == expected }) else {
                    throw CompanionBoundaryError("trust_changed", "The saved pairing changed. Refresh the current inbox before clearing it.")
                }
            }
            let id = p["item_id"]?.string
            storage.inbox.removeAll { $0.deviceID == deviceID && (id == nil || $0.id == id) }; try persist(); return ["status": .string("cleared")]
        }
        let transferAction = BrokerTransferAction.resolve(operation, payload: p)
        let expectedTransferTrust: String?
        if operation == "transfer_scoped" {
            // The distinct operation protects callers using a previous broker
            // version that would ignore extra fields on a legacy operation.
            guard transferAction != nil else { throw CompanionBoundaryError("invalid_request", "Invalid scoped transfer action.") }
            expectedTransferTrust = try scopedTransferTrust(p, deviceID: deviceID)
        } else {
            expectedTransferTrust = nil
        }
        guard let transport = verified(deviceID) else { throw CompanionBoundaryError("phone_unavailable", "Connect the paired phone to use this feature.", retryable: true) }
        if let transferAction {
            return try await performTransfer(transferAction, p, requestID: requestID, deviceID: deviceID,
                                             transport: transport, expectedTrust: expectedTransferTrust)
        }
        let client = transport.client
        switch operation {
        case "catalog", "catalog_changes":
            guard let trust = storage.devices.first(where: { $0.deviceID == deviceID })?.trustID else { throw CompanionBoundaryError("trust_changed", "The phone pairing changed before catalog discovery.") }
            let epoch = trustEpochs[deviceID], generation = transport.generation
            let result = try await control(deviceID: deviceID) {
                try self.checkCatalogReadScope(deviceID: deviceID, trustID: trust, epoch: epoch, generation: generation)
                let value: [String: CompanionJSON]
                if operation == "catalog" { value = try Self.object(await client.catalog(cursor: p["cursor"]?.string)) }
                else { value = try Self.object(await client.catalogChanges(after: selfString(p, "after"))) }
                try self.checkCatalogReadScope(deviceID: deviceID, trustID: trust, epoch: epoch, generation: generation)
                return value
            }
            try checkCatalogReadScope(deviceID: deviceID, trustID: trust, epoch: epoch, generation: generation)
            return result
        case "icon":
            let hash = try string(p, "hash"), key = deviceID + ":" + hash
            let bytes: Data
            if let cached = iconCache[key] { bytes = cached }
            else {
                if let disk = try? readDiskIcon(hash) { bytes = disk }
                else { bytes = try await bulk(deviceID:deviceID) { try await client.icon(hash: hash) }; try? writeDiskIcon(bytes, hash: hash) }
                while iconCache.values.reduce(0, { $0 + $1.count }) + bytes.count > 4_194_304, let oldest = iconCacheOrder.first { iconCache.removeValue(forKey: oldest); iconCacheOrder.removeFirst() }
                iconCache[key] = bytes; iconCacheOrder.append(key)
            }
            let offset = p["offset"] == nil ? 0 : Int(try integer(p, "offset"))
            guard offset >= 0, offset < bytes.count else { throw CompanionBoundaryError("invalid_offset", "Invalid icon chunk offset.") }
            let end = min(bytes.count, offset + 65_536)
            return ["bytes": .string(bytes[offset..<end].base64EncodedString()), "total_bytes": .number(Double(bytes.count)), "next_offset": .number(Double(end))]
        case "trust_list": return ["items": try await control(deviceID:deviceID) { try Self.value(await client.trustedMacs()) }]
        case "revoke":
            let id = try uuid(p, "trust_id"); try await control(deviceID:deviceID) { try await client.revoke(trustID: id) }
            if storage.devices.first(where: { $0.deviceID == deviceID })?.trustID == id { try CompanionCredentialStore.remove(deviceID: deviceID); if let i = storage.devices.firstIndex(where: { $0.deviceID == deviceID }) { storage.devices[i].trustID = nil; storage.devices[i].catalogChangeToken = nil; storage.devices[i].lastCatalogEventID = nil }; storage.inbox.removeAll { $0.deviceID == deviceID }; suppressPhoneReceipts(deviceID); try persist(); return try await perform("disconnect", p, requestID: requestID, owner: owner) }
            return ["status": .string("revoked")]
        case "diagnostics": return try await control(deviceID:deviceID) { try await client.diagnostics() }
        case "profile_get": return ["profile": .string(storage.devices.first(where: { $0.deviceID == deviceID })?.profile ?? "balanced")]
        case "profile_set":
            markLocalCommand(requestID)
            let profile = try string(p, "profile"); guard ["balanced", "responsive", "battery"].contains(profile) else { throw CompanionBoundaryError("invalid_profile", "Unsupported performance profile.") }
            _ = try await control(deviceID:deviceID) { try await client.sendCommand(kind: "set_profile", payload: ["profile": .string(profile)], requestID: requestID) }
            if let i = storage.devices.firstIndex(where: { $0.deviceID == deviceID }) { storage.devices[i].profile = profile; try persist() }
            _ = try await enqueueHost(id: requestID.uuidString, deviceID: deviceID, kind: "set_profile", payload: ["profile": .string(profile)]); try persist()
            return ["status": .string("accepted"), "profile": .string(profile)]
        case "export_selection_set":
            markLocalCommand(requestID)
            let package = try string(p, "package_name"); try AndroidDiscovery.validatePackage(package)
            guard let selected = p["selected"]?.bool, let i = storage.devices.firstIndex(where: { $0.deviceID == deviceID }), storage.devices[i].exportSelection.count < 4096 || storage.devices[i].exportSelection[package] != nil else { throw CompanionBoundaryError("invalid_selection", "Invalid app export selection.") }
            let response = try await control(deviceID:deviceID) { try await client.sendCommand(kind: "set_export", payload: ["package_name": .string(package), "selected": .bool(selected)], requestID: requestID) }
            guard response.status == "applied", let result = response.result, result["package_name"]?.string == package, result["selected"]?.bool == selected,
                  result["request_id"]?.string.flatMap(UUID.init(uuidString:)) == requestID else { throw CompanionBoundaryError("invalid_selection_receipt", "The phone did not confirm this exact export selection.") }
            let receipt = try await applyExport(deviceID: deviceID, id: requestID.uuidString, payload: result)
            return ["request_id": .string(requestID.uuidString.lowercased()), "status": .string(receipt?.status ?? "applied"), "result": .object(receipt?.result ?? ["stale": .bool(true)])]
        case "notification_policy_get", "notification_preferences", "notification_reply", "notification_dismiss":
            let expectedTrust = try uuid(p, "expected_trust_id")
            let epoch = trustEpochs[deviceID]
            func currentTrust() -> Bool {
                !self.stopping && self.trustEpochs[deviceID] == epoch &&
                    self.storage.devices.contains(where: { $0.deviceID == deviceID && $0.enabled && $0.trustID == expectedTrust }) &&
                    self.verified(deviceID)?.generation == transport.generation
            }
            guard currentTrust() else { throw CompanionBoundaryError("trust_changed", "The phone pairing changed. Reconnect and reload its saved notification settings.") }
            guard transport.hello.capabilities.contains("notification_scope_v2") else { throw CompanionBoundaryError("companion_update_required", "Update the Android companion before controlling notification sharing or actions.") }
            let usesPolicy = operation == "notification_policy_get" || operation == "notification_preferences"
            if usesPolicy, !transport.hello.capabilities.contains(CompanionNotificationPolicy.capability) {
                throw CompanionBoundaryError("companion_update_required", "Update the Android companion in Devices to read and change notification sharing.")
            }
            if operation == "notification_policy_get" {
                return try await control(deviceID: deviceID) {
                    guard currentTrust() else { throw CompanionBoundaryError("trust_changed", "The phone pairing changed. Reconnect and reload its saved notification settings.") }
                    let snapshot = try await client.notificationPolicy()
                    guard currentTrust() else { throw CompanionBoundaryError("trust_changed", "The phone pairing changed. Reconnect and reload its saved notification settings.") }
                    _ = try CompanionNotificationPolicy(snapshot: snapshot, deviceID: deviceID, trustID: expectedTrust)
                    return snapshot
                }
            }
            var payload = p["payload"]?.object ?? [:]
            if let supplied = payload["expected_trust_id"]?.string, UUID(uuidString: supplied)?.uuidString.lowercased() != expectedTrust { throw CompanionBoundaryError("trust_changed", "The notification action belongs to a different pairing.") }
            payload["expected_trust_id"] = .string(expectedTrust)
            let kind = operation == "notification_dismiss" ? "dismiss_notification" : operation
            let desiredEnabled: Bool?, desiredPackages: [String]?
            if operation == "notification_preferences" {
                guard let revision = payload["expected_revision"]?.string, revision.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
                      let enabled = payload["enabled"]?.bool, let packages = payload["packages"]?.array,
                      packages.allSatisfy({ $0.string != nil }) else {
                    throw CompanionBoundaryError("invalid_notification_policy", "Reload the phone’s saved notification settings before applying changes.")
                }
                desiredEnabled = enabled
                let normalized = try CompanionNotificationPolicy.validatedPackages(packages.compactMap(\.string))
                desiredPackages = normalized
                payload["packages"] = .array(normalized.map(CompanionJSON.string))
            } else {
                desiredEnabled = nil
                desiredPackages = nil
            }
            func hasOrigin() -> Bool {
                operation == "notification_preferences" || self.storage.inbox.contains { $0.deviceID == deviceID && $0.kind == "notification_posted" && $0.trustID == expectedTrust && $0.payload["notification_key"] == payload["notification_key"] && $0.payload["action_id"] == payload["action_id"] }
            }
            guard hasOrigin() else { throw CompanionBoundaryError("notification_unavailable", "This notification belongs to an older pairing or action. Refresh the notification list.") }
            #if DEBUG
            try await testingHooks?.checkpoint("notification_preferences_pre_lane", deviceID)
            #endif
            return try await control(deviceID: deviceID) {
                guard currentTrust() else { throw CompanionBoundaryError("trust_changed", "The phone pairing changed before the notification action was admitted.") }
                guard hasOrigin() else { throw CompanionBoundaryError("notification_unavailable", "This notification was replaced before the action was admitted.") }
                let result = try await client.sendCommand(kind: kind, payload: payload, requestID: requestID)
                guard currentTrust() else { throw CompanionBoundaryError("notification_outcome_unknown", "Notification sharing may have changed before pairing authority changed. Inspect the phone's current sharing state before retrying.") }
                if let desiredEnabled, let desiredPackages {
                    let revision = CompanionNotificationPolicy.revision(trustID: expectedTrust, enabled: desiredEnabled, packages: desiredPackages)
                    guard result.status == "applied", result.requestId.flatMap(UUID.init(uuidString:)) == requestID,
                          result.result?["revision"]?.string == revision else {
                        throw CompanionBoundaryError("notification_outcome_unknown", "The phone did not confirm the exact changes. Reload its saved settings before trying again.")
                    }
                    let snapshot = try await client.notificationPolicy()
                    guard currentTrust() else { throw CompanionBoundaryError("trust_changed", "The phone pairing changed. Reconnect and reload its saved notification settings.") }
                    let saved = try CompanionNotificationPolicy(snapshot: snapshot, deviceID: deviceID, trustID: expectedTrust)
                    guard saved.revision == revision else {
                        throw CompanionBoundaryError("notification_policy_changed", "The phone’s saved notification settings changed. Review them before applying your edits.")
                    }
                    return ["status": .string("applied"), "request_id": .string(requestID.uuidString.lowercased()), "result": .object(snapshot)]
                }
                return try Self.object(result)
            }
        case "clipboard_send", "share_send", "command":
            let kind: String
            switch operation { case "clipboard_send": kind = "clipboard_text"; default: kind = try string(p, "kind") }
            let payload = p["payload"]?.object ?? [:]
            if operation == "command" { guard ["open_app", "stop_session", "set_audio_route", "set_profile", "diagnostics_request", "share_text", "share_url"].contains(kind) else { throw CompanionBoundaryError("unsupported_command", "Unsupported companion command.") } }
            return try await control(deviceID:deviceID) { try Self.object(await client.sendCommand(kind: kind, payload: payload, requestID: requestID)) }
        case "delivery": return try await CompanionReleaseMetadata.fetch().brokerPayload
        default: throw CompanionBoundaryError("unsupported_operation", "Unsupported companion service operation.")
        }
    }
    private func scopedTransferTrust(_ payload: [String: CompanionJSON], deviceID: String) throws -> String {
        let trustID = try uuid(payload, "expected_trust_id")
        guard hasTransferTrust(deviceID: deviceID, trustID: trustID) else { throw transferTrustChanged() }
        return trustID
    }

    private func hasTransferTrust(deviceID: String, trustID: String) -> Bool {
        storage.devices.contains { $0.deviceID == deviceID && $0.trustID == trustID }
    }

    private func transferTrustChanged() -> CompanionBoundaryError {
        .init("trust_changed", "The phone pairing changed. Refresh the connection and select the file again.")
    }

    private func performTransfer(_ action: BrokerTransferAction, _ payload: [String: CompanionJSON], requestID: UUID,
                                 deviceID: String, transport: BrokerTransport, expectedTrust: String?) async throws -> [String: CompanionJSON] {
        let client = transport.client
        let epoch = trustEpochs[deviceID]
        func scopeIsCurrent() -> Bool {
            guard let expectedTrust else { return true }
            return !stopping && trustEpochs[deviceID] == epoch && verified(deviceID)?.generation == transport.generation
                && hasTransferTrust(deviceID: deviceID, trustID: expectedTrust)
        }
        func changedScopeBeforeDispatch() -> CompanionBoundaryError {
            if let expectedTrust, !hasTransferTrust(deviceID: deviceID, trustID: expectedTrust) {
                return transferTrustChanged()
            }
            return .init("phone_unavailable", "The phone connection changed. Reconnect the original phone and try again.", retryable: true)
        }
        let id = (expectedTrust != nil || action == .begin || action == .receipt)
            ? try uuid(payload, "transfer_id") : try string(payload, "transfer_id")
        let chunk: Data?
        if action == .chunk {
            guard let bytes = Data(base64Encoded: try string(payload, "bytes")), bytes.count <= CompanionClient.chunkLimit else {
                throw CompanionBoundaryError("invalid_chunk", "File chunk exceeds its limit.")
            }
            chunk = bytes
            try checkCancelled(requestID)
        } else {
            chunk = nil
        }
        func dispatch() async throws -> [String: CompanionJSON] {
            // The scheduler can suspend while an installed transport changes.
            guard scopeIsCurrent() else { throw changedScopeBeforeDispatch() }
            switch action {
            case .begin:
                let transfer = CompanionTransfer(transferId: id, direction: try string(payload, "direction"),
                                                 displayName: try string(payload, "display_name"), mimeType: try string(payload, "mime_type"),
                                                 size: try integer(payload, "size"), sha256: try string(payload, "sha256"))
                return try Self.object(await client.beginTransfer(transfer, requestID: requestID, expectedTrustID: expectedTrust))
            case .status:
                return try Self.object(await client.transferStatus(id: id, expectedTrustID: expectedTrust))
            case .chunk:
                guard let chunk else { throw CompanionBoundaryError("invalid_chunk", "Missing file chunk.") }
                let index = Int(try integer(payload, "index"))
                if expectedTrust != nil { try checkCancelled(requestID) }
                return try Self.object(await client.uploadChunk(id: id, index: index, data: chunk, expectedTrustID: expectedTrust))
            case .download:
                let index = Int(try integer(payload, "index"))
                let data = try await client.downloadChunk(id: id, index: index, expectedTrustID: expectedTrust)
                return ["bytes": .string(data.base64EncodedString())]
            case .commit:
                return try Self.object(await client.commitTransfer(id: id, expectedTrustID: expectedTrust))
            case .receipt:
                let size = try integer(payload, "accepted_bytes"), hash = try string(payload, "sha256"), status = try string(payload, "status")
                let receipt = try await client.transferReceipt(id: id, acceptedBytes: size, sha256: hash, status: status,
                                                              requestID: requestID, expectedTrustID: expectedTrust)
                guard UUID(uuidString: receipt.transferId) == UUID(uuidString: id), receipt.acceptedBytes == size, receipt.status == "downloaded" else {
                    throw CompanionBoundaryError("transfer_receipt_mismatch", "The phone did not confirm this exact saved file.", retryable: true)
                }
                return try Self.object(receipt)
            case .cancel:
                try await client.cancelTransfer(id: id, expectedTrustID: expectedTrust)
                return ["status": .string("cancelled")]
            }
        }
        #if DEBUG
        if expectedTrust != nil { try await testingHooks?.checkpoint("transfer_scoped_pre_lane", deviceID) }
        #endif
        let result: [String: CompanionJSON]
        if action.usesBulkLane { result = try await bulk(deviceID: deviceID) { try await dispatch() } }
        else { result = try await control(deviceID: deviceID) { try await dispatch() } }
        guard scopeIsCurrent() else {
            if action.isRead { throw changedScopeBeforeDispatch() }
            throw CompanionBoundaryError("transfer_outcome_unknown", "The phone connection changed before the transfer result was confirmed. Reconnect to the original pairing and check the transfer.", retryable: true)
        }
        if action == .chunk { try checkCancelled(requestID) }
        return result
    }
    private struct Enrollment {
        let deviceID: String
        let serverPin: String
        let candidateID: UUID?
        init(deviceID:String,serverPin:String,candidateID:UUID? = nil) { self.deviceID = deviceID; self.serverPin = serverPin; self.candidateID = candidateID }
    }
    private func connect(serial: String, enrollment: Enrollment? = nil, reconnecting target: BrokerReconnectTarget? = nil) async throws -> [String: CompanionJSON] {
        guard !stopping else { throw CancellationError() }
        try checkReconnectTarget(target)
        try AndroidDiscovery.validateSerial(serial)
        if let scope = CompanionQAScope.current, scope.serial != serial {
            #if DEBUG
            // Internal compiled harness only: one recorded loopback TLS alias;
            // storage remains bound to the unchanged owned emulator QA scope.
            let aliases=testingHooks?.qaAdditionalSerials ?? []
            let permitted=aliases.count==1 && aliases.contains(serial) && serial.range(of:"^127\\.0\\.0\\.1:[0-9]{1,5}$",options:.regularExpression) != nil && UInt16(serial.split(separator:":").last ?? "0") != nil
            guard permitted else {throw CompanionBoundaryError("qa_serial_refused","This isolated verification scope only admits its owned emulator.")}
            #else
            throw CompanionBoundaryError("qa_serial_refused", "This isolated verification scope only admits its owned emulator.")
            #endif
        }
        if let current = transports[serial] {
            if let enrollment {
                guard current.serverPin == enrollment.serverPin, UUID(uuidString: current.hello.deviceId)?.uuidString.lowercased() == enrollment.deviceID else { throw CompanionBoundaryError("server_pin_mismatch", "Disconnect the existing companion connection before explicitly pairing a different installation identity.") }
            }
            return ["device_id": .string(current.hello.deviceId), "paired": .bool(current.verified), "hello": try json(current.hello)]
        }
        guard !connecting.contains(serial), transports.count + connecting.count < 32 else { throw CompanionBoundaryError("connection_busy", "A companion connection is already starting or the device limit was reached.", retryable: true) }
        connecting.insert(serial); defer { connecting.remove(serial) }
        // The pin comes exclusively from explicit enrollment or previously
        // approved Keychain records. Public hello never teaches us a pin.
        var candidates: [(String, String, CompanionCredentialRecord?, UUID)] = []
        var credentialFailure: CompanionBoundaryError?
        if let enrollment {
            var record: CompanionCredentialRecord?
            do {
                if let candidateID = enrollment.candidateID { record = try CompanionPendingCredentialStore.load(id:candidateID)?.record }
                else {
                    guard !storage.pendingAdmissions.contains(where: { $0.deviceID == enrollment.deviceID && $0.phase != "committed" }) else { throw CompanionBoundaryError("pairing_admission_pending", "Finish the approved pairing recovery or Forget it before starting a fresh phone link.") }
                    record = try CompanionCredentialStore.load(deviceID: enrollment.deviceID)
                }
            }
            catch let error as CompanionBoundaryError where error.code == "re_pair_required" { record = nil }
            if record?.serverPin != enrollment.serverPin { record = nil }
            candidates.append((enrollment.deviceID, enrollment.serverPin, record, trustEpoch(enrollment.deviceID)))
        } else {
            // Known aliases are fast. For a new USB/TLS-Wi-Fi alias, try the
            // bounded saved pin cohort; a wrong pin receives no HTTP bytes.
            guard !storage.pendingAdmissions.contains(where: { $0.serial == serial && $0.phase != "committed" }) else { throw CompanionBoundaryError("pairing_admission_pending", "This approved pairing needs explicit recovery. It will not reconnect automatically.") }
            let trusted = storage.devices.filter { device in device.trustID != nil && !storage.pendingAdmissions.contains(where: { $0.deviceID == device.deviceID && $0.phase != "committed" }) }
            let known = trusted.filter { $0.aliases.contains(serial) }
            let devices = (known.isEmpty ? trusted : known).sorted { $0.deviceID < $1.deviceID }
            var repairStateChanged = false
            for device in devices {
                do {
                    guard let record = try CompanionCredentialStore.load(deviceID: device.deviceID) else { throw CompanionBoundaryError("re_pair_required", "Saved companion trust is missing. Forget that pairing and approve a fresh phone link.") }
                    candidates.append((record.deviceID.lowercased(), record.serverPin, record, trustEpoch(record.deviceID.lowercased())))
                } catch {
                    let failure = error as? CompanionBoundaryError ?? CompanionBoundaryError("credential_unavailable", "Saved companion trust could not be read. Forget the affected pairing and approve a fresh phone link.")
                    credentialFailure = credentialFailure ?? failure
                    if let index = storage.devices.firstIndex(where: { $0.deviceID == device.deviceID }), storage.devices[index].lastError != failure.code {
                        storage.devices[index].lastError = failure.code; repairStateChanged = true
                    }
                    // One old ad-hoc ACL or pinless record cannot prevent another
                    // installation from proving its independently saved TLS pin.
                }
            }
            if repairStateChanged { try persist() }
        }
        if candidates.isEmpty, let credentialFailure { throw credentialFailure }
        guard !candidates.isEmpty else { throw CompanionBoundaryError("missing_server_pin", "Open a pairing window on the phone, then scan or paste its complete pairing link. No phone request was sent.") }
        let forward:BrokerOwnedForward
        #if DEBUG
        if let endpoint=testingHooks?.endpoint {forward = .test(try await endpoint(serial))}
        else {forward = .adb(try CompanionForward.reserve(serial:serial,adbPath:Toolchain().adb))}
        #else
        forward = .adb(try CompanionForward.reserve(serial:serial,adbPath:Toolchain().adb))
        #endif
        let allocation = UUID()
        startingForwards[allocation] = forward
        do {
            if case .adb(let reserved) = forward { try await reserved.establish() }
            guard !stopping else { throw CancellationError() }
            try checkReconnectTarget(target)
            var lastError: Error = CompanionBoundaryError("server_pin_mismatch", "The phone certificate does not match any approved installation. Pair explicitly to trust a new installation.")
            for (expectedID, pin, record, epoch) in candidates {
                if let target, expectedID != target.deviceID || record?.trustID.lowercased() != target.trustID { continue }
                let client = try CompanionClient(baseURL: forward.baseURL, serverPin: pin)
                try await client.setExpectedDeviceID(expectedID)
                let hello: CompanionHello
                do {
                    hello = try await control(deviceID: expectedID) {
                        try checkReconnectTarget(target)
                        return try await client.hello()
                    }
                }
                catch {
                    lastError = error
                    if (error as? CompanionBoundaryError)?.code == "server_pin_mismatch" { continue }
                    throw error
                }
                #if DEBUG
                try await testingHooks?.checkpoint("hello_received",serial)
                #endif
                guard !stopping, startingForwards[allocation] != nil else { throw CancellationError() }
                guard trustEpochs[expectedID] == epoch else { throw CompanionBoundaryError("trust_changed", "Pairing was forgotten while connecting. Pair explicitly again.") }
                guard let canonical = UUID(uuidString: hello.deviceId)?.uuidString.lowercased(), canonical == expectedID else { throw CompanionBoundaryError("identity_mismatch", "The pinned phone certificate returned a different installation identity.") }
                var transport = BrokerTransport(serial: serial, hello: hello, forward: forward, client: client, generation: allocation, serverPin: pin, verified: false)
                if let record {
                    try await client.setCredential(record.credential, trustID: record.trustID)
                    guard trustEpochs[expectedID] == epoch else {throw CompanionBoundaryError("trust_changed","Pairing changed before authentication.")}
                    let identity = try await control(deviceID: expectedID) {
                        try checkReconnectTarget(target)
                        return try await client.identity()
                    }
                    guard !stopping, startingForwards[allocation] != nil else { throw CancellationError() }
                    guard UUID(uuidString: identity.deviceId)?.uuidString.lowercased() == canonical,
                          UUID(uuidString: identity.trustId) == UUID(uuidString: record.trustID) else { throw CompanionBoundaryError("identity_mismatch", "The authenticated phone trust changed. Pair explicitly again.") }
                    try await client.setExpectedDeviceID(canonical)
                    guard !stopping, startingForwards[allocation] != nil else { throw CancellationError() }
                    transport.verified = true
                    guard trustEpochs[expectedID] == epoch else { throw CompanionBoundaryError("trust_changed", "Pairing changed while authenticating.") }
                    try checkReconnectTarget(target)
                    try await admit(transport, deviceID: canonical, trustID: identity.trustId, explicitRePair: enrollment != nil, candidateID: enrollment?.candidateID)
                    guard trustEpochs[expectedID] == epoch else { throw CompanionBoundaryError("trust_changed", "Pairing changed while connecting.") }
                }
                guard !stopping else { throw CancellationError() }
                try checkReconnectTarget(target)
                transports[serial] = transport
                startingForwards.removeValue(forKey: allocation)
                if transport.verified { reconnectAttempts[canonical] = 0; retryAfter.removeValue(forKey: canonical); startPoller(canonical) }
                return ["device_id": .string(canonical), "paired": .bool(transport.verified), "hello": try json(hello)]
            }
            throw lastError
        } catch {
            startingForwards.removeValue(forKey: allocation)
            _ = await retireForward(forward, generation: allocation)
            throw error
        }
    }
    private func trustEpoch(_ deviceID: String) -> UUID {
        if let current = trustEpochs[deviceID] { return current }
        let current = UUID(); trustEpochs[deviceID] = current; return current
    }
    private func admit(_ transport: BrokerTransport, deviceID: String, trustID: String, explicitRePair: Bool = false, candidateID: UUID? = nil) async throws {
        guard !stopping else { throw CancellationError() }
        pruneRegistry()
        let original = storage
        var next = storage
        var previous: BrokerTransport?
        let inheritedProfile=next.devices.filter {$0.deviceID != deviceID && $0.aliases.contains(transport.serial) && $0.trustID == nil}.sorted {$0.deviceID<$1.deviceID}.first?.profile
        for other in next.devices.indices where next.devices[other].deviceID != deviceID && next.devices[other].aliases.contains(transport.serial) {
            guard explicitRePair, next.devices[other].trustID == nil, try catalog.companionExportWasForgotten(deviceID: next.devices[other].deviceID) else { throw CompanionBoundaryError("alias_owned", "This connection belongs to a saved phone installation. Explicitly forget its pairing on this Mac before approving a new installation.") }
            next.devices[other].aliases.removeAll { $0 == transport.serial }
        }
        if let i = next.devices.firstIndex(where: { $0.deviceID == deviceID }) {
            let oldSerial = next.devices[i].preferredSerial
            if oldSerial != transport.serial, let existing = transports[oldSerial] {
                guard !storage.registry.sessions.contains(where: { $0.deviceID == deviceID && !["stopped", "failed"].contains($0.phase) }) else { throw CompanionBoundaryError("transport_in_use", "This phone already has Mac sessions on its other connection. Close those sessions before switching USB or Wi-Fi.") }
                previous = existing
            }
            if !next.devices[i].aliases.contains(transport.serial) { guard next.devices[i].aliases.count < 8 else { throw CompanionBoundaryError("alias_capacity", "This phone has too many saved transport aliases.") }; next.devices[i].aliases.append(transport.serial) }
            if next.devices[i].trustID != trustID { next.devices[i].lastCatalogEventID = nil }
            next.devices[i].preferredSerial = transport.serial; next.devices[i].name = transport.hello.deviceName; next.devices[i].trustID = trustID; next.devices[i].enabled = true; next.devices[i].lastError = nil
        } else {
            guard next.devices.count < 32 else { throw CompanionBoundaryError("device_capacity", "The companion device limit was reached.") }
            next.devices.append(.init(deviceID: deviceID, name: transport.hello.deviceName, aliases: [transport.serial], preferredSerial: transport.serial, trustID: trustID, epoch: nil, sequence: 0, profile: inheritedProfile ?? "balanced", exportSelection: [:]))
        }
        guard let current = next.devices.firstIndex(where: { $0.deviceID == deviceID }) else { throw CompanionBoundaryError("invalid_identity", "Missing paired device identity.") }
        // A successful authenticated reconnect may follow missed package events.
        // This is a cached invalidation hint, never a catalog read from status.
        next.devices[current].catalogChangeToken = UUID().uuidString.lowercased()
        // This independently locked atomic policy is authoritative if the broker
        // crashes before its cache commit. No live broker state changes on refusal.
        #if DEBUG
        try testingHooks?.fault("policy_bind")
        #endif
        try catalog.bindCompanionExportAuthority(deviceID: deviceID, trustID: trustID, aliases: next.devices[current].aliases, allowingForgottenAliasTransfer: explicitRePair)
        next.devices[current].exportSelection = try catalog.companionExportSelection(deviceID: deviceID)
        if let candidateID {
            #if DEBUG
            try testingHooks?.fault("candidate_finalize")
            #endif
            try CompanionPendingCredentialStore.finalize(id:candidateID,deviceID:deviceID,trustID:trustID,serverPin:transport.serverPin)
            if let pending = next.pendingAdmissions.firstIndex(where: { $0.id == candidateID }) { next.pendingAdmissions[pending].phase = "committed" }
        }
        next.registry.retireLocalStops(deviceID: deviceID, retainingTrust: trustID)
        storage = next
        do { try persist() } catch { storage = original; throw error }
        if let previous, transports[previous.serial]?.generation == previous.generation {
            removeTransport(serial: previous.serial); pollers.removeValue(forKey: deviceID)?.cancel(); _ = await retireForward(previous)
        }
    }
    private func clearCommittedCandidate(_ id:UUID) throws {
        guard !stopping else { throw CancellationError() }
        try CompanionPendingCredentialStore.remove(id:id)
        storage.pendingAdmissions.removeAll { $0.id == id }; try persist()
    }
    private func recoverPairing(_ deviceID:String) async throws -> [String:CompanionJSON] {
        guard let pending = storage.pendingAdmissions.first(where: { $0.deviceID == deviceID }) else { throw CompanionBoundaryError("no_pending_pairing", "There is no approved pairing to recover.") }
        if pending.phase == "committed" { try clearCommittedCandidate(pending.id); return ["status":.string("approved"),"device_id":.string(deviceID)] }
        guard pending.deadlineBootID == CompanionClock.bootID, let deadlineMS = pending.deadlineMS, deadlineMS > CompanionClock.nowMS(), let candidate = try CompanionPendingCredentialStore.load(id:pending.id), candidate.record.deviceID == deviceID, candidate.record.trustID == pending.trustID.lowercased(), candidate.record.serverPin == pending.serverPin else { throw CompanionBoundaryError("pairing_recovery_expired", "This pending pairing cannot be recovered. Forget it on this Mac, revoke the old trust on the phone, then approve a fresh link.") }
        trustEpochs[deviceID] = UUID(); pairings = pairings.filter { $0.value.deviceID != deviceID }
        if let current = removeTransport(serial:pending.serial) { guard await retireForward(current) else { throw CompanionBoundaryError("forward_cleanup_pending", "The old pairing connection is still closing. Retry recovery shortly.",retryable:true) } }
        _ = try await connect(serial:pending.serial,enrollment:.init(deviceID:deviceID,serverPin:pending.serverPin,candidateID:pending.id))
        try clearCommittedCandidate(pending.id)
        return ["status":.string("approved"),"device_id":.string(deviceID)]
    }
    private func beginPair(_ p: [String: CompanionJSON]) async throws -> [String: CompanionJSON] {
        let serial = try string(p, "serial"), secret = try string(p, "secret"); try CompanionClient.validateSecret(secret)
        guard let pin = p["server_pin"]?.string else { throw CompanionBoundaryError("missing_server_pin", "Scan or paste the complete pairing link from the phone.") }; try CompanionClient.validateServerPin(pin)
        let expectedID = try uuid(p, "expected_device_id")
        guard let pairingExpires = p["pairing_expires"]?.number, pairingExpires.isFinite, pairingExpires.rounded() == pairingExpires else { throw CompanionBoundaryError("invalid_pairing", "The complete phone pairing link expiry is required.") }
        let epoch = trustEpoch(expectedID)
        guard !storage.pendingAdmissions.contains(where: { $0.deviceID == expectedID && $0.phase != "committed" }) else { throw CompanionBoundaryError("pairing_admission_pending", "Finish the approved pairing recovery or Forget it before using a fresh phone link.") }
        if let pending = transports[serial], !pending.verified,
           pending.serverPin != pin || UUID(uuidString: pending.hello.deviceId)?.uuidString.lowercased() != expectedID {
            removeTransport(serial: serial)
            pairings = pairings.filter { $0.value.serial != serial }
            guard await retireForward(pending) else { throw CompanionBoundaryError("forward_cleanup_pending", "The previous pairing connection is still closing. Retry shortly.", retryable: true) }
        }
        _ = try await connect(serial: serial, enrollment: .init(deviceID: expectedID, serverPin: pin))
        #if DEBUG
        try await testingHooks?.checkpoint("before_pair_transport_bind",serial)
        #endif
        guard let transport = transports[serial], let canonical = UUID(uuidString: transport.hello.deviceId)?.uuidString.lowercased() else { throw CompanionBoundaryError("phone_unavailable", "Connect the phone first.") }
        // Actor reentrancy may replace an unapproved connection while connect()
        // suspends. Bind the secret to the original QR pin, not only public UUID.
        guard transport.serverPin == pin, canonical == expectedID, trustEpochs[expectedID] == epoch else { throw CompanionBoundaryError("pairing_superseded", "The pairing server identity changed. Start a new phone pairing window.") }
        if let expected = p["expected_device_id"]?.string, UUID(uuidString: expected)?.uuidString.lowercased() != canonical { throw CompanionBoundaryError("identity_mismatch", "The pairing QR belongs to a different Android installation.") }
        let qrDeadline = try await control(deviceID:expectedID) { try await transport.client.validatePairingCodeExpiry(expiresSeconds: pairingExpires) }
        guard !stopping, transports[serial]?.generation == transport.generation, trustEpochs[expectedID] == epoch, qrDeadline > CompanionClock.nowMS() else { throw CompanionBoundaryError("pairing_expired", "The phone pairing link expired or changed.") }
        let response = try await control(deviceID:expectedID) { try await transport.client.beginPair(secret: secret, macID: storage.macID, name: Host.current().localizedName ?? "Mac") }
        guard transports[serial]?.generation == transport.generation else { throw CompanionBoundaryError("pairing_superseded", "The pairing connection changed. Start a new pairing window.") }
        guard let rawID = response.pairingId, let id = UUID(uuidString: rawID)?.uuidString.lowercased() else { throw CompanionBoundaryError("invalid_pairing", "The phone did not return a pairing request.") }
        let phoneDeadline = try await control(deviceID:expectedID) { try await transport.client.pairingExpiryMS(response) }
        let expiresContinuous = min(qrDeadline, phoneDeadline)
        guard !stopping, transports[serial]?.generation == transport.generation, trustEpochs[expectedID] == epoch, expiresContinuous > CompanionClock.nowMS() else { throw CompanionBoundaryError("pairing_expired", "Open a new pairing window on the phone.") }
        let expiry = Date().addingTimeInterval((expiresContinuous - CompanionClock.nowMS()) / 1000)
        let rawExpiry = ISO8601DateFormatter().string(from: expiry)
        let comparison = response.comparisonCode ?? String(CompanionClient.sha256(Data((secret + ":" + storage.macID.uuidString).utf8)).prefix(8)).uppercased()
        guard comparison.range(of: "^[A-F0-9]{8}$", options: .regularExpression) != nil else { throw CompanionBoundaryError("invalid_pairing", "The phone returned an invalid comparison code.") }
        let name = Host.current().localizedName ?? "Mac"
        pairings[id] = .init(id: id, serial: serial, secret: secret, deviceID: canonical, expires: expiry, expiresContinuousMS: expiresContinuous, deadlineBootID: CompanionClock.bootID, comparisonCode: comparison, macName: name, transportGeneration: transport.generation, serverPin: transport.serverPin, trustEpoch: epoch)
        return ["pairing_id": .string(id), "status": .string(response.status), "device_id": .string(canonical), "comparison_code": .string(comparison), "mac_name": .string(name), "expires_at": .string(rawExpiry), "expires_continuous_ms": .number(expiresContinuous), "deadline_boot_id": .string(CompanionClock.bootID)]
    }
    private func pollPair(_ p: [String: CompanionJSON]) async throws -> [String: CompanionJSON] {
        let id = try uuid(p, "pairing_id")
        guard let pair = pairings[id], pair.isValid, var transport = transports[pair.serial],
              transport.generation == pair.transportGeneration, transport.serverPin == pair.serverPin, trustEpochs[pair.deviceID] == pair.trustEpoch,
              UUID(uuidString: transport.hello.deviceId)?.uuidString.lowercased() == pair.deviceID else { pairings.removeValue(forKey: id); throw CompanionBoundaryError("pairing_expired", "Open a new pairing window on the phone.") }
        let response = try await control(deviceID:pair.deviceID) { try await transport.client.pollPair(id: id, secret: pair.secret) }
        guard pair.isValid, transports[pair.serial]?.generation == pair.transportGeneration, trustEpochs[pair.deviceID] == pair.trustEpoch else { throw CompanionBoundaryError("pairing_superseded", "The pairing connection changed. Start a new pairing window.") }
        guard response.pairingId.flatMap(UUID.init(uuidString:))?.uuidString.lowercased() == pair.id else { throw CompanionBoundaryError("invalid_pairing", "The phone returned a different pairing request.") }
        if response.status == "approved" {
            guard let credential = response.credential, let responseID = response.deviceId, UUID(uuidString: responseID)?.uuidString.lowercased() == pair.deviceID, let trust = response.trustId else { throw CompanionBoundaryError("invalid_pairing", "Phone pairing identity did not match.") }
            try await transport.client.setCredential(credential, trustID: trust)
            let identity = try await control(deviceID:pair.deviceID) { try await transport.client.identity() }
            guard pair.isValid, transports[pair.serial]?.generation == pair.transportGeneration, trustEpochs[pair.deviceID] == pair.trustEpoch else { throw CompanionBoundaryError("pairing_superseded", "The pairing connection changed. Start a new pairing window.") }
            guard UUID(uuidString: identity.deviceId)?.uuidString.lowercased() == pair.deviceID, identity.trustId == trust else { throw CompanionBoundaryError("identity_mismatch", "The approved phone identity did not match.") }
            try await transport.client.setExpectedDeviceID(pair.deviceID)
            guard !stopping, transports[pair.serial]?.generation == pair.transportGeneration, trustEpochs[pair.deviceID] == pair.trustEpoch else { throw CancellationError() }
            let candidateID = try uuid(p, "pairing_id")
            let candidateUUID = UUID(uuidString:candidateID)!
            let record = try CompanionCredentialRecord(deviceID:pair.deviceID,trustID:trust,credential:credential,serverPin:transport.serverPin)
            if !storage.pendingAdmissions.contains(where: { $0.id == candidateUUID }) {
                guard storage.pendingAdmissions.count < 32 else { throw CompanionBoundaryError("admission_capacity", "Recover or Forget an earlier pending pairing before adding another.") }
                storage.pendingAdmissions.append(.init(id:candidateUUID,deviceID:pair.deviceID,trustID:trust,serverPin:transport.serverPin,serial:pair.serial,expires:Date().addingTimeInterval(600),deadlineBootID:CompanionClock.bootID,deadlineMS:CompanionClock.nowMS()+600_000,phase:"staged"))
                try persist()
            }
            guard let pending = storage.pendingAdmissions.first(where: { $0.id == candidateUUID }) else { throw CompanionBoundaryError("candidate_unavailable", "The pending pairing journal is unavailable.") }
            #if DEBUG
            try testingHooks?.fault("candidate_stage")
            #endif
            try CompanionPendingCredentialStore.stage(.init(record:record,expires:pending.expires),id:candidateUUID)
            transport.verified = true; try await admit(transport, deviceID: pair.deviceID, trustID: trust, explicitRePair: true,candidateID:candidateUUID)
            try clearCommittedCandidate(candidateUUID)
            guard pair.isValid, transports[pair.serial]?.generation == pair.transportGeneration, trustEpochs[pair.deviceID] == pair.trustEpoch else { throw CompanionBoundaryError("pairing_superseded", "The pairing connection changed. Reconnect explicitly.") }
            transports[pair.serial] = transport
            pairings.removeValue(forKey: id); startPoller(pair.deviceID)
        }
        // Pairing credential is deliberately omitted from IPC replies.
        return ["pairing_id": .string(id), "status": .string(response.status), "device_id": .string(pair.deviceID), "comparison_code": .string(pair.comparisonCode), "mac_name": .string(pair.macName), "expires_at": .string(ISO8601DateFormatter().string(from: pair.expires)), "expires_continuous_ms": .number(pair.expiresContinuousMS), "deadline_boot_id": .string(pair.deadlineBootID)]
    }
    private func startPoller(_ deviceID: String) {
        pollers.removeValue(forKey: deviceID)?.cancel()
        pollerTokens.removeValue(forKey: deviceID)
        guard let generation = verified(deviceID)?.generation else { return }
        let token = UUID(); pollerTokens[deviceID] = token
        pollers[deviceID] = Task { [weak self] in
            var capacityDelayMS = 500
            while !Task.isCancelled {
                guard let self, await self.ownsPoller(deviceID, generation: generation, token: token) else { return }
                do {
                    try await self.poll(deviceID, expectedGeneration: generation)
                    capacityDelayMS = 500
                } catch let error as CompanionBoundaryError where error.code == "poll_capacity" {
                    // Android's previous long poll can still own its event slot
                    // after a reconnect. Keep the verified transport and cursor.
                    do { try await Task.sleep(for: .milliseconds(capacityDelayMS)) }
                    catch { return }
                    capacityDelayMS = min(capacityDelayMS * 2, 2_000)
                } catch {
                    guard !Task.isCancelled else { return }
                    await self.pollFailed(deviceID, error: error, expectedGeneration: generation, token: token)
                    return
                }
            }
        }
    }
    private func ownsPoller(_ deviceID: String, generation: UUID, token: UUID) -> Bool {
        !stopping && pollerTokens[deviceID] == token && verified(deviceID)?.generation == generation
    }
    private func poll(_ deviceID: String, expectedGeneration: UUID) async throws {
        guard let transport = verified(deviceID), transport.generation == expectedGeneration,
              let device = storage.devices.first(where: { $0.deviceID == deviceID }) else { throw CompanionBoundaryError("phone_unavailable", "Phone disconnected.") }
        let page = try await transport.client.events(after: device.sequence, epoch: device.epoch)
        #if DEBUG
        try await testingHooks?.checkpoint("events_received", deviceID)
        #endif
        guard verified(deviceID)?.generation == transport.generation, !Task.isCancelled else { throw CancellationError() }
        guard let index = storage.devices.firstIndex(where: { $0.deviceID == deviceID }) else { return }
        if page.resetRequired || (storage.devices[index].epoch != nil && storage.devices[index].epoch != page.epoch) {
            // A discontinuous stream cannot prove old notifications are still
            // active. Clear only their local projections before fresh events;
            // never dismiss on Android or discard explicit shares/files.
            storage.inbox.removeAll { $0.deviceID == deviceID && $0.kind == "notification_posted" }
            storage.devices[index].sequence = 0; storage.devices[index].epoch = page.epoch
            storage.devices[index].catalogChangeToken = UUID().uuidString.lowercased()
        }
        for event in page.events {
            guard verified(deviceID)?.generation == transport.generation, !Task.isCancelled else { throw CancellationError() }
            await receive(event, deviceID: deviceID, transport: transport)
            guard verified(deviceID)?.generation == transport.generation, !Task.isCancelled else { throw CancellationError() }
            storage.devices[index].sequence = event.sequence; storage.devices[index].epoch = page.epoch; try persist()
        }
        if storage.devices[index].sequence != page.nextSequence || storage.devices[index].epoch != page.epoch {
            storage.devices[index].sequence = page.nextSequence
            storage.devices[index].epoch = page.epoch
        }
        try persist()
        if page.events.isEmpty {
            // A page can scan past other trusts' events without delivering an
            // event. Pace consecutive short reads during that traffic.
            let cursorOnly = !page.resetRequired && device.epoch == page.epoch && page.nextSequence > device.sequence
            try await Task.sleep(for: .milliseconds(cursorOnly ? 500 : 100))
        }
    }
    private func receive(_ event: CompanionEvent, deviceID: String, transport: BrokerTransport) async {
        if event.kind == "command" {
            let payload = event.payload["payload"]?.object ?? [:], kind = event.payload["kind"]?.string ?? "", id = event.payload["request_id"]?.string ?? event.eventId
            guard !storage.registry.isLocalStop(requestID: id) else { return }
            do {
                guard !storage.localCommands.contains(id.lowercased()) else { throw CompanionBoundaryError("request_conflict", "A local command identity cannot be reused for a phone action.") }
                let budget = try await control(deviceID:deviceID) { try await transport.client.phoneCommandDeadline(event.payload) }
                guard !stopping, verified(deviceID)?.generation == transport.generation, budget.isValid else { throw CompanionBoundaryError("command_expired", "The phone command expired or its connection changed.") }
                if ["share_text", "share_url", "clipboard_text"].contains(kind) {
                    let action = try CompanionShareAction.validated(kind: kind, payload: payload)
                    if !storage.inbox.contains(where: { $0.id == id }) { storage.inbox.append(.init(id: id, deviceID: deviceID, kind: kind, created: Date(), payload: payload)); boundInbox(); try persist() }
                    if action != .send {
                        let receipt = try await enqueueHost(id: id, deviceID: deviceID, kind: kind, payload: payload, continuousDeadline: budget)
                        try persist()
                        if receipt.status != "accepted" { try await control(deviceID:deviceID) { try await transport.client.acknowledge(commandID: id, status: receipt.status, result: receipt.result) } }
                        return
                    }
                    try await control(deviceID:deviceID) { try await transport.client.acknowledge(commandID: id, status: "applied", result: ["state": .string("received_inbox")]) }
                    return
                }
                if kind == "stop_all" { try await enqueueStopAll(id: id, deviceID: deviceID, continuousDeadline: budget); return }
                if kind == "set_export" {
                    if let receipt = try await applyExport(deviceID: deviceID, id: id, payload: payload, continuousDeadline: budget), receipt.status != "accepted" { try await control(deviceID:deviceID) { try await transport.client.acknowledge(commandID: id, status: receipt.status, result: receipt.result) } }
                    return
                }
                if kind == "run_preset" {
                    _ = try CompanionDesktopPreset(payload: payload)
                    guard payload["trust_id"]?.string.flatMap(UUID.init(uuidString:))?.uuidString.lowercased() == storage.devices.first(where: { $0.deviceID == deviceID })?.trustID else { throw CompanionBoundaryError("trust_changed", "The preset belongs to a different pairing.") }
                }
                guard ["open_app", "stop_session", "stop_all", "set_audio_route", "retry_audio", "set_profile", "set_screen_power", "set_export", "diagnostics_request", "run_preset"].contains(kind) else { throw CompanionBoundaryError("unsupported_command", "The phone requested an unsupported Mac action.") }
                let receipt = try await enqueueHost(id: id, deviceID: deviceID, kind: kind, payload: payload, continuousDeadline: budget)
                try persist()
                if receipt.status != "accepted" { try await control(deviceID:deviceID) { try await transport.client.acknowledge(commandID: id, status: receipt.status, result: receipt.result) } }
            } catch {
                try? await control(deviceID:deviceID) { try await transport.client.acknowledge(commandID: id, status: (error as? CompanionBoundaryError)?.code == "selection_outcome_unknown" ? "unknown" : "rejected", result: ["code": .string((error as? CompanionBoundaryError)?.code ?? "host_unavailable")]) }
            }
        } else if event.kind == "catalog_preferences" {
            guard let id = event.payload["request_id"]?.string else { return }
            guard !storage.registry.isLocalStop(requestID: id) else { return }
            do { _ = try await applyExport(deviceID: deviceID, id: id, payload: event.payload) }
            catch {
                // Accepted policy remains authoritative, but an unavailable host is an explicit failed receipt.
                guard !storage.localCommands.contains(id.lowercased()) else { return }
                try? await control(deviceID:deviceID) { try await transport.client.acknowledge(commandID: id, status: (error as? CompanionBoundaryError)?.code == "selection_outcome_unknown" ? "unknown" : "rejected", result: ["code": .string((error as? CompanionBoundaryError)?.code ?? "export_apply_failed")]) }
            }
        } else if event.kind == "catalog_changed" {
            guard let index = storage.devices.firstIndex(where: { $0.deviceID == deviceID && $0.enabled && $0.trustID != nil }),
                  event.targetTrustId == nil || event.targetTrustId.flatMap(UUID.init(uuidString:))?.uuidString.lowercased() == storage.devices[index].trustID,
                  let eventID = UUID(uuidString: event.eventId)?.uuidString.lowercased(),
                  storage.devices[index].lastCatalogEventID != eventID else { return }
            storage.devices[index].lastCatalogEventID = eventID
            storage.devices[index].catalogChangeToken = UUID().uuidString.lowercased()
        } else if ["clipboard", "clipboard_text", "share", "share_text", "share_url", "file_shared", "notification_posted", "notification_removed"].contains(event.kind) {
            guard !storage.inbox.contains(where: { $0.id == event.eventId }) else { return }
            if event.kind == "notification_posted" || event.kind == "notification_removed" {
                guard let origin = event.targetTrustId.flatMap(UUID.init(uuidString:))?.uuidString.lowercased(),
                      storage.devices.contains(where: { $0.deviceID == deviceID && $0.enabled && $0.trustID == origin }) else { return }
                let key = event.payload["notification_key"]?.string
                storage.inbox.removeAll { $0.deviceID == deviceID && $0.kind == "notification_posted" && $0.payload["notification_key"]?.string == key }
                if event.kind == "notification_removed" { return }
            }
            storage.inbox.append(.init(id: event.eventId, deviceID: deviceID, kind: event.kind, created: Date(), payload: event.payload, trustID: event.kind == "notification_posted" ? event.targetTrustId?.lowercased() : nil))
            boundInbox()
        }
    }
    private func pollFailed(_ deviceID: String, error: Error, expectedGeneration: UUID, token: UUID) async {
        guard !stopping, pollerTokens[deviceID] == token,
              let current = verified(deviceID), current.generation == expectedGeneration,
              let transport = removeTransport(serial: current.serial) else { return }
        pollerTokens.removeValue(forKey: deviceID)
        pollers.removeValue(forKey: deviceID)
        let code = (error as? CompanionBoundaryError)?.code ?? "connection_lost"
        if ["unauthorized", "trust_revoked", "http_401"].contains(code) {
            storage.inbox.removeAll { $0.deviceID == deviceID && $0.kind == "notification_posted" }
        }
        if let i = storage.devices.firstIndex(where: { $0.deviceID == deviceID }) { storage.devices[i].lastError = code; try? persist() }
        _ = await retireForward(transport)
    }
    /// Register cleanup ownership synchronously, before any fallible journal or
    /// asynchronous boundary can discard the active transport.
    @discardableResult private func removeTransport(serial: String) -> BrokerTransport? {
        guard let transport = transports.removeValue(forKey: serial) else { return nil }
        retiringForwards[transport.generation] = transport.forward
        let deviceID = transport.hello.deviceId.lowercased()
        if publishedStates[deviceID]?.generation == transport.generation { publishedStates.removeValue(forKey: deviceID) }
        return transport
    }
    private func retireForward(_ transport: BrokerTransport) async -> Bool {
        await retireForward(transport.forward, generation: transport.generation)
    }
    private func retireForward(_ forward: BrokerOwnedForward, generation: UUID) async -> Bool {
        retiringForwards[generation] = forward
        if let retry = forwardRetries[generation], retry.next > Date() { return false }
        do {
            #if DEBUG
            try testingHooks?.fault("forward_close")
            #endif
            try await forward.close()
            retiringForwards.removeValue(forKey: generation); forwardRetries.removeValue(forKey: generation)
            return true
        } catch {
            let attempt = min(6, (forwardRetries[generation]?.attempt ?? 0) + 1)
            forwardRetries[generation] = (attempt, Date().addingTimeInterval(min(30, pow(2, Double(attempt - 1)))))
            return false
        }
    }
    private func maintain() {
        // Forward recovery must still run if the journal has failed closed.
        if !stopping, forwardReaper == nil {
            let due = retiringForwards.filter { (forwardRetries[$0.key]?.next ?? .distantPast) <= Date() }.prefix(4)
            if !due.isEmpty {
                forwardReaper = Task { [weak self] in
                    guard let self else { return }
                    for (generation, forward) in due { _ = await self.retireForward(forward, generation: generation) }
                    await self.finishForwardReaper()
                }
            }
        }
        guard !stopping, !persistenceFailure else { return }
        for pending in storage.pendingAdmissions where pending.phase == "committed" { try? clearCommittedCandidate(pending.id) }
        pruneRegistry()
        resolveStopAll()
        pairings = pairings.filter { $0.value.isValid }
        let now = CompanionClock.nowMS()
        for (serial, transport) in transports where !transport.verified && transport.admissionExpiryMS <= now {
            removeTransport(serial: serial)
            pairings = pairings.filter { $0.value.serial != serial }
        }
        let expiry = Date().addingTimeInterval(-86_400)
        receipts = receipts.filter { $0.value.created > expiry }
        try? persist()
        guard !persistenceFailure else { return }
        schedulePhoneMaintenance(now: now)
        scheduleDiscovery(now: now)
    }
    private func finishForwardReaper() { forwardReaper = nil }

    private func schedulePhoneMaintenance(now: Double) {
        let available = storage.devices.compactMap { device -> (BrokerDevice, BrokerTransport)? in
            guard phoneMaintenance[device.deviceID] == nil, let transport = verified(device.deviceID) else { return nil }
            return (device, transport)
        }
        guard !available.isEmpty else { return }
        let availableIDs = Set(available.map { $0.0.deviceID })
        let localIDs = Set(storage.localCommands)
        let aggregateChildren = Set(storage.stopAll.flatMap(\.children))
        var pendingIDs = Set<String>()
        var receiptsByDevice: [String: [BrokerTerminalReceipt]] = [:]
        for parent in storage.stopAll where parent.phoneReceipt != false && parent.receiptSuppressed != true &&
            !parent.delivered && parent.terminalStatus != nil {
            pendingIDs.insert(parent.id)
            if availableIDs.contains(parent.deviceID), (receiptRetry[parent.id]?.nextMS ?? 0) <= now,
               receiptsByDevice[parent.deviceID, default: []].count < 8 {
                receiptsByDevice[parent.deviceID, default: []].append(.stopAll(parent.id))
            }
        }
        for command in storage.registry.commands where command.status != "accepted" && command.receiptDelivered != true &&
            command.localStopTrustID == nil && command.phoneReceiptSuppressed != true && !localIDs.contains(command.id) && !aggregateChildren.contains(command.id) {
            pendingIDs.insert(command.id)
            if availableIDs.contains(command.deviceID), (receiptRetry[command.id]?.nextMS ?? 0) <= now,
               receiptsByDevice[command.deviceID, default: []].count < 8 {
                receiptsByDevice[command.deviceID, default: []].append(.command(command.id))
            }
        }
        receiptRetry = receiptRetry.filter { pendingIDs.contains($0.key) }
        for (device, transport) in available {
            let id = device.deviceID
            let queued = receiptsByDevice[id] ?? []
            let shouldPublish = heartbeatDue(device, generation: transport.generation, now: now)
            guard !queued.isEmpty || shouldPublish else { continue }
            phoneMaintenance[id] = Task { [weak self] in
                await self?.maintainPhone(id, generation: transport.generation, publishState: shouldPublish, receipts: queued)
            }
        }
    }

    private func maintainPhone(_ deviceID: String, generation: UUID, publishState: Bool, receipts: [BrokerTerminalReceipt]) async {
        defer { phoneMaintenance.removeValue(forKey: deviceID) }
        if publishState { await publish(deviceID, generation: generation, ifDue: true) }
        for receipt in receipts {
            guard currentPhone(deviceID, generation: generation) else { return }
            do {
                try await sendTerminalReceipt(receipt, to: deviceID, generation: generation)
                receiptRetry.removeValue(forKey: receipt.id)
            } catch {
                guard currentPhone(deviceID, generation: generation) else { return }
                let attempt = min(6, (receiptRetry[receipt.id]?.attempt ?? 0) + 1)
                receiptRetry[receipt.id] = (attempt, CompanionClock.nowMS() + min(30_000, pow(2, Double(attempt - 1)) * 1000))
            }
        }
    }

    private func sendTerminalReceipt(_ receipt: BrokerTerminalReceipt, to deviceID: String, generation: UUID) async throws {
        try await control(deviceID: deviceID) {
            guard currentPhone(deviceID, generation: generation), let transport = verified(deviceID) else { throw CancellationError() }
            switch receipt {
            case .command(let id):
                guard let command = storage.registry.commands.first(where: { $0.id == id && $0.deviceID == deviceID }),
                      command.status != "accepted", command.receiptDelivered != true, command.localStopTrustID == nil, command.phoneReceiptSuppressed != true,
                      !storage.localCommands.contains(id), !storage.stopAll.contains(where: { $0.children.contains(id) }) else { return }
                try await transport.client.acknowledge(commandID: id, status: command.status, result: command.result)
                guard currentPhone(deviceID, generation: generation) else { throw CancellationError() }
                storage.registry.markReceiptDelivered(id: id)
            case .stopAll(let id):
                guard let parent = storage.stopAll.first(where: { $0.id == id && $0.deviceID == deviceID }),
                      parent.phoneReceipt != false, parent.receiptSuppressed != true, !parent.delivered,
                      let status = parent.terminalStatus else { return }
                try await transport.client.acknowledge(commandID: id, status: status, result: ["sessions": .number(Double(parent.children.count))])
                guard currentPhone(deviceID, generation: generation) else { throw CancellationError() }
                if let index = storage.stopAll.firstIndex(where: { $0.id == id && $0.deviceID == deviceID }) {
                    storage.stopAll[index].delivered = true
                }
            }
            try persist()
        }
    }
    private func currentPhone(_ deviceID: String, generation: UUID) -> Bool {
        !stopping && !persistenceFailure && !Task.isCancelled && verified(deviceID)?.generation == generation
    }

    private func heartbeatDue(_ device: BrokerDevice, generation: UUID, now: Double) -> Bool {
        guard let published = publishedStates[device.deviceID], published.generation == generation else { return true }
        let profile = CompanionPerformanceProfile(rawValue: device.profile) ?? .balanced
        return now - published.completedMS >= profile.statusInterval * 1000
    }

    private func publish(_ deviceID: String, generation: UUID? = nil, ifDue: Bool = false) async {
        guard let expected = generation ?? verified(deviceID)?.generation else { return }
        do {
            try await control(deviceID: deviceID) {
                guard currentPhone(deviceID, generation: expected), let transport = verified(deviceID),
                      let device = storage.devices.first(where: { $0.deviceID == deviceID }) else { throw CancellationError() }
                if ifDue && !heartbeatDue(device, generation: expected, now: CompanionClock.nowMS()) { return }
                let sessions: [CompanionJSON] = storage.registry.sessions.filter { $0.deviceID == deviceID }.map {
                    .object(["session_id": .string($0.sessionID), "package_name": .string($0.package), "label": .string($0.label), "backend": .string($0.backend), "phase": .string($0.phase)])
                }
                let preferences = try? DeviceAudioPreferences.loadSnapshot(paths: catalog.paths)
                let reportedStatus: [String: CompanionJSON]?
                if let audio = audioStatuses[deviceID], Date().timeIntervalSince(audio.2) <= 10, storage.registry.hosts.contains(where: { $0.owner == audio.0 && $0.generation == audio.1 && $0.deviceID == deviceID }) {
                    reportedStatus = audio.3
                } else {
                    reportedStatus = nil
                }
                let audio = Self.publishedAudioSettings(serial: transport.serial, preferences: preferences, reportedStatus: reportedStatus)
                var state: [String: CompanionJSON] = ["sessions": .array(sessions), "profile": .string(device.profile),
                    "connection_state": .string("connected"), "audio_status": .object(audio.status)]
                if let route = audio.route { state["audio_route"] = .string(route) }
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                let fingerprint = CompanionClient.sha256(try encoder.encode(CompanionJSON.object(state)))
                let prior = publishedStates[deviceID]
                let unchanged = transport.hello.capabilities.contains("state_heartbeat") && prior?.generation == expected && prior?.fingerprint == fingerprint
                do {
                    try await transport.client.publishState(unchanged ? ["unchanged": .bool(true)] : state)
                } catch let error as CompanionBoundaryError where unchanged && error.code == "snapshot_required" {
                    guard currentPhone(deviceID, generation: expected) else { throw CancellationError() }
                    try await transport.client.publishState(state)
                }
                guard currentPhone(deviceID, generation: expected) else { return }
                publishedStates[deviceID] = (expected, CompanionClock.nowMS(), fingerprint)
            }
        } catch { /* The last confirmed publication remains authoritative. */ }
    }

    static func publishedAudioSettings(serial: String, preferences: DeviceAudioPreferences.Snapshot?,
                                       reportedStatus: [String: CompanionJSON]?) -> (route: String?, status: [String: CompanionJSON]) {
        guard let preferences else {
            return (nil, ["phase": .string("unavailable"), "message": .string("The Mac couldn’t read audio settings. Check the audio route on the Mac.")])
        }
        let current = preferences.route(for: serial)
        let route = current == .macAndPhone ? "mac_and_phone" : current.rawValue
        if let reportedStatus, reportedStatus["route"]?.string == route { return (route, reportedStatus) }
        let message = reportedStatus == nil ? "No live Mac session owner has reported audio output status."
            : "Waiting for the Mac to report output on the current audio route."
        return (route, ["phase": .string("unavailable"), "message": .string(message)])
    }

    private func reconnectDue(_ device: BrokerDevice, now: Double) -> Bool {
        device.enabled && device.trustID != nil && transports[device.preferredSerial] == nil &&
            !connecting.contains(device.preferredSerial) && reconnecting[device.deviceID] == nil &&
            (retryAfter[device.deviceID] ?? -.infinity) <= now
    }

    private func scheduleDiscovery(now: Double) {
        guard automaticReconnect, discovery == nil, reconnecting.count < 2, now - lastDiscoveryMS >= 2000,
              storage.devices.contains(where: { reconnectDue($0, now: now) }) else { return }
        lastDiscoveryMS = now
        discovery = Task { [weak self] in await self?.discoverReconnectCandidates() }
    }

    private func discoverReconnectCandidates() async {
        defer { discovery = nil }
        let devices: [AndroidDevice]
        do {
            #if DEBUG
            if let fixture = testingHooks?.discoverDevices { devices = try await fixture() }
            else { devices = try await AndroidDiscovery().devices() }
            #else
            devices = try await AndroidDiscovery().devices()
            #endif
        } catch { return }
        guard !stopping, !persistenceFailure, !Task.isCancelled else { return }
        let scoped = CompanionQAScope.current?.filterDevices(devices) ?? devices
        let available = Set(scoped.filter { $0.state == "device" }.map(\.serial))
        let now = CompanionClock.nowMS()
        let due = storage.devices.filter { reconnectDue($0, now: now) && available.contains($0.preferredSerial) }
        for device in due.prefix(max(0, 2 - reconnecting.count)) {
            guard let trustID = device.trustID else { continue }
            let target = BrokerReconnectTarget(deviceID: device.deviceID, serial: device.preferredSerial, trustID: trustID, epoch: trustEpoch(device.deviceID))
            reconnecting[device.deviceID] = Task { [weak self] in await self?.reconnect(target) }
        }
    }

    private func checkReconnectTarget(_ target: BrokerReconnectTarget?) throws {
        guard let target else { return }
        try Task.checkCancellation()
        guard !stopping, !persistenceFailure, trustEpochs[target.deviceID] == target.epoch,
              storage.devices.contains(where: { $0.deviceID == target.deviceID && $0.preferredSerial == target.serial &&
                  $0.enabled && $0.trustID == target.trustID }) else { throw CancellationError() }
    }

    private func reconnect(_ target: BrokerReconnectTarget) async {
        defer { reconnecting.removeValue(forKey: target.deviceID) }
        do {
            _ = try await connect(serial: target.serial, reconnecting: target)
        } catch is CancellationError { return }
        catch {
            do { try checkReconnectTarget(target) } catch { return }
            guard verified(target.deviceID) == nil, let index = storage.devices.firstIndex(where: { $0.deviceID == target.deviceID }) else { return }
            let code = (error as? CompanionBoundaryError)?.code ?? "connection_lost"
            if storage.devices[index].lastError != code { storage.devices[index].lastError = code; try? persist() }
            let attempt = min(5, (reconnectAttempts[target.deviceID] ?? 0) + 1)
            reconnectAttempts[target.deviceID] = attempt
            retryAfter[target.deviceID] = CompanionClock.nowMS() + (min(30, pow(2, Double(attempt))) + Double.random(in: 0...0.5)) * 1000
        }
    }
    private func markLocalCommand(_ id: UUID) {
        let value = id.uuidString.lowercased()
        if !storage.localCommands.contains(value) { storage.localCommands.append(value) }
        if storage.localCommands.count > 512 { storage.localCommands.removeFirst(storage.localCommands.count - 512) }
    }
    private func enqueueLocalStop(_ payload: [String: CompanionJSON], requestID: UUID, deviceID: String,
                                  requester: CompanionBrokerOwner) throws -> [String: CompanionJSON] {
        guard requester.isAlive else { throw CompanionBoundaryError("unauthorized_ipc", "The requesting Mac app is no longer running.") }
        guard payload.count == 5, let expected = payload["expected_owner"]?.object, expected.count == 2,
              let pid = Int32(exactly: try integer(expected, "pid")), pid > 1,
              let sessionID = UUID(uuidString: try string(payload, "session_id")) else {
            throw CompanionBoundaryError("invalid_request", "Missing exact Mac session identity. Refresh Sessions.")
        }
        let start = try integer(expected, "start"), generation = try integer(payload, "expected_generation")
        guard start > 0, generation > 0 else { throw CompanionBoundaryError("invalid_request", "Missing exact Mac session identity. Refresh Sessions.") }
        let expectedTrust = try uuid(payload, "expected_trust_id")
        guard let device = storage.devices.first(where: { $0.deviceID == deviceID }), let trust = device.trustID,
              UUID(uuidString: trust)?.uuidString.lowercased() == expectedTrust else {
            throw CompanionBoundaryError("trust_changed", "This phone’s saved pairing has changed. Refresh Sessions.")
        }
        guard !storage.stopAll.contains(where: { $0.id == requestID.uuidString.lowercased() }) else {
            throw CompanionBoundaryError("request_conflict", "A stop-all command identity cannot be reused for one Mac session.")
        }
        pruneRegistry()
        let command = try storage.registry.enqueueLocalStop(requestID: requestID, deviceID: deviceID, sessionID: sessionID,
            expectedOwner: .init(pid: pid, start: UInt64(start)), expectedGeneration: generation, trustID: trust,
            aliases: device.aliases, phoneOnline: verified(deviceID) != nil)
        markLocalCommand(requestID)
        try persist()
        return ["request_id": .string(command.id), "status": .string(command.status), "result": .object(command.result)]
    }
    private func ensureLauncher(_ deviceID: String) async throws {
        pruneRegistry()
        if storage.registry.hosts.contains(where: { $0.deviceID == deviceID && $0.role == "launcher" && $0.commandProtocol == 2 && $0.owner.isAlive }) { return }
        if storage.registry.hosts.contains(where: { $0.deviceID == deviceID && $0.role == "launcher" && $0.commandProtocol != 2 && $0.owner.isAlive }) { throw CompanionBoundaryError("owner_update_required", "Quit the older DroidAlly launcher and open the updated installed application before phone control.") }
        if let boot = hostBootstrap { try await boot.value }
        else {
            guard let host = storage.hostApplication else { throw CompanionBoundaryError("launcher_not_registered", "Open the installed DroidAlly application once to enable phone launch.") }
            let boot = Task {
                try await Task.detached(priority: .utility) { try host.revalidate() }.value
                _ = try await ProcessRunner.run("/usr/bin/open", arguments: host.openArguments(), timeout: 5)
                let deadline = CompanionClock.nowMS() + 20_000
                while CompanionClock.nowMS() < deadline {
                    try Task.checkCancellation()
                    self.pruneRegistry()
                    if self.storage.registry.hosts.contains(where: { $0.deviceID == deviceID && $0.role == "launcher" && $0.commandProtocol == 2 && $0.owner.isAlive }) { return }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                throw CompanionBoundaryError("launcher_start_timeout", "DroidAlly opened but did not become ready for this phone. Open the Mac app and retry.", retryable: true)
            }
            hostBootstrap = boot
            do { try await boot.value; hostBootstrap = nil } catch { hostBootstrap = nil; throw error }
        }
        guard storage.registry.hosts.contains(where: { $0.deviceID == deviceID && $0.role == "launcher" && $0.commandProtocol == 2 && $0.owner.isAlive }) else { throw CompanionBoundaryError("launcher_unavailable", "The updated Mac launcher is unavailable for this phone.", retryable: true) }
    }
    private func enqueueHost(id: String, deviceID: String, kind: String, payload: [String: CompanionJSON], deadline: Date? = nil, continuousDeadline: CompanionCommandDeadline? = nil) async throws -> CompanionBrokerCommand {
        guard !storage.stopAll.contains(where: { $0.id == id.lowercased() }) else { throw CompanionBoundaryError("request_conflict", "A stop-all command identity cannot be reused for another action.") }
        let budget = try continuousDeadline ?? CompanionCommandDeadline(issuedMS: CompanionClock.nowMS(), expiresMS: CompanionClock.nowMS() + 29_999)
        if ["open_app", "set_export", "run_preset", "share_text", "share_url", "clipboard_text"].contains(kind) { try await ensureLauncher(deviceID) }
        guard !stopping else { throw CancellationError() }
        guard !storage.stopAll.contains(where: { $0.id == id.lowercased() }) else { throw CompanionBoundaryError("request_conflict", "A stop-all command identity cannot be reused for another action.") }
        return try storage.registry.enqueue(id: id, deviceID: deviceID, kind: kind, payload: payload, deadline: deadline, continuousDeadline: budget)
    }
    private func applyExport(deviceID: String, id: String, payload: [String: CompanionJSON], deadline: Date? = nil, continuousDeadline: CompanionCommandDeadline? = nil) async throws -> CompanionBrokerCommand? {
        guard !storage.stopAll.contains(where: { $0.id == id.lowercased() }) else { throw CompanionBoundaryError("request_conflict", "A stop-all command identity cannot be reused for an export action.") }
        let budget = try continuousDeadline ?? CompanionCommandDeadline(issuedMS: CompanionClock.nowMS(), expiresMS: CompanionClock.nowMS() + 29_999)
        guard let deviceIndex = storage.devices.firstIndex(where: { $0.deviceID == deviceID }), let trust = storage.devices[deviceIndex].trustID,
              let selected = payload["selected"]?.bool, let package = payload["package_name"]?.string else { throw CompanionBoundaryError("invalid_selection", "Missing export selection identity.") }
        let revision = try integer(payload, "selection_revision")
        let canonical: [String: CompanionJSON] = ["package_name": .string(package), "selected": .bool(selected), "selection_revision": .number(Double(revision))]
        if let prior = storage.registry.commands.first(where: { $0.id == id.lowercased() }) {
            guard prior.deviceID == deviceID, prior.kind == "set_export", prior.payload == canonical else { throw CompanionBoundaryError("request_conflict", "An export command identity was reused.") }
            return prior
        }
        do { try await CoreAvailabilityAuthority.requireCompanionPolicySafe() }
        catch { throw CompanionBoundaryError("availability_update_required", "Open DroidAlly on the Mac and finish Spotlight setup to update its availability service before changing exported apps.", retryable: true) }
        guard !stopping else { throw CancellationError() }
        guard !storage.stopAll.contains(where: { $0.id == id.lowercased() }) else { throw CompanionBoundaryError("request_conflict", "A stop-all command identity cannot be reused for an export action.") }
        guard storage.devices.first(where: { $0.deviceID == deviceID })?.trustID == trust else { throw CompanionBoundaryError("trust_changed", "Pairing authority changed while applying app visibility.") }
        guard budget.isValid else { throw CompanionBoundaryError("command_expired", "App selection expired before admission.") }
        let outcome = try catalog.applyCompanionExportOutcome(deviceID: deviceID, trustID: trust, packageName: package, selected: selected, revision: revision)
        do {
            let selection = try catalog.companionExportSelection(deviceID: deviceID)
            if storage.devices[deviceIndex].exportSelection != selection {
                storage.devices[deviceIndex].catalogChangeToken = UUID().uuidString.lowercased()
            }
            storage.devices[deviceIndex].exportSelection = selection
            try persist()
        } catch { throw CompanionBoundaryError("selection_outcome_unknown", "The selection may be saved, but its Mac receipt could not be published. Inspect its state before a new explicit retry.") }
        // An equal policy revision without its exact broker receipt is a crash
        // gap, not permission to repeat wrapper materialization.
        if outcome == .replayed {
            let receipt = try storage.registry.recordCommittedIntent(id: id, deviceID: deviceID, kind: "set_export", payload: canonical, ambiguous: true)
            try persist(); return receipt
        }
        guard outcome != .stale else { let rejected = try storage.registry.reject(id: id, deviceID: deviceID, kind: "set_export", payload: canonical, code: "stale_selection"); try persist(); return rejected }
        do {
            // Selection publication is already durable admission. A later host
            // readiness/expiry failure cannot undo it or truthfully reject it.
            if !storage.localCommands.contains(id.lowercased()), let transport = verified(deviceID) {
                try await control(deviceID:deviceID) { try await transport.client.acknowledge(commandID: id, status: "admitted") }
            }
            let receipt = try await enqueueHost(id: id, deviceID: deviceID, kind: "set_export", payload: canonical, deadline: deadline, continuousDeadline: budget)
            storage.registry.markIntentCommitted(id: id)
            try persist(); return receipt
        } catch {
            let receipt = try storage.registry.recordCommittedIntent(id: id, deviceID: deviceID, kind: "set_export", payload: canonical)
            do { try persist() } catch { throw CompanionBoundaryError("selection_outcome_unknown", "The selection was saved but its final receipt is unavailable.") }
            return receipt
        }
    }
    private func enqueueStopAll(id: String, deviceID: String, deadline: Date? = nil, continuousDeadline: CompanionCommandDeadline? = nil, phoneReceipt: Bool = true) async throws {
        let budget = try continuousDeadline ?? CompanionCommandDeadline(issuedMS: CompanionClock.nowMS(), expiresMS: CompanionClock.nowMS() + 29_999)
        let expiry = deadline ?? Date().addingTimeInterval(budget.remainingMS / 1000)
        let id = UUID(uuidString: id)?.uuidString.lowercased() ?? id
        guard UUID(uuidString: id) != nil else { throw CompanionBoundaryError("invalid_command", "Invalid stop-all command identity.") }
        guard !storage.registry.commands.contains(where: { $0.id == id }) else { throw CompanionBoundaryError("request_conflict", "A command identity cannot be reused for stop-all.") }
        if let previous = storage.stopAll.first(where: { $0.id == id }) {
            guard previous.deviceID == deviceID, (previous.phoneReceipt != false) == phoneReceipt else { throw CompanionBoundaryError("request_conflict", "A stop-all identity was reused with another device or origin.") }
        }
        if !storage.stopAll.contains(where: { $0.id == id }) {
            if storage.stopAll.count >= 64 {
                guard let removable = storage.stopAll.firstIndex(where: { $0.delivered || $0.receiptSuppressed == true }) else { throw CompanionBoundaryError("command_capacity", "Too many stop-all receipts are pending.") }
                storage.stopAll.remove(at: removable)
            }
            let sessions = storage.registry.sessions.filter { $0.deviceID == deviceID && !["stopped", "failed"].contains($0.phase) }
            guard storage.registry.commands.filter({ $0.status == "accepted" }).count + sessions.count <= 64 else { throw CompanionBoundaryError("command_capacity", "Too many Mac commands are pending.") }
            let original = storage.registry
            var children: [String] = []
            do {
                for session in sessions {
                    let child = UUID().uuidString.lowercased()
                    _ = try storage.registry.enqueue(id: child, deviceID: deviceID, kind: "stop_session", payload: ["session_id": .string(session.sessionID)], continuousDeadline: budget)
                    children.append(child)
                }
            } catch { storage.registry = original; throw error }
            storage.stopAll.append(.init(id: id, deviceID: deviceID, children: children, expires: expiry, delivered: false, phoneReceipt: phoneReceipt))
        }
        resolveStopAll()
        try persist()
    }
    private func readDiskIcon(_ hash: String) throws -> Data? {
        guard hash.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { throw CompanionBoundaryError("invalid_hash", "Invalid icon content hash.") }
        let url = directory.appendingPathComponent("icons", isDirectory: true).appendingPathComponent(hash + ".png")
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }; defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_mode & S_IFMT == S_IFREG, st.st_mode & 0o077 == 0, st.st_size > 0, st.st_size <= 262_144 else { return nil }
        let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
        guard CompanionClient.sha256(bytes) == hash else { return nil }
        return bytes
    }
    private func writeDiskIcon(_ bytes: Data, hash: String) throws {
        guard hash.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil, bytes.count <= 262_144, CompanionClient.sha256(bytes) == hash else { return }
        let folder = directory.appendingPathComponent("icons", isDirectory: true)
        try CompanionBrokerIPC.prepareDirectory(folder)
        var entries: [(URL, Int64, Date)] = []
        for entry in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            guard entry.lastPathComponent.range(of: "^[a-f0-9]{64}\\.png$", options: .regularExpression) != nil else { continue }
            var st = stat(); guard lstat(entry.path, &st) == 0, st.st_uid == geteuid(), st.st_mode & S_IFMT == S_IFREG, st.st_size <= 262_144 else { continue }
            entries.append((entry, st.st_size, Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec))))
            guard entries.count <= 256 else { return }
        }
        var total = entries.reduce(Int64(0)) { $0 + $1.1 }
        for entry in entries.sorted(by: { $0.2 < $1.2 }) where entries.count >= 256 || total + Int64(bytes.count) > 67_108_864 {
            try FileManager.default.removeItem(at: entry.0); total -= entry.1; entries.removeAll { $0.0 == entry.0 }
        }
        let url = folder.appendingPathComponent(hash + ".png")
        try bytes.write(to: url, options: .atomic); try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private func stopAllStatus(parent: BrokerStopAll, children: [CompanionBrokerCommand]) -> String? {
        if let terminal = parent.terminalStatus, ["applied", "rejected", "unknown"].contains(terminal) { return terminal }
        guard children.allSatisfy({ $0.status != "accepted" }) else { return nil }
        // A pruned or legacy missing child is unavailable evidence, never a
        // reason to revive the action or leave its parent accepted forever.
        guard children.count == parent.children.count else { return "unknown" }
        return children.contains(where: { $0.status == "unknown" }) ? "unknown" : (children.allSatisfy({ $0.status == "applied" }) ? "applied" : "rejected")
    }
    private func resolveStopAll() {
        let unresolved = storage.stopAll.indices.filter { index in
            let parent = storage.stopAll[index]
            return !parent.delivered && (parent.phoneReceipt == false || !["applied", "rejected", "unknown"].contains(parent.terminalStatus ?? ""))
        }
        guard !unresolved.isEmpty else { return }
        let commands = Dictionary(grouping: storage.registry.commands, by: \.id)
        for index in unresolved {
            let parent = storage.stopAll[index]
            let children = parent.children.flatMap { commands[$0] ?? [] }.filter { $0.deviceID == parent.deviceID }
            guard let status = stopAllStatus(parent: parent, children: children) else { continue }
            if parent.terminalStatus != status { storage.stopAll[index].terminalStatus = status }
            if parent.phoneReceipt == false { storage.stopAll[index].delivered = true }
        }
    }
    private func suppressPhoneReceipts(_ deviceID: String) {
        storage.registry.revoke(deviceID: deviceID)
        for index in storage.stopAll.indices where storage.stopAll[index].deviceID == deviceID {
            storage.stopAll[index].receiptSuppressed = true
        }
    }
    private func boundInbox() {
        while storage.inbox.count > 64 || ((try? JSONEncoder().encode(storage.inbox).count) ?? Int.max) > 2_097_152 { if storage.inbox.isEmpty { break }; storage.inbox.removeFirst() }
    }
    private func status() -> [String: CompanionJSON] {
        let devices: [CompanionJSON] = storage.devices.map { device in
            .object(["device_id": .string(device.deviceID), "device_name": .string(device.name), "serial": .string(device.preferredSerial), "aliases": .array(device.aliases.map(CompanionJSON.string)), "connected": .bool(verified(device.deviceID) != nil), "paired": .bool(device.trustID != nil), "connection_error": device.lastError.map(CompanionJSON.string) ?? .null, "enabled": .bool(device.enabled), "profile": .string(device.profile), "trust_id": device.trustID.map(CompanionJSON.string) ?? .null, "catalog_change_token": device.trustID == nil ? .null : device.catalogChangeToken.map(CompanionJSON.string) ?? .null, "capabilities": .array(verified(device.deviceID)?.hello.capabilities.map(CompanionJSON.string) ?? [])])
        }
        let sessionValues = (try? json(storage.registry.sessions))?.array ?? []
        let sessions: [CompanionJSON] = zip(storage.registry.sessions, sessionValues).compactMap { session, value in
            guard var fields = value.object else { return nil }
            let host = storage.registry.host(owner: session.owner, generation: session.generation, deviceID: session.deviceID)
            fields["owner_command_protocol"] = .number(Double(host.map { $0.commandProtocol ?? 1 } ?? 0))
            fields["local_stop_supported"] = .bool(host?.supportsLocalSessionStop == true && host?.commandProtocol == 2)
            return .object(fields)
        }
        return ["devices": .array(devices), "sessions": .array(sessions), "broker_version": .number(1), "supports_local_session_stop": .bool(true), "pending_pairings": .array(storage.pendingAdmissions.map { .object(["device_id":.string($0.deviceID),"serial":.string($0.serial),"phase":.string($0.phase),"expires":.number($0.expires.timeIntervalSinceReferenceDate)]) })]
    }
    private func verified(_ deviceID: String) -> BrokerTransport? {
        guard let device = storage.devices.first(where: { $0.deviceID == deviceID && $0.enabled && $0.trustID != nil }),
              let transport = transports[device.preferredSerial], transport.verified,
              UUID(uuidString: transport.hello.deviceId)?.uuidString.lowercased() == deviceID else { return nil }
        return transport
    }
    private func pruneRegistry() {
        var registry = storage.registry
        if registry.prune() { storage.registry = registry }
    }
    private func persist() throws {
        guard !stopping else { throw CancellationError() }
        let currentFingerprint = CompanionBrokerJournal.fingerprint(storageURL)
        if !journalNeedsEncoding, let persistedFingerprint, currentFingerprint == persistedFingerprint { return }
        #if DEBUG
        try testingHooks?.fault("persist_before_encoding")
        #endif
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let bytes = try encoder.encode(storage)
        guard bytes.count <= 4_194_304 else { throw CompanionBoundaryError("broker_storage_capacity", "Companion storage reached its bounded capacity.") }
        if bytes == persistedBytes, let persistedFingerprint, currentFingerprint == persistedFingerprint {
            journalNeedsEncoding = false
            return
        }
        do {
            let fingerprint = try CompanionBrokerJournal.write(bytes, to: storageURL) { point in
                #if DEBUG
                try testingHooks?.fault(point)
                #endif
            }
            persistedBytes = bytes; persistedFingerprint = fingerprint; journalNeedsEncoding = false
            let pending = storage.registry.commands.filter { $0.status == "accepted" && $0.admitted != true }
            let keys = Set(pending.map { $0.id })
            for pid in Set(pending.filter { !notifiedCommands.contains($0.id) }.map { $0.owner.pid }) { CompanionCommandWakeup.post(ownerPID: pid) }
            notifiedCommands = keys
        }
        catch { persistenceFailure = true; throw error }
    }
    private func checkCancelled(_ requestID: UUID) throws { if cancelled.remove(requestID) != nil { throw CompanionBoundaryError("cancelled", "Companion operation was cancelled.") } }
    private func checkCatalogReadScope(deviceID: String, trustID: String, epoch: UUID?, generation: UUID) throws {
        try Task.checkCancellation()
        guard !stopping, trustEpochs[deviceID] == epoch, verified(deviceID)?.generation == generation,
              storage.devices.contains(where: { $0.deviceID == deviceID && $0.enabled && $0.trustID == trustID }) else {
            throw CompanionBoundaryError("trust_changed", "The phone connection or pairing changed during catalog discovery. Refresh the connection.")
        }
    }
    private func control<T>(deviceID:String,_ body: () async throws -> T) async throws -> T {
        guard !stopping else { throw CancellationError() }
        let canonical=UUID(uuidString:deviceID)?.uuidString.lowercased() ?? deviceID
        try await scheduler.acquire(bulk:false,group:canonical)
        do {try Task.checkCancellation();guard !stopping else {throw CancellationError()};let value=try await body();await scheduler.release(bulk:false,group:canonical);return value}
        catch {await scheduler.release(bulk:false,group:canonical);throw error}
    }
    private func bulk<T>(deviceID:String,_ body: () async throws -> T) async throws -> T {
        guard !stopping else { throw CancellationError() }
        let profile=CompanionPerformanceProfile(rawValue:storage.devices.first(where:{$0.deviceID==deviceID})?.profile ?? "balanced") ?? .balanced
        try await scheduler.acquire(bulk:true,group:deviceID,limit:profile.assetConcurrency)
        do {try Task.checkCancellation();guard !stopping else {throw CancellationError()};let value=try await body();await scheduler.release(bulk:true,group:deviceID);return value} catch {await scheduler.release(bulk:true,group:deviceID);throw error}
    }
    private func string(_ p: [String: CompanionJSON], _ key: String) throws -> String { try selfString(p, key) }
    private func integer(_ p: [String: CompanionJSON], _ key: String) throws -> Int64 { try selfInteger(p, key) }
    private func uuid(_ p: [String: CompanionJSON], _ key: String) throws -> String { let value = try string(p, key); guard let id = UUID(uuidString: value) else { throw CompanionBoundaryError("invalid_id", "Invalid companion identifier.") }; return id.uuidString.lowercased() }
    private func json<T: Encodable>(_ value: T) throws -> CompanionJSON { try Self.value(value) }
    private static func value<T: Encodable>(_ value: T) throws -> CompanionJSON { let e = JSONEncoder(); e.keyEncodingStrategy = .convertToSnakeCase; return try JSONDecoder().decode(CompanionJSON.self, from: e.encode(value)) }
    private static func object<T: Encodable>(_ value: T) throws -> [String: CompanionJSON] { try Self.value(value).object ?? [:] }
}
private func selfString(_ p: [String: CompanionJSON], _ key: String) throws -> String { guard let value = p[key]?.string, value.utf8.count <= 131_072 else { throw CompanionBoundaryError("invalid_request", "Missing or oversized companion field: \(key).") }; return value }
private func selfInteger(_ p: [String: CompanionJSON], _ key: String) throws -> Int64 { guard let value = p[key]?.number, value.isFinite, value.rounded() == value, value >= 0, value <= Double(Int64.max - 1024) else { throw CompanionBoundaryError("invalid_request", "Invalid companion numeric field: \(key).") }; return Int64(value) }
