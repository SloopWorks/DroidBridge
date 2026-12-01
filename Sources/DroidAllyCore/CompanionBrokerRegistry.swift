import Foundation
import Darwin

public struct CompanionBrokerOwner: Codable, Hashable, Sendable {
    public let pid: Int32
    public let start: UInt64
    public init(pid: Int32, start: UInt64) { self.pid = pid; self.start = start }
    public static func live(_ pid: Int32) -> Self? {
        var info = proc_bsdinfo()
        let count = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        guard count == MemoryLayout<proc_bsdinfo>.size, info.pbi_uid == geteuid() else { return nil }
        return .init(pid: pid, start: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec)
    }
    public var isAlive: Bool { Self.live(pid) == self }
}
public struct CompanionBrokerSession: Codable, Sendable {
    public let sessionID: String
    public let deviceID: String
    public let serial: String
    public let package: String
    public let label: String
    public let backend: String
    public let phase: String
    public let owner: CompanionBrokerOwner
    public let generation: Int64
}
public struct CompanionBrokerHost: Codable, Sendable {
    public let owner: CompanionBrokerOwner
    public let generation: Int64
    public let role: String
    public let deviceID: String
    public let serial: String
    public var updated: Date
    /// Absent in older persisted/running owners. Those owners may publish
    /// dashboard facts, but cannot receive commands with new admission rules.
    public var commandProtocol: Int? = nil
    /// Older protocol-2 owners accept ordinary Stops while their phone is online.
    var supportsLocalSessionStop: Bool? = nil
}
public struct CompanionBrokerCommand: Codable, Sendable {
    public let id: String
    public let deviceID: String
    public let kind: String
    public private(set) var payload: [String: CompanionJSON]
    /// An undeliverable command keeps its replay identity without keeping its body.
    private(set) var rejectedPayloadHash: String? = nil
    public let owner: CompanionBrokerOwner
    public let generation: Int64
    public let expires: Date
    public var continuousDeadline: CompanionCommandDeadline? = nil
    public var admitted: Bool? = nil
    public var admittedAtMS: Double? = nil
    public var intentCommitted: Bool? = nil
    public var receiptDelivered: Bool? = nil
    public private(set) var phoneReceiptSuppressed: Bool? = nil
    private(set) var localStopTrustID: String? = nil
    public var status: String
    public var result: [String: CompanionJSON]

