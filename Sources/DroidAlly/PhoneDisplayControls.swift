import AppKit
import DroidAllyCore

/// One GUI task drains explicit requests and finite maintenance batches. Shared
/// preferences and the Core actuation mutex coordinate independent wrappers.
@MainActor final class PhoneDisplayControls {
    private let power: PhoneDisplayPower
    private var running = Set<String>()
    private var known: [String: AndroidDevice] = [:]
    private var pendingOn = Set<String>(), pendingOff = Set<String>()
    private var generations: [String: UUID] = [:]
    private var due: [String: Date] = [:], failures: [String: Int] = [:]
    private var unsupported: [AndroidDevice: PhoneDisplayUnsupported] = [:]
    private var work: Task<Void, Never>?
    private var needsDrain = false
    private var stopped = false
    var onMessage: ((String) -> Void)?
    init(toolchain: Toolchain) { power = PhoneDisplayPower(toolchain: toolchain) }
    func issue(for device: AndroidDevice) -> PhoneDisplayUnsupported? { unsupported[device] }

    func request(device: AndroidDevice, off: Bool, immediate: Bool = true) async throws -> DroidAllyPreferences {
        let serial = device.serial
        try AndroidDiscovery.validateSerial(serial)
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        let accepted = try await DroidAllyPreferences.updateOffMain { preferences in
            if off { preferences.screenOffDeviceSerials.insert(serial) }
            else { preferences.screenOffDeviceSerials.remove(serial) }
        }
        // A committed preference remains durable even if the app is closing.
        // Only a running owner may schedule another physical display action.
        guard !stopped else { return accepted }
        generations[serial] = UUID()
        if off {
            pendingOn.remove(serial)
            if immediate { pendingOff.insert(serial) }
        } else {
            pendingOff.remove(serial)
            pendingOn.insert(serial)
        }
        due.removeValue(forKey: serial)
        failures.removeValue(forKey: serial)
        drain()
        return accepted
    }

    func poll(runningDevices: [AndroidDevice], knownDevices: [AndroidDevice]) {
        guard !stopped else { return }
        running = Set(runningDevices.map(\.serial))
        let found = Dictionary(knownDevices.map { ($0.serial, $0) }, uniquingKeysWith: { first, _ in first })
        for serial in Set(known.keys).union(found.keys) where known[serial] != found[serial] {
            generations[serial] = UUID()
        }
        known = found
        let retained = Set(known.keys).union(running).union(pendingOn).union(pendingOff)
        generations = generations.filter { retained.contains($0.key) }
        unsupported = unsupported.filter { known[$0.key.serial] == $0.key }
        drain()
    }

    private func readyDevice(_ serial: String) -> AndroidDevice? {
        guard let device = known[serial], device.state == "device", unsupported[device] == nil,
              Date() >= (due[serial] ?? .distantPast) else { return nil }
        return device
    }

    private func drain() {
        guard !stopped else { return }
        if work != nil { needsDrain = true; return }
        let live = running.union(pendingOn).union(pendingOff)
        due = due.filter { live.contains($0.key) }
        failures = failures.filter { live.contains($0.key) }
        guard live.contains(where: { readyDevice($0) != nil }) else { return }
        work = Task { [self] in
            let processed = await drainBatch()
            let repeatDrain = processed || needsDrain
            needsDrain = false
            work = nil
            if !Task.isCancelled && repeatDrain { drain() }
        }
    }

    private func drainBatch() async -> Bool {
        let observed = generations
        guard let preferences = try? await DroidAllyPreferences.loadOffMain(), !stopped, !Task.isCancelled else { return false }
        let screenOff = preferences.screenOffDeviceSerials
        // A read that overlapped a newly accepted request cannot prune it.
        pendingOn.subtract(pendingOn.filter { screenOff.contains($0) && generations[$0] == observed[$0] })
        pendingOff.subtract(pendingOff.filter { !screenOff.contains($0) && generations[$0] == observed[$0] })
        let off = running.intersection(screenOff).union(pendingOff)
        let onKeys = Array(pendingOn).sorted()
        let offKeys = off.subtracting(pendingOn).sorted()
        var attempted = 0
        for (serial, requestedOff) in onKeys.map({ ($0, false) }) + offKeys.map({ ($0, true) }) {
            guard !stopped, !Task.isCancelled, attempted < 2 else { break }
            guard let device = readyDevice(serial), generations[serial] == observed[serial] else { continue }
            attempted += 1
            await perform(device: device, off: requestedOff, generation: observed[serial])
        }
        return attempted > 0
    }

    private func isCurrent(_ device: AndroidDevice, generation: UUID?) -> Bool {
        !stopped && !Task.isCancelled && known[device.serial] == device && generations[device.serial] == generation
    }

