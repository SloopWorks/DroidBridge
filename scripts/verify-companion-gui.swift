import AppKit
import DroidAllyCore
import DroidAllyStreaming
import UserNotifications

/// Shipping AppKit screens with an anonymous in-process NSXPC peer. No ADB,
/// launch agent, phone credential, user's clipboard or persistent policy writes.
private final class FixtureBroker: NSObject, NSXPCListenerDelegate, CompanionBrokerXPCProtocol {
    let device = "ac147b36-e0b4-48fa-965c-c694a98ed5d0"
    private let lock = NSLock()
    private var connections: [NSXPCConnection] = []
    private var transferBytes = Data()
    private var metadata: [String: CompanionJSON] = [:]
    private var downloadReceiptFailures = 0
    private var downloadReceiptIDs: [UUID] = []
    private var recoveryFinished = false
    private var activeProfile = "balanced"
    private var companionConnected = true
    private var nextStatusDelay: TimeInterval = 0
    private var catalogToken = UUID().uuidString.lowercased()
    private var catalogGeneration = "fixture-generation"
    private var renamed = false
    private var activeTrustID = "9bf0e385-15bd-4d61-9650-26221a8af695"
    private var notificationChoices: [Bool] = []
    private var notificationPolicies: [String: (enabled: Bool, packages: [String])] = [:]
    private var badNotificationReceipt = false
    private var nextNotificationReadDelay: TimeInterval = 0
    private var notificationPolicyAvailable = true
    private var notificationOriginTrust: String? = "9bf0e385-15bd-4d61-9650-26221a8af695"
    private var registrationFailures = 0
    private var queuedCommands: [[String: CompanionJSON]] = []
    private var admissionStatuses: [String: String] = [:]
    private var admissionGrants: [String: Bool] = [:]
    private var admissionCalls = Set<String>()
    private var acknowledgments: [String: [String: CompanionJSON]] = [:]
    var operations: [String] = []
    func advanceCatalog() { lock.lock(); renamed = true; catalogGeneration = "fixture-generation-2"; catalogToken = UUID().uuidString.lowercased(); lock.unlock() }
    func setProfile(_ profile: String) { lock.lock(); activeProfile = profile; lock.unlock() }
    func setConnected(_ value: Bool) { lock.lock(); companionConnected = value; lock.unlock() }
    func delayNextStatus(_ seconds: TimeInterval) { lock.lock(); nextStatusDelay = seconds; lock.unlock() }
    func captureNotificationTrust() { lock.lock(); notificationOriginTrust = activeTrustID; lock.unlock() }
    func omitNotificationTrust() { lock.lock(); notificationOriginTrust = nil; lock.unlock() }
    func setTrustID(_ id: String) { lock.lock(); activeTrustID = id; lock.unlock() }
    func notificationRequests() -> [Bool] { lock.lock(); defer { lock.unlock() }; return notificationChoices }
    func setNotificationPolicy(enabled: Bool, packages: [String]) {
        lock.lock(); defer { lock.unlock() }
        notificationPolicies[activeTrustID] = (enabled, packages.sorted())
    }
    func corruptNextNotificationReceipt() { lock.lock(); badNotificationReceipt = true; lock.unlock() }
    func delayNextNotificationRead(_ delay: TimeInterval) { lock.lock(); nextNotificationReadDelay = delay; lock.unlock() }
    func setNotificationPolicyAvailable(_ available: Bool) { lock.lock(); notificationPolicyAvailable = available; lock.unlock() }
    private func currentNotificationPolicy() -> [String: CompanionJSON] {
        let preference = notificationPolicies[activeTrustID] ?? (enabled: false, packages: [])
        let fields = [activeTrustID, String(preference.enabled)] + preference.packages
        return ["device_id": .string(device), "trust_id": .string(activeTrustID), "enabled": .bool(preference.enabled),
                "packages": .array(preference.packages.map(CompanionJSON.string)), "revision": .string(CompanionClient.sha256(Data(fields.joined(separator: "\n").utf8))),
                "phone_sharing_enabled": .bool(true), "android_access_granted": .bool(true)]
    }
    func failRegistrations(_ count: Int) { lock.lock(); registrationFailures = count; lock.unlock() }
    func enqueue(_ command: [String: CompanionJSON], admission: String = "accepted", executionGranted: Bool = true) { lock.lock(); queuedCommands.append(command); let id = command["id"]!.string!; admissionStatuses[id] = admission; admissionGrants[id] = executionGranted; lock.unlock() }
    func admissionCalled(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return admissionCalls.contains(id) }
    func acknowledgment(_ id: String) -> [String: CompanionJSON]? { lock.lock(); defer { lock.unlock() }; return acknowledgments[id] }
    func count(_ operation: String) -> Int { lock.lock(); defer { lock.unlock() }; return operations.filter { $0 == operation }.count }
    func failNextDownloadReceipt() { lock.lock(); downloadReceiptFailures = 1; lock.unlock() }
    func receiptIDs() -> [UUID] { lock.lock(); defer { lock.unlock() }; return downloadReceiptIDs }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: CompanionBrokerXPCProtocol.self); connection.exportedObject = self; connection.resume(); lock.lock(); connections.append(connection); lock.unlock(); return true
    }
    func exchange(_ bytes: Data, reply: @escaping (Data) -> Void) {
        lock.lock(); defer { lock.unlock() }
        do {
            let input = try JSONDecoder().decode(CompanionBrokerRequest.self, from: bytes); operations.append(input.operation)
            guard input.nonce == "fixture-nonce" else { throw CompanionBoundaryError("unauthorized", "Fixture nonce mismatch") }
            let p = input.payload
            var data: [String: CompanionJSON] = [:]
            switch input.operation {
            case "notification_policy_get":
                guard p["expected_trust_id"]?.string == activeTrustID else { throw CompanionBoundaryError("trust_superseded", "Exact original trust required") }
                data = currentNotificationPolicy()
                let delay = nextNotificationReadDelay; nextNotificationReadDelay = 0
                if delay > 0 { lock.unlock(); Thread.sleep(forTimeInterval: delay); lock.lock() }
            case "notification_preferences":
                guard p["expected_trust_id"]?.string == activeTrustID else { throw CompanionBoundaryError("trust_superseded", "Exact original trust required") }
                let requested = p["payload"]?.object ?? [:]
                guard requested["expected_revision"] == currentNotificationPolicy()["revision"] else {
                    throw CompanionBoundaryError("notification_policy_changed", "The phone's saved settings changed")
                }
                let enabled = requested["enabled"]?.bool == true
                notificationChoices.append(enabled)
                if badNotificationReceipt {
                    badNotificationReceipt = false
                    data = ["status": .string("applied"), "request_id": .string(UUID().uuidString), "result": .object(currentNotificationPolicy())]
                } else {
                    notificationPolicies[activeTrustID] = (enabled, requested["packages"]?.array?.compactMap(\.string).sorted() ?? [])
                    data = ["status": .string("applied"), "request_id": .string(input.requestID.uuidString), "result": .object(currentNotificationPolicy())]
                }
            case "session_publish":
                guard p["command_protocol"]?.number == 2 else { throw CompanionBoundaryError("legacy_host", "Current adapter must advertise command execution protocol2") }
            case "command_poll": data = ["commands": .array(queuedCommands.isEmpty ? [] : [.object(queuedCommands.removeFirst())])]
            case "command_admit":
                let id = p["command_id"]?.string ?? "", status = admissionStatuses[id] ?? "unknown"; admissionCalls.insert(id)
                data = ["status": .string(status), "admitted": .bool(status == "accepted"), "execution_granted": .bool(status == "accepted" && admissionGrants[id] == true), "result": .object(["phase": .string("canonical_prior_effect")])]
            case "command_ack":
                let id = p["command_id"]!.string!; acknowledgments[id] = p
                data = ["status": p["status"] ?? .string("unknown"), "result": p["result"] ?? .object([:])]
            case "host_register":
                guard p["app_path"]?.string == "/Fixture.app" else { throw CompanionBoundaryError("host_identity_mismatch", "Only the expected fixture host may register") }
                if registrationFailures > 0 { registrationFailures -= 1; throw CompanionBoundaryError("broker_unavailable", "Fixture first bootstrap not ready", retryable: true) }
                data = ["status": .string("registered")]
            case "status":
                let delay = nextStatusDelay; nextStatusDelay = 0
                if delay > 0 { lock.unlock(); Thread.sleep(forTimeInterval: delay); lock.lock() }
                let capabilities = ["catalog", "icons", "share", "clipboard", "notifications", "notification_scope_v2", "profiles"] +
                    (notificationPolicyAvailable ? [CompanionNotificationPolicy.capability] : [])
                data = ["devices": .array([.object(["device_id": .string(device), "device_name": .string("QA Phone with a Long Readable Name"), "serial": .string("qa-companion-ui"), "aliases": .array([.string("qa-companion-ui")]), "connected": .bool(companionConnected), "paired": .bool(true), "profile": .string("balanced"), "capabilities": .array(capabilities.map(CompanionJSON.string))])]), "sessions": .array([.object(["session_id": .string("6803ee5e-496c-413e-ac22-e740b23043eb"), "device_id": .string(device), "label": .string("Independent wrapper fixture"), "backend": .string("native"), "phase": .string("running")])])]
            case "export_selection_get": data = ["selection": .object([:])]
            case "recover_pairing":
                guard p["device_id"]?.string == device else { throw CompanionBoundaryError("invalid_recovery", "Recovery must target the exact pending phone") }
                recoveryFinished = true; data = ["status": .string("approved"), "device_id": .string(device)]
            case "catalog":
                let start = Int(p["cursor"]?.string ?? "0") ?? 0, end = min(start + 64, 1000)
                data = ["generation": .string(catalogGeneration), "items": .array((start..<end).map { .object(["package_name": .string("com.sloopworks.droidally.fixture.app\($0)"), "label": .string($0 == 17 ? (renamed ? "Updated Companion Search" : "Distinct Companion Search") : "Android Application \($0)"), "launchable": .bool(true), "export_to_mac": .bool(true)]) }), "next_cursor": end < 1000 ? .string(String(end)) : .null]
            case "catalog_changes":
                guard p["after"]?.string == "fixture-generation" else { throw CompanionBoundaryError("stale_cursor", "Fixture delta unavailable") }
                data = ["generation": .string(catalogGeneration), "items": .array([.object(["package_name": .string("com.sloopworks.droidally.fixture.app17"), "label": .string("Updated Companion Search"), "launchable": .bool(true)])]), "deleted": .array([])]
            case "inbox_list": data = ["items": .array([.object(["id": .string("d39a1ccc-7d17-4839-a17e-671b18e6ea93"), "device_id": .string(device), "kind": .string("share_text"), "payload": .object(["text": .string("Fixture text stays in the inbox until Copy is clicked.")])]), .object(["id": .string("9444cc0e-bd58-44bc-aa6c-7c23a05b7c85"), "kind": .string("notification_posted"), "payload": .object(["title": .string("Fixture notification"), "text": .string("In-app only, no OS permission requested."), "package_name": .string("com.sloopworks.droidally.fixture"), "can_reply": .bool(false)])])])]
            case "host_command", "export_selection_set", "profile_set": data = ["status": .string("accepted")]
            case "command_status": data = ["status": .string("applied"), "result": .object(["phase": .string("fixture_effect")])]
            case "trust_list": data = ["items": .array([.object(["trust_id": .string("9bf0e385-15bd-4d61-9650-26221a8af695"), "mac_name": .string("QA Mac")])])]
            case "transfer_begin": metadata = p; transferBytes = Data(); data = ["status": .string("receiving")]
            case "transfer_chunk": guard let text = p["bytes"]?.string, let chunk = Data(base64Encoded: text), chunk.count <= 65_536 else { throw CompanionBoundaryError("invalid_chunk", "Bad fixture chunk") }; transferBytes.append(chunk); data = ["accepted_bytes": .number(Double(transferBytes.count))]
            case "transfer_commit": guard metadata["sha256"]?.string == CompanionClient.sha256(transferBytes), metadata["size"]?.number == Double(transferBytes.count) else { throw CompanionBoundaryError("integrity", "Fixture transfer mismatch") }; data = ["committed": .bool(true), "transfer_id": metadata["transfer_id"]!, "accepted_bytes": .number(Double(transferBytes.count))]
            case "transfer_receipt":
                guard p["accepted_bytes"]?.number == Double(transferBytes.count), p["sha256"]?.string == CompanionClient.sha256(transferBytes) else { throw CompanionBoundaryError("integrity", "Fixture download receipt mismatch") }
                downloadReceiptIDs.append(input.requestID)
                if downloadReceiptFailures > 0 { downloadReceiptFailures -= 1; throw CompanionBoundaryError("fixture_disconnected", "Confirmation unavailable after verified local publication", retryable: true) }
                data = ["status": .string("downloaded"), "transfer_id": p["transfer_id"]!, "accepted_bytes": p["accepted_bytes"]!]
            case "transfer_download": let index = Int(p["index"]?.number ?? 0), start = index * 65_536; data = ["bytes": .string(transferBytes.subdata(in: start..<min(start + 65_536, transferBytes.count)).base64EncodedString())]
            default: break
            }
            if input.operation == "inbox_list", var inbox = data["items"]?.array, var notification = inbox.last?.object {
                if let notificationOriginTrust { notification["trust_id"] = .string(notificationOriginTrust) }
                inbox[inbox.count - 1] = .object(notification); data["items"] = .array(inbox)
            }
            if input.operation == "status", !recoveryFinished {
                data["pending_pairings"] = .array([.object(["device_id": .string(device), "serial": .string("qa-companion-ui"), "phase": .string("staged"), "expires": .number(Date().addingTimeInterval(1200).timeIntervalSinceReferenceDate)])])
            }
            if input.operation == "status", var devices = data["devices"]?.array, var device = devices.first?.object {
                device["profile"] = .string(activeProfile); devices[0] = .object(device); data["devices"] = .array(devices)
                device["catalog_change_token"] = .string(catalogToken)
                device["trust_id"] = .string(activeTrustID); devices[0] = .object(device); data["devices"] = .array(devices)
            }
            reply(try JSONEncoder().encode(CompanionBrokerReply(requestID: input.requestID, data: data)))
        } catch { let id = (try? JSONDecoder().decode(CompanionBrokerRequest.self, from: bytes).requestID) ?? UUID(); reply((try? JSONEncoder().encode(CompanionBrokerReply(requestID: id, error: error as? CompanionBoundaryError ?? .init("fixture_error", "Fixture failed")))) ?? Data()) }
    }
}