    fileprivate func matchesPayload(_ candidate: [String: CompanionJSON]) throws -> Bool {
        if let rejectedPayloadHash { return try Self.payloadHash(candidate) == rejectedPayloadHash }
        return payload == candidate
    }
    fileprivate mutating func rejectAsOversized() throws {
        rejectedPayloadHash = try Self.payloadHash(payload)
        payload = [:]
        status = "rejected"
        result = [
            "code": .string("command_payload_too_large"),
            "message": .string("This action is too large to send to the Mac. Shorten the content or send it as a file.")
        ]
    }
    fileprivate mutating func bindLocalStop(trustID: String) {
        localStopTrustID = trustID
        phoneReceiptSuppressed = true
    }
    private static func payloadHash(_ value: [String: CompanionJSON]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return CompanionClient.sha256(try encoder.encode(value))
    }
}
/// Pure fenced registry; the broker supplies authenticated IPC identities, never caller-reported PIDs.
public struct CompanionBrokerRegistry: Codable, Sendable {
    private struct HostScope: Hashable {
        let owner: CompanionBrokerOwner
        let generation: Int64
        let deviceID: String
    }
    public private(set) var hosts: [CompanionBrokerHost] = []
    public private(set) var sessions: [CompanionBrokerSession] = []
    public private(set) var commands: [CompanionBrokerCommand] = []
    public init() {}
    public mutating func revoke(deviceID: String) {
        hosts.removeAll { $0.deviceID == deviceID }; sessions.removeAll { $0.deviceID == deviceID }
        for i in commands.indices where commands[i].deviceID == deviceID {
            commands[i].retirePhoneReceipt()
            if commands[i].status == "accepted" {
                commands[i].status = commands[i].admitted == true || commands[i].intentCommitted == true ? "unknown" : "rejected"
                commands[i].result = commands[i].localStopTrustID == nil ? ["code": .string("trust_revoked")] : Self.localStopTrustChanged
            }
        }
    }
    mutating func retireLocalStops(deviceID: String, retainingTrust trustID: String) {
        for index in commands.indices where commands[index].deviceID == deviceID && commands[index].status == "accepted" {
            guard let expected = commands[index].localStopTrustID, expected != trustID else { continue }
            commands[index].status = commands[index].admitted == true ? "unknown" : "rejected"
            commands[index].result = Self.localStopTrustChanged
        }
    }
    @discardableResult
    public mutating func prune(now: Date = Date(), live: (CompanionBrokerOwner) -> Bool = { $0.isAlive }, nowMS: Double = CompanionClock.nowMS(), bootID: String = CompanionClock.bootID) -> Bool {
        let hostCount = hosts.count, sessionCount = sessions.count, commandCount = commands.count
        var liveness: [CompanionBrokerOwner: Bool] = [:]
        hosts.removeAll { host in
            if let alive = liveness[host.owner] { return !alive }
            let alive = live(host.owner); liveness[host.owner] = alive
            return !alive
        }
        var liveHosts: [HostScope: CompanionBrokerHost] = [:]
        for host in hosts {
            let key = HostScope(owner: host.owner, generation: host.generation, deviceID: host.deviceID)
            if liveHosts[key] == nil { liveHosts[key] = host }
        }
        sessions.removeAll { liveHosts[HostScope(owner: $0.owner, generation: $0.generation, deviceID: $0.deviceID)] == nil }
        var expired = false
        for index in commands.indices where commands[index].status == "accepted" {
            let exactHost = liveHosts[HostScope(owner: commands[index].owner, generation: commands[index].generation, deviceID: commands[index].deviceID)]
            let ownerPresent = exactHost != nil
            let sameBoot = commands[index].continuousDeadline.map { UUID(uuidString: $0.bootID) == UUID(uuidString: bootID) && UUID(uuidString: bootID) != nil } ?? false
            if commands[index].continuousDeadline == nil || (exactHost != nil && exactHost?.commandProtocol != 2) {
                // An older executable may already have received this row and
                // cannot be forced to honor the new admission protocol.
                commands[index].status = "unknown"; commands[index].result = ["code": .string("legacy_owner_outcome_unknown")]
            } else if commands[index].admitted == true {
                if !ownerPresent || !sameBoot || commands[index].admittedAtMS.map({ !($0.isFinite && nowMS >= $0 && nowMS - $0 < 120_000) }) != false { commands[index].status = "unknown"; commands[index].result = ["code": .string("admitted_outcome_unknown")] }
            } else if commands[index].continuousDeadline?.isValid(nowMS: nowMS, bootID: bootID) != true || !ownerPresent {
                commands[index].status = commands[index].intentCommitted == true ? "applied" : "rejected"; commands[index].result = commands[index].intentCommitted == true ? Self.pendingIntentResult : ["code": .string("owner_expired")]
            }
            if commands[index].status != "accepted" { expired = true }
        }
        trimTerminalReceipts()
        return expired || hostCount != hosts.count || sessionCount != sessions.count || commandCount != commands.count
    }
    public mutating func publish(owner: CompanionBrokerOwner, generation: Int64, role: String, deviceID: String, serial: String, values: [[String: CompanionJSON]], now: Date = Date(), commandProtocol: Int = 2, supportsLocalSessionStop: Bool = false) throws {
        guard generation >= 1, [1, 2].contains(commandProtocol), ["launcher", "wrapper"].contains(role), values.count <= 32, UUID(uuidString: deviceID) != nil else { throw CompanionBoundaryError("invalid_registry", "Invalid companion session registration.") }
        try AndroidDiscovery.validateSerial(serial)
        let previous = hosts.first { $0.owner == owner && $0.deviceID == deviceID }
        if let previous, generation < previous.generation { throw CompanionBoundaryError("stale_owner", "Companion session owner generation has expired.") }
        guard hosts.contains(where: { $0.owner == owner && $0.deviceID == deviceID }) || hosts.count < 64 else { throw CompanionBoundaryError("registry_capacity", "Companion session registry is full.") }
        var parsed: [CompanionBrokerSession] = []
        for value in values {
            guard let id = value["session_id"]?.string, UUID(uuidString: id) != nil, let package = value["package"]?.string ?? value["package_name"]?.string,
                  let backend = value["backend"]?.string, ["native", "scrcpy"].contains(backend), let phase = value["phase"]?.string,
                  ["starting", "running", "stopping", "stopped", "failed", "reconnecting"].contains(phase), let label = value["label"]?.string, label.unicodeScalars.count <= 256 else { throw CompanionBoundaryError("invalid_session", "Invalid companion session metadata.") }
            try AndroidDiscovery.validatePackage(package)
            guard !parsed.contains(where: { $0.sessionID == id }), !sessions.contains(where: { $0.sessionID == id && $0.owner != owner }) else { throw CompanionBoundaryError("session_conflict", "A companion session belongs to another live process.") }
            parsed.append(.init(sessionID: id, deviceID: deviceID, serial: serial, package: package, label: label, backend: backend, phase: phase, owner: owner, generation: generation))
        }
        guard sessions.filter({ $0.owner != owner || $0.deviceID != deviceID }).count + parsed.count <= 128,
              sessions.filter({ $0.deviceID == deviceID && $0.owner != owner }).count + parsed.count <= 32 else { throw CompanionBoundaryError("registry_capacity", "Companion session registry is full.") }
        hosts.removeAll { $0.owner == owner && $0.deviceID == deviceID }
        sessions.removeAll { $0.owner == owner && $0.deviceID == deviceID }
        hosts.append(.init(owner: owner, generation: generation, role: role, deviceID: deviceID, serial: serial, updated: now, commandProtocol: commandProtocol,
                           supportsLocalSessionStop: commandProtocol == 2 && supportsLocalSessionStop ? true : nil)); sessions += parsed
        for i in commands.indices where commands[i].owner == owner && commands[i].deviceID == deviceID && commands[i].generation != generation && commands[i].status == "accepted" { commands[i].status = commands[i].admitted == true ? "unknown" : (commands[i].intentCommitted == true ? "applied" : "rejected"); commands[i].result = commands[i].intentCommitted == true && commands[i].admitted != true ? Self.pendingIntentResult : ["code": .string("stale_owner")] }
    }
    public mutating func enqueue(id: String, deviceID: String, kind: String, payload: [String: CompanionJSON], deadline: Date? = nil, continuousDeadline: CompanionCommandDeadline? = nil, now: Date = Date(), nowMS: Double = CompanionClock.nowMS(), bootID: String = CompanionClock.bootID) throws -> CompanionBrokerCommand {
        guard let commandID = UUID(uuidString: id) else { throw CompanionBoundaryError("invalid_command", "Invalid companion command identity.") }
        let id = commandID.uuidString.lowercased()
        if let previous = commands.first(where: { $0.id == id }) {
            guard previous.localStopTrustID == nil, previous.kind == kind, previous.deviceID == deviceID, try previous.matchesPayload(payload) else { throw CompanionBoundaryError("request_conflict", "A command identity was reused with different content.") }
            return previous
        }
        let budget: CompanionCommandDeadline
        if let continuousDeadline { budget = continuousDeadline }
        else {
            let duration = deadline.map { $0.timeIntervalSince(now) * 1000 } ?? 30_000
            guard duration > 0, duration <= 30_000 else { throw CompanionBoundaryError("command_expired", "Companion command expired.") }
            budget = try CompanionCommandDeadline(issuedMS: nowMS, expiresMS: nowMS + duration, bootID: bootID)
        }
        guard budget.isValid(nowMS: nowMS, bootID: bootID) else { throw CompanionBoundaryError("command_expired", "Companion command expired.") }
        let host: CompanionBrokerHost?
        if kind == "stop_session" {
            guard let sessionID = payload["session_id"]?.string, let session = sessions.first(where: { $0.deviceID == deviceID && $0.sessionID == sessionID }) else { throw CompanionBoundaryError("session_unavailable", "The requested Mac session is no longer available.") }
            host = hosts.first { $0.owner == session.owner && $0.generation == session.generation && $0.deviceID == deviceID && $0.commandProtocol == 2 }
        } else {
            host = hosts.filter { $0.deviceID == deviceID && $0.commandProtocol == 2 }.sorted { ($0.role == "launcher" ? 0 : 1, $0.owner.pid) < ($1.role == "launcher" ? 0 : 1, $1.owner.pid) }.first
            if ["open_app", "run_preset"].contains(kind), host?.role != "launcher" { throw CompanionBoundaryError(hosts.contains(where: { $0.deviceID == deviceID && $0.commandProtocol != 2 }) ? "owner_update_required" : "launcher_unavailable", "Open the updated DroidAlly launcher on the Mac to launch another app.") }
        }
        guard let host else { throw CompanionBoundaryError(hosts.contains(where: { $0.deviceID == deviceID && $0.commandProtocol != 2 }) ? "owner_update_required" : "owner_unavailable", "Open the updated DroidAlly app and update or recreate older wrappers before controlling their sessions.") }
        let command = CompanionBrokerCommand(id: id, deviceID: deviceID, kind: kind, payload: payload, owner: host.owner, generation: host.generation, expires: deadline ?? now.addingTimeInterval(budget.remainingMS(nowMS: nowMS, bootID: bootID) / 1000), continuousDeadline: budget, admitted: false, status: "accepted", result: [:])
        return try append(command, requestID: commandID)
    }

