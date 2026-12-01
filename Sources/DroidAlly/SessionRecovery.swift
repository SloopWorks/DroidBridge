import AppKit
import DroidAllyCore
import DroidAllyStreaming

struct AutomaticRecoveryTask {
    let serial: String
    let phoneID: String?
    let task: Task<Void, Never>
}

@MainActor extension LauncherController {
    func enqueueRecovery(_ session: BridgeSession, reason: SessionRecoveryReason) {
        let id = session.descriptor.id
        guard !quitting, sessions[id] === session else { return }
        var retry = reconnectRetries[id] ?? ReconnectRetry()
        retry.interrupted(at: Date())
        reconnectRetries[id] = retry
        sessionStates[id] = "disconnected"
        if reason == .deviceSleeping { recoveryWaitingForWake.insert(id) }
        session.recordClientEvent("recovery_enqueued", details: ["reason": reason.rawValue, "attempts": String(retry.failures)])
        presentRecovery(session)
    }

    func presentRecovery(_ session: BridgeSession) {
        let id = session.descriptor.id
        guard !quitting, sessions[id] === session, !sessionRetryInProgress(id), let retry = reconnectRetries[id] else { return }
        let message: String
        if let retryError = sessionRetryErrors[id] {
            message = retryError
        } else if reconnect.state != .on {
            message = "Connection interrupted.\nAutomatic recovery is off. Choose Retry."
        } else if retry.failures >= ReconnectRetry.maximumAttempts {
            message = "Recovery paused after three attempts.\nCheck the connection, wake and unlock the phone, then Retry."
        } else if recoveryWaitingForWake.contains(id) {
            message = "Phone is asleep.\nWake and unlock it. This app will reconnect automatically."
        } else {
            message = "Connection interrupted.\nWaiting to reconnect automatically…"
        }
        hosts[id]?.video.statusMessage = message
        hosts[id]?.video.canRetry = canRetrySession(session)
        status.stringValue = "\(session.descriptor.application.name): \(message.replacingOccurrences(of: "\n", with: " "))"
    }

    func updateRecoveryReadiness(_ ready: Set<String>) {
        recoveryReadySerials = ready
        for (id, job) in automaticRecoveryTasks where sessions[id] != nil {
            // Once launch has replaced this predecessor, the successor owns
            // its own lifecycle and discovery handles any actual disconnect.
            if !ready.contains(job.serial) || reconnect.state != .on { job.task.cancel() }
        }
    }

    func automaticRecoveryPhoneID(for serial: String) -> String? {
        companion.device(for: serial)?.id
    }

    func cancelAutomaticRecovery(_ id: UUID, reason: String? = nil) {
        if reason != "reconnect_replacement" { automaticRecoveryTasks[id]?.task.cancel() }
    }

    /// A refresh can admit two replacements on separate phones and then
    /// continue. Each phone still uses its existing startup and alias leases.
    func recoverInterruptedSessions(ready: Set<String>) {
        updateRecoveryReadiness(ready)
        for session in Array(sessions.values) {
            let id = session.descriptor.id
            guard sessionStates[id] == "disconnected" else { continue }
            presentRecovery(session)
            guard automaticRecoveryTasks.count < 2, automaticRecoveryTasks[id] == nil,
                  recoveryIsCurrent(session), reconnectRetries[id]?.admits(intentPresent: true, ready: true, enabled: true, now: Date()) == true else { continue }
            let serial = session.descriptor.device.serial
            let phoneID = automaticRecoveryPhoneID(for: serial)
            guard !automaticRecoveryTasks.values.contains(where: {
                $0.serial == serial || (phoneID != nil && $0.phoneID == phoneID)
            }) else { continue }
            let task = Task { [weak self] in
                guard let self else { return }
                defer {
                    self.automaticRecoveryTasks.removeValue(forKey: id)
                    if !self.quitting { self.updateSessions() }
                }
                await self.recoverInterruptedSession(session)
            }
            automaticRecoveryTasks[id] = .init(serial: serial, phoneID: phoneID, task: task)
        }
    }

    private func recoveryIsCurrent(_ session: BridgeSession) -> Bool {
        let descriptor = session.descriptor
        return !quitting && !Task.isCancelled && reconnect.state == .on &&
            sessions[descriptor.id] === session && sessionStates[descriptor.id] == "disconnected" &&
            !sessionRetryInProgress(descriptor.id) && recoveryReadySerials.contains(descriptor.device.serial)
    }

    private func recoverInterruptedSession(_ session: BridgeSession) async {
        guard recoveryIsCurrent(session) else { return }
        await session.stopAndWait()
        guard recoveryIsCurrent(session) else { return }
        let descriptor = session.descriptor
        let id = descriptor.id
        let readiness = await DeviceVideoReadiness.probe(device: descriptor.device, toolchain: toolchain)
        guard recoveryIsCurrent(session) else { return }
        if readiness == .sleeping {
            if recoveryWaitingForWake.insert(id).inserted {
                session.recordClientEvent("recovery_waiting_for_wake", details: [:])
            }
            presentRecovery(session)
            return
        }
        recoveryWaitingForWake.remove(id)
        guard var retry = reconnectRetries[id], retry.admits(intentPresent: true, ready: true, enabled: true, now: Date()) else { return }
        retry.attempted(at: Date())
        reconnectRetries[id] = retry
        session.recordClientEvent("recovery_attempt", details: ["attempt": String(retry.failures)])
        _ = await launch(device: descriptor.device, app: descriptor.application, configuration: descriptor.configuration,
                         readinessChecked: true, replacing: id, replacementReason: "reconnect_replacement", recoveryBudget: retry,
                         admissionCheck: { [weak self] in
            guard self?.recoveryIsCurrent(session) == true else { throw CancellationError() }
        })
    }
}
