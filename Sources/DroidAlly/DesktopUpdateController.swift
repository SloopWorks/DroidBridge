import AppKit
import DroidAllyCore

@MainActor
final class DesktopUpdateController {
    private let usesBetaFeed: Bool
    private let defaults: UserDefaults
    private static let enabledKey = "DesktopBetaAutomaticUpdateChecks"
    private static let lastAttemptKey = "DesktopBetaLastUpdateCheckAttempt"
    private var timer: Timer?
    private var checkTask: Task<Void, Never>?
    private var presentsResult = false
    private weak var presentationWindow: NSWindow?
    private var discoveredUpdate = false
    private var stopped = false

    init(usesBetaFeed: Bool = false, defaults: UserDefaults = .standard) {
        self.usesBetaFeed = usesBetaFeed
        self.defaults = defaults
    }

    var isChecking: Bool { presentsResult }
    var checkMenuTitle: String {
        if isChecking { return "Checking for Updates…" }
        return discoveredUpdate ? "Update Available…" : "Check for Updates…"
    }

    var canAutomaticallyCheck: Bool {
        usesBetaFeed && CompanionQAScope.current == nil && installedRelease != nil
    }

    var automaticallyChecks: Bool { canAutomaticallyCheck && defaults.bool(forKey: Self.enabledKey) }

    func toggleAutomaticChecks() {
        setAutomaticallyChecks(!automaticallyChecks)
    }

    func setAutomaticallyChecks(_ enabled: Bool) {
        guard canAutomaticallyCheck else { return }
        defaults.set(enabled, forKey: Self.enabledKey)
        if enabled {
            startAutomaticChecks()
        } else {
            stopTimer()
            discoveredUpdate = false
        }
    }

    func startAutomaticChecks() {
        guard !stopped, automaticallyChecks, timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3_600, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkAutomaticallyIfDue() }
        }
        timer?.tolerance = 60
        checkAutomaticallyIfDue()
    }

    func checkAutomaticallyIfDue() {
        guard !stopped, automaticallyChecks, checkTask == nil, let installedRelease,
              DesktopUpdateCheck.shouldAutomaticallyCheck(
                lastAttempt: defaults.object(forKey: Self.lastAttemptKey) as? Date, now: Date()
              ) else { return }
        beginCheck(installedRelease, priority: .utility)
    }

    private var installedRelease: (version: String, build: String)? {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return nil }
        return (version, build)
    }

    func check(presentingOn window: NSWindow?) {
        guard !presentsResult else { return }
        guard let installedRelease else {
            let alert = NSAlert()
            alert.messageText = "This copy has no release version"
            alert.informativeText = "Open Official Releases to find a packaged version of DroidAlly."
            alert.addButton(withTitle: "OK")
            if let window, window.isVisible, window.attachedSheet == nil {
                alert.beginSheetModal(for: window)
            } else {
                alert.runModal()
            }
            return
        }
        presentsResult = true
        presentationWindow = window
        if checkTask == nil { beginCheck(installedRelease, priority: .userInitiated) }
    }

    private func beginCheck(_ installed: (version: String, build: String), priority: TaskPriority) {
        let operatingSystem = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "other"
        #endif
        let isBeta = usesBetaFeed
        if isBeta { defaults.set(Date(), forKey: Self.lastAttemptKey) }
        let work = Task.detached(priority: priority) {
            let release: CompanionReleaseMetadata
            if isBeta { release = try await CompanionReleaseMetadata.fetchBeta() }
            else { release = try await CompanionReleaseMetadata.fetch() }
            return try DesktopUpdateCheck.evaluate(
                release, installedVersion: installed.version, installedBuild: installed.build,
                architecture: architecture, operatingSystem: operatingSystem
            )
        }
        checkTask = Task { [weak self] in
            defer {
                self?.checkTask = nil
                self?.presentsResult = false
                self?.presentationWindow = nil
            }
            do {
                let status = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                try Task.checkCancellation()
                guard let self else { return }
                if presentsResult || automaticallyChecks {
                    if case .available = status { discoveredUpdate = true }
                    else { discoveredUpdate = false }
                }
                if presentsResult { await show(status, on: presentationWindow) }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self else { return }
                discoveredUpdate = false
                if presentsResult { await showFailure(on: presentationWindow) }
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    func cancel() {
        stopped = true
        stopTimer()
        checkTask?.cancel()
    }

    private func show(_ status: DesktopUpdateStatus, on window: NSWindow?) async {
        let alert = NSAlert()
        var installerURL: URL?
        switch status {
        case .current:
            alert.messageText = "DroidAlly is up to date"
            alert.informativeText = "No newer official installer is available."
        case .ineligible(let reason):
            alert.messageText = "The current installer can’t update this copy"
            switch reason {
            case .architecture:
                alert.informativeText = "This release requires an Apple silicon Mac."
            case .operatingSystem(let minimum):
                alert.informativeText = "This release requires macOS \(minimum) or later."
            case .unapprovedInstaller:
                alert.informativeText = "The official release feed has no notarized installer available."
            case .buildOrder:
                alert.informativeText = "The published installer does not have a newer build number."
            }
        case .available(let release):
            guard let url = URL(string: release.downloadURL), let build = release.build else {
                await showFailure(on: window)
                return
            }
            installerURL = url
            alert.messageText = "DroidAlly \(release.version) is available"
            alert.informativeText = "Download the official installer for build \(build). Quit DroidAlly and its Android app launchers before replacing the app in Applications."
        }

        if let installerURL {
            alert.addButton(withTitle: "Download Installer…")
            alert.addButton(withTitle: "Later")
            let response = await present(alert, on: window)
            guard !Task.isCancelled, response == .alertFirstButtonReturn else { return }
            if !NSWorkspace.shared.open(installerURL) {
                let failure = NSAlert()
                failure.messageText = "Couldn’t open the official installer"
                failure.informativeText = "Copy this address into your browser.\n\n\(installerURL.absoluteString)"
                failure.addButton(withTitle: "OK")
                _ = await present(failure, on: window)
            }
        } else {
            alert.addButton(withTitle: "OK")
            _ = await present(alert, on: window)
        }
    }

    private func showFailure(on window: NSWindow?) async {
        let alert = NSAlert()
        alert.messageText = "Couldn’t check for updates"
        alert.informativeText = "Check your internet connection and try again, or view the official release page."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Open Official Releases…")
        let response = await present(alert, on: window)
        guard !Task.isCancelled, response == .alertSecondButtonReturn else { return }
        NSWorkspace.shared.open(CompanionReleaseMetadata.releasesPageURL)
    }

    private func present(_ alert: NSAlert, on window: NSWindow?) async -> NSApplication.ModalResponse {
        guard let window, window.isVisible, window.attachedSheet == nil else { return alert.runModal() }
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
        }
    }
}