    func host(owner: CompanionBrokerOwner, generation: Int64, deviceID: String) -> CompanionBrokerHost? {
        hosts.first { $0.owner == owner && $0.generation == generation && $0.deviceID == deviceID }
    }

    func localStopSession(for command: CompanionBrokerCommand) -> CompanionBrokerSession? {
        guard command.kind == "stop_session", command.localStopTrustID != nil,
              let id = command.payload["session_id"]?.string else { return nil }
        return sessions.first {
            $0.deviceID == command.deviceID && $0.sessionID == id && $0.owner == command.owner && $0.generation == command.generation
        }
    }

    func isLocalStop(requestID: String) -> Bool {
        let id = requestID.lowercased()
        return commands.contains { $0.id == id && $0.localStopTrustID != nil }
    }

    mutating func enqueueLocalStop(requestID: UUID, deviceID: String, sessionID: UUID, expectedOwner: CompanionBrokerOwner,
                                   expectedGeneration: Int64, trustID: String, aliases: [String], phoneOnline: Bool,
                                   now: Date = Date(), nowMS: Double = CompanionClock.nowMS(), bootID: String = CompanionClock.bootID) throws -> CompanionBrokerCommand {
        let id = requestID.uuidString.lowercased()
        if let previous = commands.first(where: { $0.id == id }) {
            let previousID = previous.payload["session_id"]?.string.flatMap(UUID.init(uuidString:))
            guard previous.kind == "stop_session", previous.deviceID == deviceID, previous.owner == expectedOwner,
                  previous.generation == expectedGeneration, previous.localStopTrustID == trustID, previousID == sessionID else {
                throw CompanionBoundaryError("request_conflict", "A command identity was reused for a different Mac session or action.")
            }
            return previous
        }
        guard let session = sessions.first(where: {
            $0.deviceID == deviceID && UUID(uuidString: $0.sessionID) == sessionID &&
                $0.owner == expectedOwner && $0.generation == expectedGeneration
        }), aliases.contains(session.serial), let host = host(owner: session.owner, generation: session.generation, deviceID: deviceID) else {
            throw CompanionBoundaryError("session_unavailable", "This exact Mac session has changed or closed. Refresh Sessions.")
        }
        guard host.commandProtocol == 2, host.supportsLocalSessionStop == true || phoneOnline else {
            throw CompanionBoundaryError("owner_update_required", "Close the Android app window directly, or update its Mac app to use Stop here.")
        }
        let budget = try CompanionCommandDeadline(issuedMS: nowMS, expiresMS: nowMS + 29_999, bootID: bootID)
        var command = CompanionBrokerCommand(id: id, deviceID: deviceID, kind: "stop_session", payload: ["session_id": .string(session.sessionID)],
            owner: session.owner, generation: session.generation, expires: now.addingTimeInterval(29.999), continuousDeadline: budget,
            admitted: false, status: "accepted", result: [:])
        command.bindLocalStop(trustID: trustID)
        return try append(command, requestID: requestID)
    }