    private func perform(device: AndroidDevice, off: Bool, generation: UUID?) async {
        let serial = device.serial
        let explicit = off ? pendingOff.contains(serial) : pendingOn.contains(serial)
        do {
            // Core re-reads the current preference under the device mutex.
            let result = try await (off ? power.setScreenOffIfRequested(device: device) : power.turnScreenOn(device: device))
            guard isCurrent(device, generation: generation) else { return }
            if case .intentNoLongerRequested = result { return }
            if off { pendingOff.remove(serial) } else { pendingOn.remove(serial) }
            failures.removeValue(forKey: serial)
            due[serial] = Date().addingTimeInterval(10)
            if explicit {
                switch result {
                case .offVerified: onMessage?("\(device.model): phone screen OFF verified. Mac app sessions continue.")
                case .onVerified: onMessage?("\(device.model): phone screen ON verified.")
                case .intentNoLongerRequested: break
                }
            }
        } catch let issue as PhoneDisplayUnsupported {
            guard isCurrent(device, generation: generation) else { return }
            unsupported[device] = issue
            pendingOn.remove(serial)
            pendingOff.remove(serial)
            onMessage?("\(device.model): \(issue.localizedDescription)")
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent(device, generation: generation) else { return }
            let current = try? await DroidAllyPreferences.loadOffMain()
            guard isCurrent(device, generation: generation) else { return }
            // ON remains queued through transport and lock errors. A newer
            // durable OFF preference is observed on the next planning pass.
            if current?.screenOffDeviceSerials.contains(serial) == false { pendingOn.insert(serial) }
            let count = min(4, (failures[serial] ?? 0) + 1)
            failures[serial] = count
            due[serial] = Date().addingTimeInterval(min(60, 5 * pow(2, Double(count - 1))))
            onMessage?("\(device.model): phone screen request will retry. \(String(error.localizedDescription.prefix(350)))")
        }
    }

    func cancel() { stopped = true; work?.cancel() }
    func cancelAndWait() async { cancel(); if let work { await work.value } }
}

extension LauncherController {
    func liveDeviceControlBlocker(for device: AndroidDevice?) -> String? {
        guard !quitting else { return "DroidAlly is closing." }
        if let deviceDiscoveryIssue { return deviceDiscoveryIssue }
        guard let device else { return "Connect and select an Android device." }
        guard let discovered = devices.first(where: { $0.serial == device.serial }) else {
            return "Reconnect this device, then refresh devices."
        }
        if discovered.state == "unauthorized" {
            return "Unlock the phone and allow USB debugging, then refresh devices."
        }
        guard discovered.state == "device" else { return "Reconnect this device, then refresh devices." }
        guard readySerials.contains(device.serial) else { return "Wait for Android to finish starting, then refresh devices." }
        return nil
    }
    func pollPhoneDisplayControls() {
        guard !quitting else {return}
        let active=sessions.values.filter{$0.state == .running}.map{$0.descriptor.device}
        phoneDisplayControls.poll(runningDevices:active,knownDevices:devices)
        updatePhoneScreenPresentation()
    }

    func updatePhoneScreenPresentation() {
        guard let launcherUI else { return }
        let device = selectedDevice
        let blocker = phoneScreenControlBlocker(for: device)
        launcherUI.displayedScreenSerial = device?.serial
        phoneScreenPreference.state = device.map { sharedPreferences.screenOffDeviceSerials.contains($0.serial) } == true ? .on : .off
        for button in [phoneScreenPreference, launcherUI.screenOff, launcherUI.screenOn] {
            let help = blocker ?? (button === phoneScreenPreference
                ? "Closing an app window leaves the phone screen off. Use Turn Phone Screen On to restore it."
                : nil)
            button.isEnabled = blocker == nil
            button.toolTip = help
            button.setAccessibilityHelp(help)
        }
        launcherUI.screenAvailability.stringValue = blocker ?? preferenceSaveIssue ?? "Phone screen controls require Android 15 or later."
    }

    func phoneScreenControlBlocker(for device: AndroidDevice?) -> String? {
        if let blocker = liveDeviceControlBlocker(for: device) { return blocker }
        guard let device else { return nil }
        if let api = knownAndroidAPI(for: device), api < PhoneDisplayPower.minimumAPI {
            return PhoneDisplayUnsupported.androidVersion.localizedDescription
        }
        return sharedPreferenceBlocker ?? phoneDisplayControls.issue(for: device)?.localizedDescription
    }

    @objc func phoneScreenPreferenceChanged(_ sender: NSButton) {
        let off = sender.state == .on
        requestPhoneScreen(off: off, immediate: !off, presentedSerial: launcherUI?.displayedScreenSerial, device: selectedDevice)
    }

    @objc func changePhoneScreen(_ sender: NSButton) {
        guard let launcherUI else { return }
        requestPhoneScreen(off: sender === launcherUI.screenOff, presentedSerial: launcherUI.displayedScreenSerial, device: selectedDevice)
    }

    func requestPhoneScreen(off: Bool, immediate: Bool = true, presentedSerial: String?, device: AndroidDevice?) {
        if let blocker = phoneScreenControlBlocker(for: device) {
            status.stringValue = blocker
            updatePhoneScreenPresentation()
            return
        }
        guard let device, presentedSerial == device.serial else {
            status.stringValue = "The selected device changed. Choose the phone screen action again."
            return
        }
        saveSharedPreference(message: "Saving phone screen settings…", failure: "Couldn’t save the phone screen setting.") { [phoneDisplayControls] in
            try await phoneDisplayControls.request(device: device, off: off, immediate: immediate)
        }
    }
}
