import AppKit
import DroidAllyCore

@MainActor
final class BetaAccessController: NSObject, NSWindowDelegate {
    private enum State: Equatable {
        case checking, active, activationRequired, expired, revoked, updateRequired, unavailable

        init(_ snapshot: BetaAccessSnapshot) {
            switch snapshot.state {
            case .active: self = .active
            case .activationRequired: self = .activationRequired
            case .expired: self = .expired
            case .revoked: self = .revoked
            case .updateRequired: self = .updateRequired
            case .unavailable, .unrestricted: self = .unavailable
            }
        }

        var explanation: String {
            switch self {
            case .checking: return "Checking beta access on this Mac…"
            case .active: return "Beta access is active on this Mac."
            case .activationRequired: return "Activate the beta on this Mac to open Android apps."
            case .expired: return "Beta access on this Mac has expired. Connect to the internet and check again."
            case .revoked: return "Beta access for this Mac has been revoked."
            case .updateRequired: return "Install the latest DroidAlly beta to continue."
            case .unavailable: return "DroidAlly couldn’t check beta access. Make sure the local service is running and try again."
            }
        }
    }

    private struct Activation {
        let intent: UUID
        let receiver: BetaActivationLoopback
        var flowID: UUID?
    }

    private weak var launcher: LauncherController?
    private var state: State = .checking
    private var monitor: Task<Void, Never>?
    private var work: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var activation: Activation?
    private var stopped = false
    private var hasOfferedActivation = false
    private var iteration = 0
    private var lastApplied = 0
    private var panel: NSPanel?
    private let label = NSTextField(wrappingLabelWithString: "")
    private let primary = NSButton(title: "Continue", target: nil, action: nil)

    init(launcher: LauncherController) {
        self.launcher = launcher
        super.init()
    }

    var launchBlocker: String? { state == .active ? nil : state.explanation }

    func start() {
        guard BetaAccessPackagedPolicy.requiresActivation, monitor == nil else { return }
        monitor = Task { [weak self] in
            var initialChecks = 0
            while !Task.isCancelled {
                guard let self, let launcher = self.launcher, !launcher.quitting else { return }
                let hasSessions = !launcher.sessions.isEmpty
                if !launcher.isWrapper || hasSessions || self.panel?.isVisible == true {
                    _ = await self.check(admission: hasSessions)
                }
                initialChecks += 1
                let interval = self.state == .unavailable && initialChecks < 4 ? 2 : (hasSessions ? 20 : 45)
                do { try await Task.sleep(for: .seconds(interval)) }
                catch { return }
            }
        }
    }

    /// Both the main launcher and its independently running wrappers use the
    /// same broker decision at the last suspendable step of admission.
    func requireAccess(showPanel: Bool = true) async throws {
        guard BetaAccessPackagedPolicy.requiresActivation else { return }
        try Task.checkCancellation()
        let result = await check(admission: true)
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        guard result == .active else {
            if showPanel { present() }
            throw CompanionBoundaryError("beta_access_required", result.explanation)
        }
    }

    private func nextObservation() -> Int {
        iteration += 1
        return iteration
    }

    private func check(admission: Bool) async -> State {
        guard let launcher, !stopped, !Task.isCancelled else { return .unavailable }
        let observation = nextObservation()
        let broker = launcher.companion.broker
        let result: State
        do {
            let receipt: BetaAccessSnapshot
            if admission { receipt = try await broker.betaAdmitSession() }
            else { receipt = try await broker.betaAccessStatus() }
            result = State(receipt)
        } catch {
            result = .unavailable
        }
        apply(result, observation: observation)
        // A concurrent read may update the panel but cannot approve this launch.
        if admission, result != .active { return result }
        return state
    }

    private func apply(_ result: State, observation: Int) {
        guard !stopped, !Task.isCancelled, let launcher, observation >= lastApplied else { return }
        lastApplied = observation
        let previous = state
        state = result
        if result == .active {
            if previous != .active { launcher.betaAccessRestored() }
        } else if !launcher.sessions.isEmpty {
            // Only the local signing owner can establish the signed lease
            // window. Server outages still allow a valid cached grant.
            launcher.drainBetaSessions(message: result.explanation)
        }
        if result == .activationRequired, !hasOfferedActivation, !launcher.isWrapper, activation == nil {
            hasOfferedActivation = true
            present()
        } else if activation == nil, work == nil, previous != state {
            renderState()
        }
    }

    func present() {
        guard BetaAccessPackagedPolicy.requiresActivation, !stopped else { return }
        hasOfferedActivation = true
        if panel == nil { createPanel() }
        if activation == nil, work == nil { renderState() }
        panel?.center()
        panel?.makeKeyAndOrderFront(nil)
    }

