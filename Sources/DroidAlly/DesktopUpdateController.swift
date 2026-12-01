import AppKit
import DroidAllyCore

@MainActor
final class DesktopUpdateController {
    private var checkTask: Task<Void, Never>?
    var isChecking: Bool { checkTask != nil }

    func check(presentingOn window: NSWindow?) {
        guard checkTask == nil else { return }
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        else {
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

        let operatingSystem = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "other"
        #endif
        let work = Task.detached(priority: .userInitiated) {
            let release = try await CompanionReleaseMetadata.fetch()
            return try DesktopUpdateCheck.evaluate(
                release, installedVersion: version, installedBuild: build,
                architecture: architecture, operatingSystem: operatingSystem
            )
        }
        checkTask = Task { [weak self, weak window] in
            defer { self?.checkTask = nil }
            do {
                let status = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                try Task.checkCancellation()
                await self?.show(status, on: window)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                await self?.showFailure(on: window)
            }
        }
    }

    func cancel() {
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