@main struct VerifyCompanionGUI {
    @MainActor static func main() {
        let policyOnly = ProcessInfo.processInfo.arguments.contains("--notification-policy-only")
        NSApplication.shared.setActivationPolicy(policyOnly ? .accessory : .regular); NSApplication.shared.finishLaunching()
        Task { @MainActor in do {
            try await run()
            if policyOnly { print("PASS: phone notification settings read-back, draft isolation and exact receipt UI") }
            else if ProcessInfo.processInfo.arguments.contains("--notification-permission-only") { print("PASS: Mac notification permission UI, failures, retries and lifecycle fences") }
            else { print("PASS: companion native UI, bounded catalog, action receipt and file transfer fixtures") }
            fflush(stdout); exit(0)
        } catch { fputs("FAIL: companion GUI \(error)\n", stderr); exit(1) } }
        NSApplication.shared.run()
    }
    static func require(_ value: Bool, _ message: String) throws { if !value { throw BridgeError.message(message) } }
    @MainActor static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    @MainActor static func capture(_ view: NSView, to url: URL) throws {
        view.layoutSubtreeIfNeeded(); for child in descendants(view) { child.needsDisplay = true }; view.displayIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw BridgeError.message("No AppKit capture") }; view.cacheDisplay(in: view.bounds, to: bitmap)
        try require(bitmap.representation(using: .png, properties: [:])?.write(to: url) != nil, "Unable to write capture")
    }
    @MainActor static func wait(seconds: Double = 6, _ condition: () -> Bool) async throws {
        for _ in 0..<Int(seconds * 50) { if condition() { return }; try await Task.sleep(nanoseconds: 20_000_000) }; throw BridgeError.message("Fixture operation timed out")
    }
    @MainActor static func run() async throws {
        let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DROIDALLY_GUI_EVIDENCE"] ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("verification/companion/macos-ui").path)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        if ProcessInfo.processInfo.arguments.contains("--notification-policy-only") {
            try await verifyNotificationSharingPolicy(output: output)
            return
        }
        try await verifyMacNotificationPermission(output: output)
        if ProcessInfo.processInfo.arguments.contains("--notification-permission-only") { return }
        try await verifyNotificationSharingPolicy(output: output)
        let peer = FixtureBroker(), listener = NSXPCListener.anonymous(); listener.delegate = peer; listener.resume(); defer { listener.invalidate() }
        let broker = CompanionBrokerIPCClient(endpoint: listener.endpoint, nonce: "fixture-nonce")
        let launcher = LauncherController(); launcher.onboardingPending = true
        launcher.devices = [AndroidDevice(serial: "qa-companion-ui", model: "QA Phone")]; launcher.readySerials = ["qa-companion-ui"]
        var admissionChecks = 0
        let refused = await launcher.launch(device: launcher.devices[0], app: AndroidApplication(packageName: "com.sloopworks.droidally.fixture.expired", name: "Expired fixture"), configuration: SessionConfiguration(backend: .native), readinessChecked: true, admissionCheck: {
            admissionChecks += 1
            throw CompanionBoundaryError("command_expired", "Expired before session admission")
        })
        try require(refused == nil && launcher.sessions.isEmpty && admissionChecks == 1, "Expired post-readiness admission created an Android session")
        let adapter = CompanionDesktopAdapter(launcher: launcher, broker: broker)
        try await adapter.refreshStatus(); adapter.show()
        try require(peer.count("host_register") == 0, "A status read must not register a host")
        peer.failRegistrations(2); adapter.retryHostRegistration(bundleURL: URL(fileURLWithPath: "/Fixture.app"))
        try await wait { adapter.hostRegistrationMessage.contains("can reopen") }
        try require(peer.count("host_register") == 3, "Fresh bootstrap did not retry exactly twice before success")
        try await adapter.refreshStatus()
        try require(adapter.hostRegistrationMessage.contains("can reopen"), "Status polling erased the independent registration result")
        peer.failRegistrations(20); let registrationBefore = peer.count("host_register")
        adapter.retryHostRegistration(bundleURL: URL(fileURLWithPath: "/Fixture.app"))
        try await wait(seconds: 16) { adapter.hostRegistrationMessage.contains("registration failed") }
        try require(peer.count("host_register") - registrationBefore == 8, "Registration retry budget was not finite")
        try await adapter.refreshStatus()
        try require(adapter.hostRegistrationMessage.contains("Retry Mac Launch Registration"), "Status polling hid actionable exhausted registration")
        let controller = try XCT(adapter.windowController, "Companion controller missing"), window = try XCT(controller.window, "Companion window missing"), content = try XCT(window.contentView, "Companion content missing")
        let tabs = try XCT(descendants(content).compactMap { $0 as? NSTabView }.first, "Companion tabs missing")
        try require(tabs.numberOfTabViewItems == 8, "Expected eight complete companion surfaces")
        controller.loadCatalog()
        let table = try XCT(descendants(tabs.tabViewItems[1].view!).compactMap { $0 as? NSTableView }.first, "Catalog table missing")
        try await wait { table.numberOfRows == 1000 }
        let search = try XCT(descendants(tabs.tabViewItems[1].view!).compactMap { $0 as? NSSearchField }.first, "Catalog search missing")
        search.stringValue = "distinct companion"; controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        try require(table.numberOfRows == 1, "Companion local search did not match")
        search.stringValue = ""; controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        // One cached token drives both visible UIs; no Companion controller
        // is required for the main launcher to receive a complete catalog.
        let mainOnly = LauncherController(); mainOnly.onboardingPending = true
        mainOnly.devices = [AndroidDevice(serial: "qa-companion-ui", model: "QA Phone")]; mainOnly.readySerials = ["qa-companion-ui"]
        mainOnly.devicePicker.addItem(withTitle: "QA Phone"); mainOnly.devicePicker.selectItem(at: 0); mainOnly.window?.orderFront(nil)
        let mainBroker = CompanionBrokerIPCClient(endpoint: listener.endpoint, nonce: "fixture-nonce")
        let mainAdapter = CompanionDesktopAdapter(launcher: mainOnly, broker: mainBroker)
        let oldDiscovery = mainOnly.appsLoadToken; mainOnly.loadingAppsSerial = "qa-companion-ui"
        mainOnly.status.stringValue = "Stale ADB app count"
        try await mainAdapter.refreshStatus(); try await wait { mainOnly.applications.count == 1000 }
        try require(mainAdapter.windowController == nil && mainOnly.appsLoadToken != oldDiscovery && mainOnly.loadingAppsSerial == nil, "Main-only sync did not fence old ADB discovery")
        try require(mainOnly.status.stringValue == "1000 apps ready. Double-click an app to open it.", "Complete companion catalog left stale ADB footer")
        let fullBeforeDelta = peer.count("catalog")
        mainOnly.status.stringValue = "Stale pre-delta app count"
        peer.advanceCatalog(); try await adapter.refreshStatus(); try await mainAdapter.refreshStatus()
        try await wait { mainOnly.applications.contains { $0.name == "Updated Companion Search" } }
        try require(mainOnly.status.stringValue == "1000 apps ready. Double-click an app to open it.", "Companion catalog delta left stale footer")
        search.stringValue = "updated companion"; controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        try await wait { table.numberOfRows == 1 }
        try require(peer.count("catalog") == fullBeforeDelta && peer.count("catalog_changes") == 2, "Visible launcher/companion delta fell back to full or did not propagate")
        search.stringValue = ""; controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        mainOnly.window?.orderOut(nil); await mainAdapter.shutdown()
        var captures: [String] = []
        for width in [900, 700] {
            window.setContentSize(NSSize(width: width, height: width == 900 ? 760 : 570))
            for (index, item) in tabs.tabViewItems.enumerated() {
                let nav = try XCT(descendants(content).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Companion section \(item.label)" }, "Missing native navigation action")
                nav.performClick(nil); try require(tabs.selectedTabViewItem === item, "Section navigation selected wrong surface")
                content.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 50_000_000)
                let name = "\(width)-\(index)-\(item.label.replacingOccurrences(of: " ", with: "-")).png"
                try capture(content, to: output.appendingPathComponent(name)); captures.append(name)
                try require(tabs.frame.width > 600 && tabs.frame.height > 200, "Companion tab content collapsed at \(width)")
            }
        }
        try require(!peer.operations.contains("recover_pairing"), "Approved pairing recovery must require an explicit action")
        tabs.selectTabViewItem(at: 0)
        let finishPairing = try XCT(descendants(content).compactMap { $0 as? NSButton }.first { $0.title == "Finish Approved Pairing" }, "Pending pairing completion action missing")
        finishPairing.performClick(nil)
        try await wait { peer.operations.contains("recover_pairing") && adapter.pendingPairings.isEmpty }
        tabs.selectTabViewItem(at: 2)
        let stop = try XCT(descendants(tabs.tabViewItems[2].view!).compactMap { $0 as? NSButton }.first { $0.title == "Stop" }, "Registered wrapper Stop missing")
        stop.performClick(nil); try await wait { peer.operations.contains("command_status") }
        try require(peer.operations.contains("host_command"), "Stop did not dispatch to broker-local exact-owner command")
        let transfer = CompanionTransfers(broker: broker)
        let transferPhone = try XCT(adapter.devices.first { $0.id == peer.device }, "Paired fixture phone missing")
        let source = output.appendingPathComponent(".fixture-source"), saved = output.appendingPathComponent(".fixture-received"), pendingSaved = output.appendingPathComponent(".fixture-confirmation-pending")
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: saved); try? FileManager.default.removeItem(at: pendingSaved) }
        let fixture = Data((0..<160_123).map { UInt8($0 % 251) }); try fixture.write(to: source)
        transfer.send(source, device: peer.device); try await wait { !transfer.running }
        try require(transfer.message.contains("received and verified"), "Upload did not confirm actual final hash: \(transfer.message)")
        transfer.receive(["transfer_id": .string(UUID().uuidString), "size": .number(Double(fixture.count)), "sha256": .string(CompanionClient.sha256(fixture))], destination: saved, phone: transferPhone)
        try await wait { !transfer.running }; try require((try? Data(contentsOf: saved)) == fixture, "Downloaded fixture bytes differ")
        try require(transfer.message.contains("SHA-256 verification"), "Download incorrectly reported completion")
        try require(transfer.savedDestination == saved && !transfer.confirmationPending, "Verified saved destination was not retained for explicit reveal")
        peer.failNextDownloadReceipt()
        transfer.receive(["transfer_id": .string(UUID().uuidString), "size": .number(Double(fixture.count)), "sha256": .string(CompanionClient.sha256(fixture))], destination: pendingSaved, phone: transferPhone)
        try await wait { !transfer.running }
        try require(transfer.confirmationPending && transfer.savedDestination == pendingSaved && transfer.message.contains("Phone confirmation is pending"), "Confirmation refusal hid the already verified saved file")
        try require((try? Data(contentsOf: pendingSaved)) == fixture, "Confirmation refusal damaged the published bytes")
        let downloadsBeforeRetry = peer.count("transfer_download")
        transfer.retryConfirmation(for: transferPhone); try await wait { !transfer.running }
        let receiptIDs = peer.receiptIDs()
        try require(!transfer.confirmationPending && transfer.message.contains("previously saved file") && receiptIDs.count == 3 && receiptIDs[1] == receiptIDs[2], "Confirmation retry did not reuse the exact receipt identity")
        try require(peer.count("transfer_download") == downloadsBeforeRetry && transfer.savedDestination == pendingSaved && (try? Data(contentsOf: pendingSaved)) == fixture, "Confirmation retry redownloaded or changed the saved destination")
        let recoveryEvidence: [String: Any] = ["passed": true, "scope": "Shipping CompanionTransfers controller over anonymous NSXPC fixture; system Save dialog, Finder selection and live-phone transport are separate checks", "verified_bytes": fixture.count, "saved_destination_retained": true, "retained_during_confirmation_refusal": true, "same_receipt_identity_on_retry": true, "no_redownload_on_retry": true]
        try JSONSerialization.data(withJSONObject: recoveryEvidence, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("verified-file-recovery.json"))
        let wireless = CompanionWirelessSetup(tools: Toolchain(), usbDevice: nil); wireless.showWindow(nil)
        let wirelessWindow = try XCT(wireless.window, "Wireless setup missing"), wirelessContent = try XCT(wireless.window?.contentView, "Wireless content missing")
        wirelessWindow.setContentSize(NSSize(width: 500, height: 380))
        let pair = try XCT(descendants(wirelessContent).compactMap { $0 as? NSButton }.first { $0.title == "Pair" }, "Native ADB pairing action missing")
        pair.performClick(nil); wirelessContent.layoutSubtreeIfNeeded(); try capture(wirelessContent, to: output.appendingPathComponent("wireless-narrow-validation.png"))
        try require(descendants(wirelessContent).compactMap { $0 as? NSScrollView }.contains { $0.hasVerticalScroller }, "Wireless setup cannot scroll its long explanations")
        wireless.close()
        let scanner = CompanionPairingScanner(serial: "qa-companion-ui"); scanner.showWindow(nil); scanner.window?.setContentSize(NSSize(width: 480, height: 380))
        let scannerContent = try XCT(scanner.window?.contentView, "Scanner missing")
        let use = try XCT(descendants(scannerContent).compactMap { $0 as? NSButton }.first { $0.title == "Use Pairing Link" }, "Manual pairing alternate missing")
        use.performClick(nil); scannerContent.layoutSubtreeIfNeeded(); try capture(scannerContent, to: output.appendingPathComponent("scanner-narrow-validation.png"))
        try require(descendants(scannerContent).compactMap { $0 as? NSScrollView }.contains { $0.hasVerticalScroller }, "Scanner alternates cannot scroll")
        scanner.close()
        window.orderOut(nil); adapter.catalogVisibilityChanged()
        peer.setProfile("battery"); try await adapter.refreshStatus()
        try require(adapter.statusWorkInterval == 5, "Battery profile did not select its actual status cadence")
        let batteryStatusBefore = peer.count("status"), batteryPublishBefore = peer.count("session_publish"), batteryCommandsBefore = peer.count("command_poll")
        adapter.start(installService: false)
        for _ in 0..<50 { adapter.markSessionsChanged() }
        try await Task.sleep(nanoseconds: 6_200_000_000)
        let batteryStatus = peer.count("status") - batteryStatusBefore, batteryPublish = peer.count("session_publish") - batteryPublishBefore, batteryCommands = peer.count("command_poll") - batteryCommandsBefore
        peer.setProfile("responsive"); try await adapter.refreshStatus()
        try require(adapter.statusWorkInterval == 1, "Responsive profile did not select its actual status cadence")
        let responsiveStatusBefore = peer.count("status"), responsivePublishBefore = peer.count("session_publish"), responsiveCommandsBefore = peer.count("command_poll")
        try await Task.sleep(nanoseconds: 6_200_000_000)
        let responsiveStatus = peer.count("status") - responsiveStatusBefore, responsivePublish = peer.count("session_publish") - responsivePublishBefore, responsiveCommands = peer.count("command_poll") - responsiveCommandsBefore
        try require(batteryStatus <= 2 && batteryPublish <= 2 && responsiveStatus >= 5 && responsivePublish >= 5 && batteryCommands >= 10 && responsiveCommands >= 10, "Actual profile cadence did not reduce status work while preserving command polling")
        let cadence: [String: Any] = ["scope": "Actual shipping desktop adapter timers over anonymous NSXPC; no battery-savings claim", "observation_seconds_each": 6.2, "battery": ["status": batteryStatus, "publish": batteryPublish, "command_poll": batteryCommands], "responsive": ["status": responsiveStatus, "publish": responsivePublish, "command_poll": responsiveCommands], "unchanged_session_marks": 50]
        try JSONSerialization.data(withJSONObject: cadence, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("profile-cadence.json"))
        func command(_ kind: String, deadline: [String: CompanionJSON]?, payload: [String: CompanionJSON]) -> [String: CompanionJSON] {
            var value: [String: CompanionJSON] = ["id": .string(UUID().uuidString), "device_id": .string(peer.device), "generation": .number(1), "kind": .string(kind), "payload": .object(payload)]
            if let deadline { value["continuous_deadline"] = .object(deadline) }; return value
        }
        let now = CompanionClock.nowMS()
        let expired = command("open_app", deadline: ["boot_id": .string(CompanionClock.bootID), "issued_ms": .number(now - 31_000), "expires_ms": .number(now - 1_000)], payload: ["package_name": .string("com.sloopworks.droidally.fixture.expired")])
        peer.enqueue(expired); let expiredID = expired["id"]!.string!
        try await wait { peer.acknowledgment(expiredID) != nil }
        try require(peer.acknowledgment(expiredID)?["result"]?.object?["code"]?.string == "command_expired" && launcher.sessions.isEmpty, "Expired continuous command admitted an Android session")
        let completed = command("open_app", deadline: nil, payload: ["package_name": .string("invalid package must never execute")])
        peer.enqueue(completed, admission: "applied"); let completedID = completed["id"]!.string!
        try await wait { peer.acknowledgment(completedID) != nil }
        try require(peer.acknowledgment(completedID)?["status"]?.string == "applied" && peer.acknowledgment(completedID)?["result"]?.object?["phase"]?.string == "canonical_prior_effect" && launcher.sessions.isEmpty, "Canonical prior result replayed its effect")
        let fresh = CompanionClock.nowMS()
        let noGrant = command("open_app", deadline: ["boot_id": .string(CompanionClock.bootID), "issued_ms": .number(fresh), "expires_ms": .number(fresh + 30_000)], payload: ["package_name": .string("com.sloopworks.droidally.fixture.repeatedadmission")])
        peer.enqueue(noGrant, executionGranted: false); let noGrantID = noGrant["id"]!.string!
        try await wait { peer.admissionCalled(noGrantID) }; try await Task.sleep(nanoseconds: 600_000_000)
        try require(peer.acknowledgment(noGrantID) == nil && launcher.sessions.isEmpty, "Repeated durable admission executed or acknowledged an existing effect")
        try JSONEncoder().encode(["scope": CompanionJSON.string("Actual shipping adapter over anonymous NSXPC fixture; no Android acceptance"), "command": .object(noGrant), "execution_granted": .bool(false), "command_admit_called": .bool(peer.admissionCalled(noGrantID)), "acknowledged": .bool(peer.acknowledgment(noGrantID) != nil), "sessions_created": .number(Double(launcher.sessions.count))]).write(to: output.appendingPathComponent("one-time-admission-no-replay.json"))
        let valid = command("set_profile", deadline: ["boot_id": .string(CompanionClock.bootID), "issued_ms": .number(fresh), "expires_ms": .number(fresh + 30_000)], payload: ["profile": .string("battery")])
        peer.setProfile("battery"); peer.enqueue(valid); let validID = valid["id"]!.string!
        try await wait { peer.acknowledgment(validID) != nil }
        try require(peer.acknowledgment(validID)?["status"]?.string == "applied" && peer.acknowledgment(validID)?["result"]?.object?["profile"]?.string == "battery", "Valid snake-case boot-bound command was not applied")
        let wrongBoot = command("open_app", deadline: ["boot_id": .string(UUID().uuidString), "issued_ms": .number(fresh), "expires_ms": .number(fresh + 30_000)], payload: ["package_name": .string("com.sloopworks.droidally.fixture.wrongboot")])
        peer.enqueue(wrongBoot); let wrongBootID = wrongBoot["id"]!.string!
        try await wait { peer.acknowledgment(wrongBootID) != nil }
        try require(peer.acknowledgment(wrongBootID)?["result"]?.object?["code"]?.string == "command_expired" && launcher.sessions.isEmpty, "A deadline from another boot caused an effect")
        try JSONEncoder().encode([expiredID, completedID, validID, wrongBootID].compactMap(peer.acknowledgment)).write(to: output.appendingPathComponent("adapter-admission-receipts.json"))
        window.makeKeyAndOrderFront(nil); adapter.catalogVisibilityChanged()
        await adapter.shutdown(); window.orderOut(nil); launcher.window?.orderOut(nil)
        // Model the installed reconnect race with an authorized current ADB
        // device and a stale disconnected broker cache. No real Android effect
        // is permitted in this anonymous-peer component fixture.
        for scenario in ["reconnected", "disconnected", "expired_during_refresh", "shutdown_during_refresh"] {
            let reconnectPeer = FixtureBroker(), reconnectListener = NSXPCListener.anonymous()
            reconnectListener.delegate = reconnectPeer; reconnectListener.resume()
            let reconnectBroker = CompanionBrokerIPCClient(endpoint: reconnectListener.endpoint, nonce: "fixture-nonce")
            let reconnectLauncher = LauncherController(); reconnectLauncher.onboardingPending = true
            reconnectLauncher.devices = [AndroidDevice(serial: "qa-companion-ui", model: "QA Phone")]
            let reconnectAdapter = CompanionDesktopAdapter(launcher: reconnectLauncher, broker: reconnectBroker)
            try await reconnectAdapter.refreshStatus(); reconnectAdapter.start(installService: false)
            try await wait { reconnectPeer.count("session_publish") >= 1 && reconnectPeer.count("command_poll") >= 1 }
            reconnectPeer.setConnected(false); try await reconnectAdapter.refreshStatus()
            let statusBefore = reconnectPeer.count("status")
            reconnectPeer.setConnected(scenario != "disconnected")
            if scenario == "expired_during_refresh" || scenario == "shutdown_during_refresh" { reconnectPeer.delayNextStatus(2) }
            let issued = CompanionClock.nowMS()
            let request = command("set_profile", deadline: ["boot_id": .string(CompanionClock.bootID), "issued_ms": .number(issued), "expires_ms": .number(issued + (scenario == "expired_during_refresh" ? 1200 : 30_000))], payload: ["profile": .string("balanced")])
            let id = request["id"]!.string!
            reconnectPeer.enqueue(request); CompanionCommandWakeup.post(ownerPID: ProcessInfo.processInfo.processIdentifier)
            if scenario == "shutdown_during_refresh" {
                try await wait { reconnectPeer.count("status") > statusBefore }
                await reconnectAdapter.shutdown()
                try require(reconnectPeer.acknowledgment(id) == nil && reconnectPeer.count("command_profile_commit") == 0, "Shutdown during reconnect refresh caused an effect")
            } else {
                try await wait { reconnectPeer.acknowledgment(id) != nil }
                let applied = scenario == "reconnected"
                try require(reconnectPeer.acknowledgment(id)?["status"]?.string == (applied ? "applied" : "rejected"), "Reconnect cache result is incorrect: \(scenario)")
                try require(reconnectPeer.count("command_profile_commit") == (applied ? 1 : 0), "Reconnect refresh widened effect admission: \(scenario)")
                if applied { try require(reconnectPeer.count("status") == statusBefore + 2, "Command must refresh the stale cache once, then refresh after profile commit") }
                if !applied { try require(reconnectPeer.acknowledgment(id)?["result"]?.object?["code"]?.string == (scenario == "disconnected" ? "phone_unavailable" : "command_expired"), "Reconnect refusal lost its reason") }
                await reconnectAdapter.shutdown()
            }
            reconnectLauncher.window?.orderOut(nil); reconnectListener.invalidate()
        }
        try JSONSerialization.data(withJSONObject: ["passed": true, "scope": "Shipping adapter over anonymous NSXPC with authorized ADB fixture; no installed transport claim", "stale_cache_refreshed_once_before_effect": true, "still_disconnected_zero_effects": true, "expired_during_refresh_zero_effects": true, "shutdown_during_refresh_zero_effects": true], options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("reconnect-command-cache.json"))
        let result: [String: Any] = ["passed": true, "scope": "Shipping AppKit + anonymous NSXPC fixture; no Android or installed-app acceptance", "surfaces": 8, "catalog_count": 1000, "local_search": true, "exact_owner_command_route": true, "explicit_pending_pairing_recovery": true, "registration_transient_retry": true, "registration_exhaustion_attempts": 8, "registration_result_survives_status_read": true, "post_readiness_admission_refused_without_session": true, "chunked_file_roundtrip_bytes": fixture.count, "sha256_match": true, "camera_capture_verified": false, "phone_pairing_verified": false, "physical_focus_verified": false, "clipboard_read": false, "setup_narrow_validation_scroll": true, "captures": captures + ["wireless-narrow-validation.png", "scanner-narrow-validation.png"]]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("results.json"))
    }
    @MainActor static func verifyNotificationSharingPolicy(output: URL) async throws {
        let peer = FixtureBroker()
        peer.setNotificationPolicy(enabled: true, packages: ["com.sloopworks.droidally.fixture"])
        let listener = NSXPCListener.anonymous()
        listener.delegate = peer
        listener.resume()
        defer { listener.invalidate() }
        let broker = CompanionBrokerIPCClient(endpoint: listener.endpoint, nonce: "fixture-nonce")
        let launcher = LauncherController()
        launcher.onboardingPending = true
        let adapter = CompanionDesktopAdapter(launcher: launcher, broker: broker)
        try await adapter.refreshStatus()
        var macPermissionRequests = 0, macPermissionGranted = false, posted: [String] = []
        let controller = CompanionWindowController(adapter: adapter, embedded: true, authorizeNotifications: {
            macPermissionRequests += 1
            return false
        }, notificationsAuthorized: { macPermissionGranted }, postNotification: { posted.append($0.identifier) }, removeNotifications: { _ in })
        let host = NSWindow(contentRect: .init(x: -5000, y: -5000, width: 900, height: 700),
                            styleMask: [.titled], backing: .buffered, defer: false)
        host.setFrameOrigin(.init(x: -5000, y: -5000))
        host.alphaValue = 0
        host.contentView = controller.embeddedView(for: .notifications)
        host.orderBack(nil)
        defer { controller.shutdown(); host.orderOut(nil) }
        let serial = "qa-companion-ui"
        controller.setHostContext(window: host, activePage: .notifications, selectedSerial: serial)
        let content = try XCT(host.contentView, "Notification content missing")
        try await wait {
            descendants(content).compactMap { $0 as? NSButton }
                .contains { $0.title == "Mirror permitted phone notifications" && $0.isEnabled }
        }
        let buttons = descendants(content).compactMap { $0 as? NSButton }
        let mirror = try XCT(buttons.first { $0.title == "Mirror permitted phone notifications" }, "Notification switch missing")
        let apply = try XCT(buttons.first { $0.title == "Apply Notification Settings" }, "Notification apply missing")
        let reload = try XCT(buttons.first { $0.title == "Reload Saved Settings" }, "Notification reload missing")
        let discard = try XCT(buttons.first { $0.title == "Discard Changes" }, "Notification discard missing")
        let fields = descendants(content).compactMap { $0 as? NSTextField }
        let status = try XCT(fields.first { $0.accessibilityLabel() == "Saved phone notification settings" }, "Saved policy status missing")
        let filter = try XCT(fields.first { $0.accessibilityLabel() == "Advanced notification package allowlist" }, "Notification package field missing")
        let table = try XCT(descendants(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityLabel() == "Apps permitted to mirror notifications" }, "Notification app filter table missing")
        func edit(_ packages: String) {
            filter.stringValue = packages
            controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: filter))
        }
        try require(mirror.state == .on && filter.stringValue == "com.sloopworks.droidally.fixture" && !apply.isEnabled && peer.notificationRequests().isEmpty, "Opening the page did not restore its saved phone policy as read-only")
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let app = try decoder.decode(CompanionApp.self, from: Data(#"{"package_name":"dev.example.checkbox","label":"Checkbox app"}"#.utf8))
        let phone = try XCT(adapter.devices.first, "No fixture trust")
        controller.acceptCatalog(.init(generation: "fixture", apps: [app], selection: [:]), phone: phone, complete: true)
        edit("dev.example.manual, com.sloopworks.droidally.fixture")
        let cell = try XCT(controller.tableView(table, viewFor: table.tableColumns.first, row: 0), "App checkbox row missing")
        let checkbox = try XCT(descendants(cell).compactMap { $0 as? NSButton }.first, "App checkbox missing")
        checkbox.performClick(nil)
        try require(Set(filter.stringValue.components(separatedBy: ", ")) == ["dev.example.manual", "com.sloopworks.droidally.fixture", "dev.example.checkbox"], "Using a checkbox discarded the manually entered package filter")
        mirror.performClick(nil)
        try require(apply.isEnabled && status.stringValue.contains("Sharing on") && peer.notificationRequests().isEmpty, "An unsaved switch changed or appeared to change the saved policy")
        await controller.loadInbox(force: true)
        macPermissionGranted = true
        await controller.showNotifications()
        try require(posted.count == 1, "The unapplied draft affected banner delivery")
        macPermissionGranted = false
        apply.performClick(nil)
        try await wait { status.stringValue.contains("Changes saved on the phone") }
        try require(peer.notificationRequests() == [false] && mirror.state == .off && !apply.isEnabled && macPermissionRequests == 0, "Applying phone settings did not confirm the exact choice independently of Mac permission")
        mirror.performClick(nil)
        peer.corruptNextNotificationReceipt()
        apply.performClick(nil)
        try await wait { status.stringValue.contains("Sharing off") && status.stringValue.contains("Couldn’t confirm the save") }
        try require(apply.isEnabled && mirror.state == .on && macPermissionRequests == 0, "Rejected receipt acquired applied state or lost the draft")
        edit("invalid package")
        try require(!apply.isEnabled && status.stringValue.contains("valid Android package names"), "Invalid package input had no recovery")
        edit("dev.example.pending")
        peer.setNotificationPolicy(enabled: true, packages: ["dev.example.phone"])
        apply.performClick(nil)
        try await wait { status.stringValue.contains("The phone changed") && discard.isEnabled }
        try require(!apply.isEnabled && filter.stringValue == "dev.example.pending", "A stale request overwrote newer phone settings or lost the user's draft")
        discard.performClick(nil)
        try require(filter.stringValue == "dev.example.phone" && mirror.state == .on && !apply.isEnabled, "Discard did not restore the newer saved policy")
        controller.hostWindowClosed()
        controller.setHostContext(window: host, activePage: .notifications, selectedSerial: serial)
        try await wait { mirror.isEnabled && filter.stringValue == "dev.example.phone" }
        let priorReads = peer.count("notification_policy_get")
        peer.delayNextNotificationRead(0.3)
        reload.performClick(nil)
        try await wait { peer.count("notification_policy_get") > priorReads }
        peer.setTrustID(UUID().uuidString.lowercased())
        peer.setNotificationPolicy(enabled: false, packages: ["dev.example.replacement"])
        try await adapter.refreshStatus()
        try await wait { mirror.isEnabled && filter.stringValue == "dev.example.replacement" }
        try await Task.sleep(nanoseconds: 400_000_000)
        try require(mirror.state == .off && filter.stringValue == "dev.example.replacement", "An old trust's delayed read crossed the replacement")
        peer.setConnected(false); try await adapter.refreshStatus()
        try require(!mirror.isEnabled && !apply.isEnabled && status.stringValue.contains("Reconnect"), "Offline editing had no recovery")
        peer.setConnected(true); peer.setNotificationPolicyAvailable(false); try await adapter.refreshStatus()
        try require(!mirror.isEnabled && !apply.isEnabled && status.stringValue.contains("Update Android Companion"), "An older companion allowed an unverified edit")
        try require(macPermissionRequests == 0, "Phone settings asked for macOS notification permission")
        let evidence = ["saved_policy_read": true, "checkbox_and_manual_merge": true, "draft_does_not_gate_banners": true, "exact_ack_only": true,
                        "conflict_recovers_without_overwrite": true, "reopen_reloads": true, "replacement_fence": true, "legacy_offline_guidance": true,
                        "no_mac_permission_request": true]
        try JSONEncoder().encode(evidence).write(to: output.appendingPathComponent("notification-policy-ui.json"))
    }
    @MainActor static func verifyMacNotificationPermission(output: URL) async throws {
        var snapshot = MacNotificationPermissionSnapshot(authorization: .denied)
        var readCount = 0, requestCount = 0, openCount = 0
        var opens = true, readFails = false, requestFails = false, denyOnFailure = false
        let pane = MacNotificationPermissionView(readSettings: {
            readCount += 1
            if readFails { throw BridgeError.message("Fixture read failure") }
            return snapshot
        }, requestAuthorization: {
            requestCount += 1
            if requestFails {
                if denyOnFailure { snapshot = .init(authorization: .denied) }
                throw BridgeError.message("Fixture authorization failure")
            }
            snapshot = .init(authorization: .authorized)
            return true
        }, openSettings: { openCount += 1; return opens })
        defer { pane.shutdown() }
        let fields = descendants(pane).compactMap { $0 as? NSTextField }
        let status = try XCT(fields.first { $0.accessibilityLabel() == "Mac notification permission status" }, "Mac status missing")
        let buttons = descendants(pane).compactMap { $0 as? NSButton }
        let check = try XCT(buttons.first { $0.title == "Check Mac Notification Permission" }, "Mac check missing")
        let allow = try XCT(buttons.first { $0.title == "Allow Mac Notifications…" }, "Mac request missing")
        let settings = try XCT(buttons.first { $0.title == "Open Mac Notification Settings…" }, "Mac settings missing")
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 350), styleMask: [.titled], backing: .buffered, defer: false)
        host.title = "Notification permission fixture"; host.contentView = NSView()
        host.contentView!.addSubview(pane); pane.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([pane.leadingAnchor.constraint(equalTo: host.contentView!.leadingAnchor, constant: 18), pane.trailingAnchor.constraint(equalTo: host.contentView!.trailingAnchor, constant: -18), pane.topAnchor.constraint(equalTo: host.contentView!.topAnchor, constant: 18)])
        host.orderFront(nil); defer { host.orderOut(nil) }
        pane.setActive(true)
        try await wait { status.stringValue.contains("Denied") }
        try require(allow.isHidden && requestCount == 0, "Viewing permission requested authorization or offered another denied prompt")
        check.performClick(nil)
        try require(status.stringValue == "Checking Mac notification permission…" && !check.isEnabled, "Checking has no immediate feedback")
        try await wait { check.isEnabled && status.stringValue.contains("Denied") }
        try require(status.stringValue.contains("Last checked:"), "Completed permission check lacks a visible receipt")
        try require(requestCount == 0, "Checking requested authorization")
        host.contentView!.layoutSubtreeIfNeeded()
        let statusFrame = status.convert(status.bounds, to: host.contentView), checkFrame = check.convert(check.bounds, to: host.contentView)
        print("Permission fixture geometry: content=\(host.contentView!.bounds), pane=\(pane.frame), status=\(statusFrame), check=\(checkFrame)")
        try require(statusFrame.minY >= checkFrame.maxY && host.contentView!.bounds.contains(statusFrame), "Permission result is not visible above its control at narrow width")
        settings.performClick(nil)
        try require(openCount == 1 && status.stringValue.contains("Opened System Settings") && requestCount == 0, "Settings did not provide directions or changed permission")
        snapshot = .init(authorization: .authorized, alerts: .disabled, style: .none)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApplication.shared)
        try await wait { status.stringValue.contains("banners and alerts are off") }
        try require(requestCount == 0, "Returning from Settings requested authorization")
        opens = false; settings.performClick(nil)
        try require(status.stringValue.contains("Couldn’t open") && status.stringValue.contains("manually"), "Settings open failure lacks recovery")
        readFails = true; check.performClick(nil)
        try await wait { check.isEnabled && status.stringValue.contains("Couldn’t check") }
        readFails = false; snapshot = .init(authorization: .notDetermined); check.performClick(nil)
        try await wait { !allow.isHidden && allow.isEnabled }
        try require(requestCount == 0, "Not-requested check prompted without explicit action")
        requestFails = true; allow.performClick(nil)
        try await wait { allow.isEnabled && status.stringValue.contains("Couldn’t request") }
        requestFails = false; allow.performClick(nil)
        try await wait { check.isEnabled && allow.isHidden && status.stringValue.contains("Mac notifications: Allowed.") }
        try require(requestCount == 2, "Explicit authorization action was not exactly once per click")
        snapshot = .init(authorization: .notDetermined); check.performClick(nil)
        try await wait { !allow.isHidden && allow.isEnabled }
        requestFails = true; denyOnFailure = true; allow.performClick(nil)
        try await wait { check.isEnabled && allow.isHidden && status.stringValue.contains("Denied") }
        for (authorization, expected) in [(UNAuthorizationStatus.provisional, "Delivered quietly")] {
            snapshot = .init(authorization: authorization); check.performClick(nil)
            try await wait { check.isEnabled && status.stringValue.contains(expected) }
        }
        let readsBeforeLeaving = readCount
        pane.setActive(false)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApplication.shared)
        await Task.yield()
        try require(readCount == readsBeforeLeaving, "Hidden permission pane performed an activation read")

        var pendingReads: [CheckedContinuation<MacNotificationPermissionSnapshot, Error>] = []
        let delayed = MacNotificationPermissionView(readSettings: {
            try await withCheckedThrowingContinuation { pendingReads.append($0) }
        }, openSettings: { false }, readTimeout: 80_000_000)
        defer { delayed.shutdown() }
        let delayedStatus = try XCT(descendants(delayed).compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Mac notification permission status" }, "Delayed status missing")
        let delayedCheck = try XCT(descendants(delayed).compactMap { $0 as? NSButton }.first { $0.title == check.title }, "Delayed check missing")
        delayed.setActive(true)
        try await wait { pendingReads.count == 1 && delayedStatus.stringValue.contains("timed out") }
        try require(delayedCheck.isEnabled, "Timed-out read cannot be retried")
        delayedCheck.performClick(nil); try await wait { pendingReads.count == 2 }
        pendingReads[1].resume(returning: .init(authorization: .denied))
        try await wait { delayedStatus.stringValue.contains("Denied") }
        pendingReads[0].resume(returning: .init(authorization: .authorized)); await Task.yield()
        try require(delayedStatus.stringValue.contains("Denied"), "Late timed-out read overwrote a newer result")
        delayedCheck.performClick(nil); try await wait { pendingReads.count == 3 }
        delayed.setActive(false)
        pendingReads[2].resume(returning: .init(authorization: .authorized)); await Task.yield()
        try require(!delayedStatus.stringValue.contains("Allowed"), "Closed pane accepted a late permission result")
        delayed.setActive(true); try await wait { pendingReads.count == 4 }
        delayed.shutdown()
        let stoppedStatus = delayedStatus.stringValue
        pendingReads[3].resume(returning: .init(authorization: .authorized)); await Task.yield()
        try require(delayedStatus.stringValue == stoppedStatus, "Shutdown accepted a late permission result")
        var permissionReply: CheckedContinuation<Bool, Error>?
        var authorizationReads = 0
        let pendingAuthorization = MacNotificationPermissionView(readSettings: {
            authorizationReads += 1; return .init(authorization: .notDetermined)
        }, requestAuthorization: {
            try await withCheckedThrowingContinuation { permissionReply = $0 }
        })
        defer { pendingAuthorization.shutdown() }
        let pendingAllow = try XCT(descendants(pendingAuthorization).compactMap { $0 as? NSButton }.first { $0.title == allow.title }, "Deferred Allow missing")
        pendingAuthorization.setActive(true); try await wait { !pendingAllow.isHidden }
        pendingAllow.performClick(nil); try await wait { permissionReply != nil }
        try require(!pendingAllow.isEnabled, "Pending system prompt allows a duplicate request")
        pendingAuthorization.setActive(false)
        permissionReply!.resume(returning: true); await Task.yield()
        pendingAuthorization.shutdown()
        try require(authorizationReads == 1, "Late authorization started a read after leaving the page")
        let evidence: [String: Any] = ["passed": true, "scope": "Shipping AppKit permission view with injected OS boundaries; no OS permission changed", "check_never_requests": true, "immediate_visible_feedback": true, "denied_has_settings_recovery": true, "settings_failure_recovery": true, "refresh_on_return": true, "allowed_without_banners": true, "explicit_authorization_only": true, "read_and_request_errors": true, "timeout_retry_and_stale_result_fences": true, "hidden_and_shutdown_fences": true, "late_authorization_fenced": true]
        try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("mac-notification-permission.json"))
    }
    static func XCT<T>(_ value: T?, _ message: String) throws -> T { guard let value else { throw BridgeError.message(message) }; return value }
}