    private func createPanel() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 180),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "DroidAlly Beta Access"
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let view = NSView()
        let heading = NSTextField(labelWithString: "DroidAlly beta")
        heading.font = .preferredFont(forTextStyle: .title2)
        label.maximumNumberOfLines = 0
        primary.target = self
        primary.action = #selector(performPrimary)
        primary.bezelStyle = .rounded
        primary.keyEquivalent = "\r"
        let stack = NSStackView(views: [heading, label, primary])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -20),
            label.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        panel.contentView = view
        self.panel = panel
    }

    private func renderState() {
        let wrapper = launcher?.isWrapper == true
        switch state {
        case .activationRequired where wrapper:
            display(state.explanation + " Open Beta Access in the main DroidAlly app.", button: "Check Again")
        case .activationRequired:
            display(state.explanation, button: "Activate in Browser")
        case .active:
            display(state.explanation, button: "Done")
        case .updateRequired where !wrapper:
            display(state.explanation, button: "Check for Updates…")
        case .checking:
            display(state.explanation, button: "Check Again", enabled: false)
        case .unavailable where launcher?.companion.canRetryBrokerSetup == true:
            display("DroidAlly couldn’t set up its local service. Retry setup to check beta access.", button: "Retry Local Service Setup")
        default:
            display(state.explanation, button: "Check Again")
        }
    }

    private func display(_ message: String, button: String, enabled: Bool = true) {
        label.stringValue = message
        primary.title = button
        primary.isEnabled = enabled
    }

    @objc private func performPrimary() {
        guard let launcher, !stopped else { return }
        if activation != nil { cancelActivation(); renderState(); return }
        if state == .active { panel?.close(); return }
        if state == .activationRequired, !launcher.isWrapper {
            beginActivation(on: launcher.companion.broker)
        } else if state == .updateRequired, !launcher.isWrapper {
            panel?.close()
            (NSApp.delegate as? AppDelegate)?.checkForUpdates(nil)
        } else if state == .unavailable, launcher.companion.canRetryBrokerSetup {
            launcher.companion.retryBrokerSetup()
            display("Setting up DroidAlly’s local service…", button: "Check Again")
        } else {
            display("Checking beta access on this Mac…", button: "Check Again", enabled: false)
            Task { [weak self] in
                guard let self else { return }
                _ = await self.check(admission: true)
                if self.activation == nil { self.renderState() }
            }
        }
    }

    private func beginActivation(on broker: CompanionBrokerIPCClient) {
        let intent = UUID()
        do {
            let receiver = try BetaActivationLoopback { [weak self] callback in
                Task { @MainActor in self?.receive(callback, intent: intent) }
            }
            activation = Activation(intent: intent, receiver: receiver)
            display("Preparing a secure browser handoff…", button: "Cancel")
            work = Task { [weak self] in
                defer { if self?.activation?.intent == intent { self?.work = nil } }
                do {
                    let localURL = try await receiver.start()
                    let flow = try await broker.betaStartActivation(callbackURL: localURL)
                    guard let self, self.activation?.intent == intent, !Task.isCancelled else {
                        try? await broker.betaCancelActivation(flowID: flow.flowID)
                        return
                    }
                    self.activation?.flowID = flow.flowID
                    guard NSWorkspace.shared.open(flow.authorizationURL) else {
                        self.failActivation("DroidAlly couldn’t open your default browser.", intent: intent)
                        return
                    }
                    self.display("Confirm this Mac in your browser. Return here when prompted.", button: "Cancel")
                    self.timeout = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(600)) } catch { return }
                        self?.failActivation("This browser request expired. Start a new one to continue.", intent: intent)
                    }
                } catch {
                    self?.failActivation("DroidAlly couldn’t start activation. Check your connection and try again.", intent: intent)
                }
            }
        } catch {
            display("DroidAlly couldn’t start its local browser handoff. Try again.", button: "Activate in Browser")
        }
    }

    private func receive(_ callback: URL, intent: UUID) {
        guard let launcher, let activation, activation.intent == intent,
              let flowID = activation.flowID, work == nil, !stopped else { return }
        display("Checking your beta access…", button: "Cancel")
        let broker = launcher.companion.broker
        work = Task { [weak self] in
            for retry in 0..<3 {
                guard let self, self.activation?.intent == intent, !Task.isCancelled else { return }
                do {
                    let receipt = try await broker.betaFinishActivation(flowID: flowID, callbackURL: callback)
                    guard self.activation?.intent == intent, !Task.isCancelled else { return }
                    self.finishActivation(activation)
                    self.apply(State(receipt), observation: self.nextObservation())
                    self.renderState()
                    NSApp.activate(ignoringOtherApps: true)
                    self.panel?.makeKeyAndOrderFront(nil)
                    return
                } catch let error as CompanionBoundaryError where error.code == "beta_callback_invalid" {
                    guard self.activation?.intent == intent, !Task.isCancelled else { return }
                    self.work = nil
                    self.display("Return to the activation page and choose Open DroidAlly again.", button: "Cancel")
                    return
                } catch {
                    let code = (error as? CompanionBoundaryError)?.code
                    let retryable = code == "beta_activation_retry" || code == "beta_activation_busy" || code == "broker_unavailable"
                    if retryable, retry < 2 {
                        do { try await Task.sleep(for: .seconds(1 + retry)) } catch { return }
                        continue
                    }
                    let message = code == "beta_activation_expired"
                        ? "This browser request expired. Start a new one to continue."
                        : "DroidAlly couldn’t finish activation. Check your connection or beta access and try again."
                    self.failActivation(message, intent: intent)
                    return
                }
            }
        }
    }

    private func finishActivation(_ current: Activation) {
        timeout?.cancel()
        timeout = nil
        activation = nil
        work = nil
        // Give the browser its token-free return page after the 303.
        Task {
            try? await Task.sleep(for: .seconds(3))
            current.receiver.stop()
        }
    }

    private func failActivation(_ message: String, intent: UUID) {
        guard activation?.intent == intent, !stopped else { return }
        cancelActivation()
        display(message, button: "Activate in Browser")
    }

    private func cancelActivation() {
        let current = activation
        activation = nil
        work?.cancel()
        work = nil
        timeout?.cancel()
        timeout = nil
        current?.receiver.stop()
        if let flowID = current?.flowID, let broker = launcher?.companion.broker {
            Task { try? await broker.betaCancelActivation(flowID: flowID) }
        }
    }

    func windowWillClose(_ notification: Notification) { cancelActivation() }

    func stop() {
        stopped = true
        monitor?.cancel()
        monitor = nil
        cancelActivation()
        panel?.close()
    }
}
