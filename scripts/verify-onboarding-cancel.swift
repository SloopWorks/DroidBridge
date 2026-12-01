import AppKit
import DroidAllyCore

@main struct VerifyOnboardingCancel {
    @MainActor static func main() async {
        do { try await verify() }
        catch { fputs("FAIL: \(error.localizedDescription)\n", stderr); exit(1) }
    }

    @MainActor static func verify() async throws {
        guard let scope = CompanionQAScope.current,
              let marker = ProcessInfo.processInfo.environment["DROIDALLY_QA_MARKER"] else {
            throw BridgeError.message("Expected a private fixture scope and synthetic probe marker.")
        }
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        guard application.activationPolicy() == .prohibited else {
            throw BridgeError.message("Fixture requires prohibited foreground activation.")
        }
        try await DroidAllyPreferences.updateOffMain { $0.bulkWrapperOnboardingEnabled = true }
        let launcher = LauncherController()
        await launcher.preferenceReadTask?.value
        let device = AndroidDevice(serial: scope.serial, model: "Synthetic readiness")
        launcher.devices = [device]
        launcher.devicePicker.removeAllItems()
        launcher.devicePicker.addItem(withTitle: device.model)
        launcher.devicePicker.selectItem(at: 0)
        launcher.applications = [AndroidApplication(packageName: "dev.example.test", name: "Never admitted")]
        launcher.appsDeviceSerial = device.serial
        launcher.readySerials.insert(device.serial)
        launcher.onboarding.recordMaintenanceMessage("Earlier onboarding detail")

        launcher.onboardDeviceApps()
        guard let task = launcher.onboardingAdmissionTask, launcher.onboardingCancel.isEnabled,
              !launcher.onboardingButton.isEnabled else {
            throw BridgeError.message("The action did not start the pre-admission readiness check.")
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: marker) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard FileManager.default.fileExists(atPath: marker) else {
            throw BridgeError.message("The synthetic boot probe did not start.")
        }
        launcher.cancelOnboarding()
        let cancellationInProgress = launcher.onboardingStatus.stringValue
        let cancelStillEnabled = launcher.onboardingCancel.isEnabled
        await task.value
        guard !launcher.onboarding.isRunning, launcher.onboarding.capturedSerial == nil,
              !FileManager.default.fileExists(atPath: scope.launchAgentDirectory.path),
              !FileManager.default.fileExists(atPath: scope.managedPaths.privateRoot.appendingPathComponent("onboarding-owner.json").path) else {
            throw BridgeError.message("The cancelled attempt admitted a cohort or installed an agent.")
        }
        let progress = launcher.onboarding.progress
        guard progress.cancelled, progress.total == 1, progress.completed == 0,
              progress.created == 0, progress.failed == 0,
              progress.message.contains("Choose Add All Device Apps to try again"),
              launcher.onboardingStatus.stringValue == progress.summary,
              launcher.onboardingStatus.toolTip == progress.summary,
              launcher.onboarding.failures.isEmpty else {
            throw BridgeError.message("Cancellation did not finish with the same retryable result in status and details: \(launcher.onboardingStatus.stringValue)")
        }
        guard cancellationInProgress == "Cancelling setup…", !cancelStillEnabled,
              !launcher.onboardingPending, launcher.onboardingAdmissionTask == nil,
              launcher.onboardingButton.isEnabled, !launcher.onboardingCancel.isEnabled else {
            throw BridgeError.message("The cancellation controls did not settle into a retryable state.")
        }
        guard NSApp.activationPolicy() == .prohibited, NSApp.windows.allSatisfy({ !$0.isVisible }) else {
            throw BridgeError.message("Fixture must leave the Mac foreground available.")
        }
        print("PASS pre-admission cancellation reaches a terminal result with a retry action and matching details.")
        print("PASS the synthetic probe admitted no cohort, installed no agent, and displayed no windows.")
    }
}
