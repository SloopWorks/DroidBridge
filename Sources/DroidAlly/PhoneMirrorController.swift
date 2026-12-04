import AppKit
import DroidAllyCore
import DroidAllyStreaming

/// Owns display 0 for the visible Phone Screen page. App-window sessions have
/// a separate lifetime, persistence and audio policy.
@MainActor
final class PhoneMirrorController {
    private static let preference = "desktop.mirrorPhoneScreen"

    private let toolchain: Toolchain
    private let view: PhoneMirrorView
    private var device: AndroidDevice?
    private var ready = false
    private var visible = false
    private var separateWindowOwnsScreen = false
    private var reconnect = true
    private var issue: PhoneMirrorState?
    private var recoverable = false
    private var retries = ReconnectRetry()
    private var session: BridgeSession?
    private var startTask: Task<Void, Never>?
    private var drainTask: Task<Void, Never>?
    private var wakeProbe: Task<Void, Never>?
    private var wakeProbeID: UUID?

    private(set) var enabled: Bool

    init(toolchain: Toolchain, view: PhoneMirrorView) {
        self.toolchain = toolchain
        self.view = view
        enabled = DesktopSettingsWindowController.defaults.object(forKey: Self.preference) as? Bool ?? true
        view.onEnabledChanged = { [weak self] enabled in self?.setEnabled(enabled) }
        view.onRetry = { [weak self] in self?.retry() }
        view.onNavigation = { [weak self] key in self?.navigate(key) }
    }

    func update(device: AndroidDevice?, ready: Bool, visible: Bool, separateWindowOwnsScreen: Bool, reconnect: Bool, poll: Bool = false) {
        let changedDevice = self.device?.serial != device?.serial || device?.state != "device"
        self.device = device
        self.ready = ready
        self.visible = visible
        self.separateWindowOwnsScreen = separateWindowOwnsScreen
        self.reconnect = reconnect
        if changedDevice {
            clearIssue()
            retire()
        }
        reconcile(poll: poll)
    }

    func suspend() {
        visible = false
        reconcile()
    }

    func stopAndWait() async {
        suspend()
        await waitForDrain()
    }

    func waitForDrain() async {
        await drainTask?.value
    }

    private func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
        DesktopSettingsWindowController.defaults.set(enabled, forKey: Self.preference)
        clearIssue()
        reconcile()
    }

    private func retry() {
        clearIssue()
        reconcile()
    }

    private func clearIssue() {
        cancelWakeProbe()
        issue = nil
        recoverable = false
        retries = ReconnectRetry()
    }

    private func reconcile(poll: Bool = false) {
        let state: PhoneMirrorState
        if !enabled { state = .off }
        else if device == nil { state = .noDevice }
        else if device?.state == "unauthorized" { state = .unauthorized }
        else if device?.state != "device" { state = .unavailable }
        else { state = .waitingForDevice }

        guard visible, enabled, let device, device.state == "device", ready else {
            cancelWakeProbe()
            retire()
            present(state)
            return
        }
        if separateWindowOwnsScreen {
            cancelWakeProbe()
            retire()
            present(.separateWindow)
            return
        }
        if let issue {
            present(issue)
            if poll, issue == .sleeping { probeWakefulness(device) }
            guard drainTask == nil, recoverable,
                  retries.admits(intentPresent: true, ready: ready, enabled: reconnect, now: Date()) else { return }
            retries.attempted(at: Date())
            self.issue = nil
        }
        if drainTask == nil, session == nil { start(device) }
        present(view.video.frameImage == nil ? .starting : .live)
    }

    private func present(_ state: PhoneMirrorState) {
        view.present(state, model: device?.model.replacingOccurrences(of: "_", with: " "), enabled: enabled)
    }

    private func start(_ device: AndroidDevice) {
        let app = AndroidApplication(packageName: "com.sloopworks.droidally.screen", name: "Phone Screen")
        let configuration = SessionConfiguration(backend: .native, mirrorDeviceScreen: true)
        let session = BridgeSession(descriptor: SessionDescriptor(device: device, application: app, configuration: configuration), toolchain: toolchain)
        self.session = session
        session.onFrame = { [weak self, weak session] image in
            guard let self, let session, self.session === session, session.state == .running else { return }
            let firstFrame = self.view.video.frameImage == nil
            self.view.video.frameImage = image
            if firstFrame {
                self.retries.running(at: Date())
                self.present(.live)
                session.recordClientEvent("inline_phone_screen_presented", details: [:])
            }
        }
        view.video.input = { [weak self, weak session] event in
            guard let self, let session, self.session === session else { return }
            session.sendInput(event)
        }
        view.video.bindImagePaste(to: session)
        session.onState = { [weak self, weak session] state, message in
            guard state == .failed, let self, let session, self.session === session else { return }
            self.handleFailure(message, reason: session.recoveryReason)
        }
        startTask = Task { [weak self, weak session] in
            guard let session, !Task.isCancelled else { return }
            do { try await session.start() }
            catch {
                // Validation can throw before BridgeSession enters .starting.
                guard let self, self.session === session else { return }
                self.handleFailure(error.localizedDescription, reason: session.recoveryReason)
            }
        }
    }

    private func handleFailure(_ message: String?, reason: SessionRecoveryReason?) {
        issue = reason == .deviceSleeping ? .sleeping : .failed(message ?? "The phone screen stopped streaming.")
        recoverable = reason == .transportInterrupted || reason == .processExited
        retries.interrupted(at: Date())
        retire()
        if let issue { present(issue) }
    }

    private func retire() {
        guard let session else { return }
        view.video.clearEmbeddedFrame()
        view.video.input = nil
        view.video.bindImagePaste(to: nil)
        self.session = nil
        session.onFrame = nil
        session.onState = nil
        let startTask = self.startTask
        self.startTask = nil
        startTask?.cancel()
        session.stop(reason: "inline_phone_screen_closed")
        drainTask = Task { [weak self] in
            await startTask?.value
            await session.stopAndWait()
            guard let self else { return }
            self.drainTask = nil
            self.reconcile()
        }
    }

    private func probeWakefulness(_ device: AndroidDevice) {
        guard wakeProbe == nil else { return }
        let id = UUID()
        wakeProbeID = id
        wakeProbe = Task { [weak self, toolchain] in
            let result = await DeviceVideoReadiness.probe(device: device, toolchain: toolchain)
            guard let self, self.wakeProbeID == id else { return }
            self.wakeProbe = nil
            self.wakeProbeID = nil
            if result == .awake, self.issue == .sleeping {
                self.clearIssue()
                self.reconcile()
            }
        }
    }

    private func cancelWakeProbe() {
        wakeProbe?.cancel()
        wakeProbe = nil
        wakeProbeID = nil
    }

    private func navigate(_ key: UInt32) {
        guard view.video.frameImage != nil, let session else { return }
        session.sendInput(.key(action: 0, keycode: key, metastate: 0))
        session.sendInput(.key(action: 1, keycode: key, metastate: 0))
    }
}