    private mutating func append(_ value: CompanionBrokerCommand, requestID: UUID) throws -> CompanionBrokerCommand {
        var command = value
        if try Self.pollValue(command).bytes > Self.pollBudget(requestID: requestID) {
            try command.rejectAsOversized()
        } else if commands.filter({ $0.status == "accepted" }).count >= 64 {
            throw CompanionBoundaryError("command_capacity", "Too many companion commands are pending.")
        }
        commands.append(command)
        if command.status == "rejected" { trimTerminalReceipts() }
        return command
    }
    @discardableResult
    public mutating func reject(id: String, deviceID: String, kind: String, payload: [String: CompanionJSON], code: String) throws -> CompanionBrokerCommand {
        guard let uuid = UUID(uuidString: id), let owner = CompanionBrokerOwner.live(getpid()) else { throw CompanionBoundaryError("invalid_command", "Invalid companion command identity.") }
        let id = uuid.uuidString.lowercased()
        if let previous = commands.first(where: { $0.id == id }) {
            guard previous.localStopTrustID == nil, previous.deviceID == deviceID, previous.kind == kind, try previous.matchesPayload(payload) else { throw CompanionBoundaryError("request_conflict", "A command identity was reused with different content.") }; return previous
        }
        let receipt = CompanionBrokerCommand(id: id, deviceID: deviceID, kind: kind, payload: payload, owner: owner, generation: 0, expires: Date(), status: "rejected", result: ["code": .string(code)])
        commands.append(receipt); trimTerminalReceipts(); return receipt
    }
    /// A committed selection intent remains applied even if its derived wrapper
    /// could not be materialized. A new explicit request may retry that work.
    public mutating func recordCommittedIntent(id: String, deviceID: String, kind: String, payload: [String: CompanionJSON], ambiguous: Bool = false) throws -> CompanionBrokerCommand {
        let initial = try reject(id: id, deviceID: deviceID, kind: kind, payload: payload, code: "materialization_pending")
        guard let index = commands.firstIndex(where: { $0.id == initial.id }) else { throw CompanionBoundaryError("receipt_missing", "The committed selection receipt is unavailable.") }
        if commands[index].status == "rejected", commands[index].result["code"]?.string == "materialization_pending" {
            commands[index].status = ambiguous ? "unknown" : "applied"; commands[index].admitted = true
            commands[index].intentCommitted = true
            commands[index].result = Self.pendingIntentResult
        }
        return commands[index]
    }
    /// Durable owner admission precedes effects. Retrying an admitted identity
    /// returns its canonical state; it never creates a second execution.
    public mutating func admit(id: String, owner: CompanionBrokerOwner, generation: Int64, nowMS: Double = CompanionClock.nowMS(), bootID: String = CompanionClock.bootID) throws -> CompanionBrokerCommand {
        guard let commandID = UUID(uuidString: id),
              let index = commands.firstIndex(where: { $0.id == commandID.uuidString.lowercased() }), commands[index].owner == owner,
              commands[index].generation == generation, hosts.contains(where: { $0.owner == owner && $0.generation == generation && $0.deviceID == commands[index].deviceID && $0.commandProtocol == 2 }) else { throw CompanionBoundaryError("stale_owner", "This command no longer belongs to a compatible calling process.") }
        if commands[index].status != "accepted" || commands[index].admitted == true { return commands[index] }
        guard commands[index].continuousDeadline?.isValid(nowMS: nowMS, bootID: bootID) == true else { throw CompanionBoundaryError("command_expired", "This command expired before owner admission.") }
        // A restored command may predate the enqueue size check.
        if try Self.pollValue(commands[index]).bytes > Self.pollBudget(requestID: commandID) {
            try commands[index].rejectAsOversized()
            return commands[index]
        }
        commands[index].admitted = true
        commands[index].admittedAtMS = nowMS
        return commands[index]
    }
    public func poll(owner: CompanionBrokerOwner, generation: Int64, now: Date = Date(), nowMS: Double = CompanionClock.nowMS(), bootID: String = CompanionClock.bootID) -> [CompanionBrokerCommand] {
        Array(commands.filter { command in command.owner == owner && command.generation == generation && command.status == "accepted" && command.admitted != true && command.continuousDeadline?.isValid(nowMS: nowMS, bootID: bootID) == true && hosts.contains(where: { $0.owner == owner && $0.generation == generation && $0.deviceID == command.deviceID && $0.commandProtocol == 2 }) }.prefix(16))
    }
    mutating func pollPage(owner: CompanionBrokerOwner, generation: Int64, requestID: UUID) throws -> (data: [String: CompanionJSON], rejectedOversized: Bool) {
        let budget = try Self.pollBudget(requestID: requestID)
        var remaining = budget
        var values: [CompanionJSON] = []
        var rejectedOversized = false
        for command in poll(owner: owner, generation: generation) {
            let row = try Self.pollValue(command)
            if row.bytes > budget {
                // Legacy persisted rows that can never fit must not block later
                // commands. Their terminal outcome follows normal receipt delivery.
                if let index = commands.firstIndex(where: { $0.id == command.id }) {
                    try commands[index].rejectAsOversized()
                    rejectedOversized = true
                }
                continue
            }
            // The empty reply already includes the array brackets. Each row
            // adds its encoded JSON and one comma after the first row.
            let cost = row.bytes + (values.isEmpty ? 0 : 1)
            guard cost <= remaining else { break }
            values.append(row.value)
            remaining -= cost
        }
        return (Self.pollData(values), rejectedOversized)
    }
    private static func pollData(_ values: [CompanionJSON]) -> [String: CompanionJSON] { ["commands": .array(values)] }
    private static func pollBudget(requestID: UUID) throws -> Int {
        let empty = CompanionBrokerReply(requestID: requestID, data: pollData([]))
        return CompanionBrokerIPC.maximumBytes - (try JSONEncoder().encode(empty).count)
    }
    private static func pollValue(_ command: CompanionBrokerCommand) throws -> (value: CompanionJSON, bytes: Int) {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        var value = try JSONDecoder().decode(CompanionJSON.self, from: encoder.encode(command))
        if command.localStopTrustID != nil, var fields = value.object {
            // The broker discloses the scope only with its one-time execution grant.
            fields.removeValue(forKey: "local_stop_trust_id")
            value = .object(fields)
        }
        // Measure the actual CompanionJSON encoding placed in the IPC reply,
        // including JSON escapes and any number representation changes.
        return (value, try JSONEncoder().encode(value).count)
    }
    public func supportsCommandProtocol(owner: CompanionBrokerOwner, generation: Int64) -> Bool { hosts.contains { $0.owner == owner && $0.generation == generation && $0.commandProtocol == 2 } }
    public mutating func acknowledge(id: String, owner: CompanionBrokerOwner, generation: Int64, status: String, result: [String: CompanionJSON], now: Date = Date(), nowMS: Double = CompanionClock.nowMS(), bootID: String = CompanionClock.bootID) throws -> CompanionBrokerCommand {
        let id = UUID(uuidString: id)?.uuidString.lowercased() ?? id
        guard ["applied", "rejected", "unknown"].contains(status), let i = commands.firstIndex(where: { $0.id == id }), commands[i].owner == owner, commands[i].generation == generation,
              hosts.contains(where: { $0.owner == owner && $0.generation == generation }),
              (commands[i].admitted == true && commands[i].continuousDeadline?.bootID == bootID) || (status == "rejected" && commands[i].continuousDeadline?.isValid(nowMS: nowMS, bootID: bootID) == true) else { throw CompanionBoundaryError("stale_owner", "This command no longer belongs to the calling process.") }
        if commands[i].status != "accepted" {
            guard (commands[i].status == status && commands[i].result == result) || (commands[i].intentCommitted == true && status == "rejected" && commands[i].status == "applied" && commands[i].result == Self.pendingIntentResult) else { throw CompanionBoundaryError("receipt_conflict", "A completed command cannot be changed.") }
        } else if commands[i].intentCommitted == true && status == "rejected" { commands[i].status = "applied"; commands[i].result = Self.pendingIntentResult }
        else { commands[i].status = status; commands[i].result = result }
        return commands[i]
    }
    public mutating func markIntentCommitted(id: String) {
        if let index = commands.firstIndex(where: { $0.id == id.lowercased() }) { commands[index].intentCommitted = true }
    }
    public mutating func markReceiptDelivered(id: String) {
        if let index = commands.firstIndex(where: { $0.id == id.lowercased() }) { commands[index].receiptDelivered = true }
    }
    private static let pendingIntentResult: [String: CompanionJSON] = ["intent_committed": .bool(true), "materialization_pending": .bool(true), "wrapper_created": .bool(false), "phase": .string("selection_saved_wrapper_pending"), "retryable": .bool(true)]
    static let localStopTrustChanged: [String: CompanionJSON] = ["code": .string("trust_changed"),
        "message": .string("The saved phone pairing changed. Refresh Sessions before trying Stop again.")]
    private mutating func trimTerminalReceipts() {
        while commands.count > 512, let index = commands.firstIndex(where: { $0.status != "accepted" }) { commands.remove(at: index) }
    }
}

private extension CompanionBrokerCommand {
    mutating func retirePhoneReceipt() { phoneReceiptSuppressed = true }
}
