import AppKit
import DroidAllyCore

/// One GUI task drains explicit requests and finite maintenance batches. Shared
/// preferences and the Core actuation mutex coordinate independent wrappers.
@MainActor final class PhoneDisplayControls {
    private struct Request {let device:AndroidDevice;let token=UUID()}
    private let power:PhoneDisplayPower
    private var running:[String:AndroidDevice]=[:],known:[String:AndroidDevice]=[:]
    private var pendingOn:[String:Request]=[:],pendingOff:[String:Request]=[:]
    private var due:[String:Date]=[:],failures:[String:Int]=[:]
    private var unsupported: [AndroidDevice: PhoneDisplayUnsupported] = [:]
    private var work:Task<Void,Never>?
    private var stopped=false
    var onMessage:((String)->Void)?
    init(toolchain:Toolchain) {power=PhoneDisplayPower(toolchain:toolchain)}
    func issue(for device: AndroidDevice) -> PhoneDisplayUnsupported? { unsupported[device] }
    func request(device:AndroidDevice,off:Bool,immediate:Bool=true) throws {
        try AndroidDiscovery.validateSerial(device.serial)
        try DroidAllyPreferences.update {prefs in
            if off {prefs.screenOffDeviceSerials.insert(device.serial)} else {prefs.screenOffDeviceSerials.remove(device.serial)}
        }
        if off {
            pendingOn.removeValue(forKey:device.serial)
            if immediate {pendingOff[device.serial]=Request(device:device)}
        } else {pendingOff.removeValue(forKey:device.serial);pendingOn[device.serial]=Request(device:device)}
        due[device.serial] = .distantPast;failures.removeValue(forKey:device.serial)
        drain()
    }
    func poll(runningDevices:[AndroidDevice],knownDevices:[AndroidDevice]) {
        running=Dictionary(runningDevices.map{($0.serial,$0)},uniquingKeysWith:{first,_ in first})
        known=Dictionary(knownDevices.map{($0.serial,$0)},uniquingKeysWith:{first,_ in first})
        unsupported = unsupported.filter { known[$0.key.serial] == $0.key }
        drain()
    }
    private func drain() {
        guard !stopped,work==nil,let prefs=try? DroidAllyPreferences.load() else {return}
        for serial in Array(pendingOn.keys) where prefs.screenOffDeviceSerials.contains(serial) {pendingOn.removeValue(forKey:serial)}
        for serial in Array(pendingOff.keys) where !prefs.screenOffDeviceSerials.contains(serial) {pendingOff.removeValue(forKey:serial)}
        let live=Set(running.keys).union(pendingOn.keys).union(pendingOff.keys)
        due=due.filter{live.contains($0.key)};failures=failures.filter{live.contains($0.key)}
        let off = Set(running.keys.filter { prefs.screenOffDeviceSerials.contains($0) }).union(pendingOff.keys)
        let ready = Set(known.values.lazy.filter { $0.state == "device" && self.unsupported[$0] == nil }.map(\.serial))
        let onKeys=pendingOn.keys.filter{ready.contains($0) && Date()>=(due[$0] ?? .distantPast)}.sorted()
        let offKeys=off.filter{ready.contains($0) && Date()>=(due[$0] ?? .distantPast) && pendingOn[$0]==nil}.sorted()
        let requests=(onKeys.map{($0,false)}+offKeys.map{($0,true)}).prefix(2)
        guard !requests.isEmpty else {return}
        let batch=Array(requests)
        work=Task { [self] in
            defer {work=nil;if !stopped {drain()}}
            for (serial,offRequested) in batch {
                guard !stopped,!Task.isCancelled else {break}
                guard let current=try? DroidAllyPreferences.load(),current.screenOffDeviceSerials.contains(serial)==offRequested else {continue}
                let request=offRequested ? pendingOff[serial] : pendingOn[serial]
                guard let device=known[serial], device.state == "device", unsupported[device] == nil else {continue}
                do {
                    let result=try await (offRequested ? power.setScreenOffIfRequested(device:device) : power.turnScreenOn(device:device))
                    if offRequested {
                        if pendingOff[serial]?.token==request?.token {pendingOff.removeValue(forKey:serial)}
                    } else if pendingOn[serial]?.token==request?.token {pendingOn.removeValue(forKey:serial)}
                    failures.removeValue(forKey:serial);due[serial]=Date().addingTimeInterval(10)
                    if request != nil {
                        switch result {
                        case .offVerified:onMessage?("\(device.model): phone screen OFF verified. Mac app sessions continue.")
                        case .onVerified:onMessage?("\(device.model): phone screen ON verified.")
                        case .intentNoLongerRequested:break
                        }
                    }
                } catch let issue as PhoneDisplayUnsupported {
                    guard !stopped, known[serial] == device else { continue }
                    unsupported[device] = issue
                    if pendingOn[serial]?.device == device { pendingOn.removeValue(forKey: serial) }
                    if pendingOff[serial]?.device == device { pendingOff.removeValue(forKey: serial) }
                    onMessage?("\(device.model): \(issue.localizedDescription)")
                } catch is CancellationError {break}
                  catch {
                    guard !stopped, known[serial] == device else { continue }
                    // An ON action remains queued across transport/lock errors.
                    // A newer OFF preference supersedes it in drain().
                    if (try? DroidAllyPreferences.load().screenOffDeviceSerials.contains(serial))==false {
                        if pendingOn[serial]==nil {pendingOn[serial]=Request(device:device)}
                    }
                    let count=min(4,(failures[serial] ?? 0)+1);failures[serial]=count
                    due[serial]=Date().addingTimeInterval(min(60,5*pow(2,Double(count-1))))
                    if !stopped {onMessage?("\(device.model): phone screen request will retry. \(String(error.localizedDescription.prefix(350)))")}
                }
            }
        }
    }
    func cancel() {stopped=true;work?.cancel()}
    func cancelAndWait() async {cancel();if let work {await work.value}}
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
        if launcherUI != nil, selectedDevice != nil, let preferences = try? DroidAllyPreferences.load() {
            sharedPreferences.screenOffDeviceSerials = preferences.screenOffDeviceSerials
        }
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
        launcherUI.screenAvailability.stringValue = blocker ?? "Phone screen controls require Android 15 or later."
    }

    func phoneScreenControlBlocker(for device: AndroidDevice?) -> String? {
        if let blocker = liveDeviceControlBlocker(for: device) { return blocker }
        guard let device else { return nil }
        if let api = knownAndroidAPI(for: device), api < PhoneDisplayPower.minimumAPI {
            return PhoneDisplayUnsupported.androidVersion.localizedDescription
        }
        return phoneDisplayControls.issue(for: device)?.localizedDescription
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
        do { try phoneDisplayControls.request(device: device, off: off, immediate: immediate) }
        catch { status.stringValue = "Could not save the phone screen setting. \(error.localizedDescription)" }
        pollPhoneDisplayControls()
    }
}
