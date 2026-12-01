import AppKit
import DroidAllyCore
import DroidAllyStreaming

/// This executes shipping AppKit composition against an anonymous NSXPC peer.
/// It deliberately makes no claim about physical input, live Android video,
/// real notifications, Finder/Spotlight indexing, signing or distribution.
private final class UnifiedFixtureBroker: NSObject, NSXPCListenerDelegate, CompanionBrokerXPCProtocol {
    static let phones = ["ac147b36-e0b4-48fa-965c-c694a98ed5d0", "bc147b36-e0b4-48fa-965c-c694a98ed5d0"]
    static let trusts = ["9bf0e385-15bd-4d61-9650-26221a8af695", "8bf0e385-15bd-4d61-9650-26221a8af695"]
    private let lock = NSLock()
    private var connections: [NSXPCConnection] = []
    private var requests: [CompanionBrokerRequest] = []
    private var profiles = ["balanced", "battery"]
    private var notificationPackages: [[String]] = [[], []]
    private var paired = [true, true]
    private var online = [true, true]
    func setCompanion(_ index: Int, paired: Bool, online: Bool) {
        lock.lock(); defer { lock.unlock() }
        self.paired[index] = paired
        self.online[index] = online
    }
    func count(_ operation: String) -> Int { lock.lock(); defer { lock.unlock() }; return requests.filter { $0.operation == operation }.count }
    func last(_ operation: String) -> CompanionBrokerRequest? { lock.lock(); defer { lock.unlock() }; return requests.last { $0.operation == operation } }
    func operations() -> [String] { lock.lock(); defer { lock.unlock() }; return requests.map(\.operation) }
    private func notificationPolicy(for index: Int) -> [String: CompanionJSON] {
        let names = notificationPackages[index]
        let fields = [Self.trusts[index], "false"] + names
        return ["device_id": .string(Self.phones[index]), "trust_id": .string(Self.trusts[index]), "enabled": .bool(false),
                "packages": .array(names.map(CompanionJSON.string)), "revision": .string(CompanionClient.sha256(Data(fields.joined(separator: "\n").utf8))),
                "phone_sharing_enabled": .bool(true), "android_access_granted": .bool(false)]
    }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: CompanionBrokerXPCProtocol.self)
        connection.exportedObject = self; connection.resume()
        lock.lock(); connections.append(connection); lock.unlock(); return true
    }
    func exchange(_ bytes: Data, reply: @escaping (Data) -> Void) {
        lock.lock(); defer { lock.unlock() }
        do {
            let request = try JSONDecoder().decode(CompanionBrokerRequest.self, from: bytes)
            guard request.nonce == "unified-fixture" else { throw CompanionBoundaryError("unauthorized", "Fixture nonce mismatch") }
            requests.append(request)
            let payload = request.payload
            let index = Self.phones.firstIndex(of: payload["device_id"]?.string ?? "") ?? 0
            var data: [String: CompanionJSON] = [:]
            switch request.operation {
            case "status":
                data = ["devices": .array((0..<2).map { i in .object([
                    "device_id": .string(Self.phones[i]), "device_name": .string(i == 0 ? "QA Primary Phone With A Long Readable Name" : "QA Other Phone"),
                    "serial": .string(i == 0 ? "emulator-5580" : "emulator-5582"), "aliases": .array([.string(i == 0 ? "emulator-5580" : "emulator-5582")]),
                    "connected": .bool(online[i]), "paired": .bool(paired[i]), "profile": .string(profiles[i]), "trust_id": paired[i] ? .string(Self.trusts[i]) : .null,
                    "catalog_change_token": .string(i == 0 ? "ca147b36-e0b4-48fa-965c-c694a98ed5d0" : "da147b36-e0b4-48fa-965c-c694a98ed5d0"),
                    "capabilities": .array(["catalog", "share", "clipboard", "notifications", "notification_scope_v2", "profiles", "diagnostics", CompanionNotificationPolicy.capability].map(CompanionJSON.string))
                ]) }), "sessions": .array((0..<2).map { i in .object([
                    "session_id": .string(i == 0 ? "6803ee5e-496c-413e-ac22-e740b23043eb" : "7803ee5e-496c-413e-ac22-e740b23043eb"),
                    "device_id": .string(Self.phones[i]), "label": .string(i == 0 ? "Primary wrapper fixture" : "Other wrapper fixture"), "backend": .string("native"), "phase": .string("running")
                ]) })]
            case "connect":
                let serials = ["emulator-5580", "emulator-5582"]
                guard let selected = serials.firstIndex(of: payload["serial"]?.string ?? ""), paired[selected] else {
                    throw CompanionBoundaryError("missing_server_pin", "Fixture phone has no saved pairing")
                }
                online[selected] = true
                data = ["device_id": .string(Self.phones[selected]), "paired": .bool(true)]
            case "catalog":
                let start = Int(payload["cursor"]?.string ?? "0") ?? 0, end = min(start + 64, 1000)
                data = ["generation": .string("fixture-generation-\(index)"), "items": .array((start..<end).map { n in .object([
                    "package_name": .string("com.sloopworks.droidally.fixture.phone\(index).app\(n)"),
                    "label": .string(n == 17 ? "Distinct Unified Search \(index)" : "Phone \(index) Android App \(n)"), "launchable": .bool(true), "export_to_mac": .bool(false)
                ]) }), "next_cursor": end < 1000 ? .string(String(end)) : .null]
            case "export_selection_get": data = ["selection": .object([:])]
            case "inbox_list":
                data = ["items": .array([.object(["id": .string("d39a1ccc-7d17-4839-a17e-671b18e6ea93"), "device_id": .string(Self.phones[index]), "kind": .string("share_text"), "payload": .object(["text": .string("Received fixture phone \(index)")])]), .object(["id": .string("9444cc0e-bd58-44bc-aa6c-7c23a05b7c85"), "device_id": .string(Self.phones[index]), "trust_id": .string(Self.trusts[index]), "kind": .string("notification_posted"), "payload": .object(["title": .string("Fixture notification \(index)"), "text": .string("In-app fixture only"), "can_reply": .bool(false), "notification_key": .string("fixture-key"), "action_id": .string("fixture-action")])])])]
            case "profile_set": profiles[index] = payload["profile"]?.string ?? "balanced"; data = ["status": .string("accepted")]
            case "notification_policy_get", "notification_preferences", "notification_dismiss":
                guard payload["expected_trust_id"]?.string == Self.trusts[index] else { throw CompanionBoundaryError("trust_superseded", "Exact fixture trust required") }
                if request.operation == "notification_policy_get" { data = notificationPolicy(for: index) }
                else if request.operation == "notification_preferences" {
                    guard let draft = payload["payload"]?.object, draft["enabled"]?.bool == false,
                          draft["expected_revision"] == notificationPolicy(for: index)["revision"] else {
                        throw CompanionBoundaryError("notification_policy_changed", "Compare the live fixture policy before applying edits")
                    }
                    notificationPackages[index] = draft["packages"]?.array?.compactMap(\.string).sorted() ?? []
                    data = ["status": .string("applied"), "request_id": .string(request.requestID.uuidString), "result": .object(notificationPolicy(for: index))]
                } else { data = ["status": .string("applied")] }
            case "host_command", "share_send": data = ["status": .string("accepted")]
            case "command_status": data = ["status": .string("applied"), "result": .object(["phase": .string("fixture_effect")])]
            case "trust_list": data = ["items": .array([.object(["trust_id": .string(Self.trusts[index]), "mac_name": .string("Fixture Mac")])])]
            case "diagnostics": data = ["connected": .bool(true), "battery_percent": .number(75)]
            default: break
            }
            reply(try JSONEncoder().encode(CompanionBrokerReply(requestID: request.requestID, data: data)))
        } catch {
            let id = (try? JSONDecoder().decode(CompanionBrokerRequest.self, from: bytes).requestID) ?? UUID()
            reply((try? JSONEncoder().encode(CompanionBrokerReply(requestID: id, error: error as? CompanionBoundaryError ?? .init("fixture_error", "Fixture failed")))) ?? Data())
        }
    }
}

@main struct VerifyUnifiedDesktop {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.regular); NSApplication.shared.finishLaunching()
        Task { @MainActor in
            do { try await run(); print("PASS: unified desktop isolated AppKit fixture (not live-device acceptance)"); fflush(stdout); exit(0) }
            catch { fputs("FAIL: unified desktop \(error)\n", stderr); exit(1) }
        }
        NSApplication.shared.run()
    }
    static func require(_ value: Bool, _ message: String) throws { if !value { throw BridgeError.message(message) } }
    static func unwrap<T>(_ value: T?, _ message: String) throws -> T { guard let value else { throw BridgeError.message(message) }; return value }
    @MainActor static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    @MainActor static func visible(_ view: NSView) -> [NSView] { descendants(view).filter { !$0.isHiddenOrHasHiddenAncestor } }
    @MainActor static func button(_ title: String, in view: NSView) throws -> NSButton {
        try unwrap(visible(view).compactMap { $0 as? NSButton }.first { $0.title == title }, "Missing visible action: \(title)")
    }
    @MainActor static func actionResult(in root: NSView) -> String {
        visible(root).compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Companion action result" }?.stringValue ?? ""
    }
    @MainActor static func notificationResult(in root: NSView) -> String {
        visible(root).compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Saved phone notification settings" }?.stringValue ?? ""
    }
    @MainActor static func setupPrimary(in view: NSView) -> NSButton? {
        visible(view).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "devices.setup.primary" }
    }
    @MainActor static func setupInstructions(in view: NSView) -> String {
        visible(view).compactMap { $0 as? NSTextField }.first { $0.accessibilityIdentifier() == "devices.setup.instructions" }?.stringValue ?? ""
    }
    @MainActor static func sendKey(_ window: NSWindow, _ keyCode: UInt16, _ characters: String,
                                   modifiers: NSEvent.ModifierFlags = []) throws {
        let event = try unwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                               timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil,
                                               characters: characters, charactersIgnoringModifiers: characters,
                                               isARepeat: false, keyCode: keyCode), "Could not create fixture key event")
        window.sendEvent(event)
    }
    @MainActor static func focusedView(in window: NSWindow) -> NSView? {
        if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
            return editor.delegate as? NSView
        }
        return window.firstResponder as? NSView
    }
    @MainActor static func activateWithSpace(_ button: NSButton, in window: NSWindow) throws {
        try require(button.isEnabled && window.makeFirstResponder(button) && focusedView(in: window) === button,
                    "Could not focus \(button.title) for keyboard activation")
        try sendKey(window, 49, " ")
    }
    @MainActor static func keyLoop(from first: NSView) -> [NSView] {
        var views = [first]
        var visited: Set<ObjectIdentifier> = [ObjectIdentifier(first)]
        while let next = views.last?.nextKeyView, visited.insert(ObjectIdentifier(next)).inserted {
            views.append(next)
        }
        return views
    }
    @MainActor static func workspaceGroup(_ section: DesktopWorkspaceSection, in root: NSView) throws -> NSView {
        try unwrap(visible(root).first { $0.isAccessibilityElement() && $0.accessibilityRole() == .group && $0.accessibilityLabel() == section.title }, "Missing accessible workspace group for \(section.title)")
    }
    @MainActor static func wait(_ message: String, _ condition: () -> Bool) async throws {
        for _ in 0..<400 { if condition() { return }; try await Task.sleep(for: .milliseconds(20)) }
        throw BridgeError.message("Timed out: \(message)")
    }
    @MainActor static func capture(_ view: NSView, to url: URL) throws {
        view.layoutSubtreeIfNeeded(); descendants(view).forEach { $0.needsDisplay = true }; view.displayIfNeeded()
        let bitmap = try unwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds), "No AppKit bitmap")
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try unwrap(bitmap.representation(using: .png, properties: [:]), "Cannot encode capture").write(to: url)
    }
    @MainActor static func assertReachable(_ view: NSView, in root: NSView, context: String) throws -> [String: Any] {
        root.layoutSubtreeIfNeeded()
        var targets: [(view: NSView, document: NSView)] = []
        var target = view
        while let scroll = target.enclosingScrollView, let document = scroll.documentView {
            targets.append((target, document))
            target = scroll
        }
        // Scrolling a table's document won't reveal its enclosing scroll view.
        for (view, document) in targets.reversed() {
            let anchor = NSRect(x: view.bounds.minX, y: view.bounds.minY,
                                width: min(40, view.bounds.width), height: min(24, view.bounds.height))
            document.scrollToVisible(view.convert(anchor, to: document))
        }
        root.layoutSubtreeIfNeeded()
        let frame = view.convert(view.bounds, to: root), exposed = view.visibleRect
        try require(!view.isHiddenOrHasHiddenAncestor && frame.width > 0 && frame.height > 0 && exposed.width > 0 && exposed.height > 0, "Unreachable control \(context): \(view.accessibilityLabel() ?? view.identifier?.rawValue ?? String(describing: type(of: view)))")
        try require(frame.minX >= -1 && frame.maxX <= root.bounds.maxX + 1, "Horizontal clipping \(context): \(frame)")
        return ["label": view.accessibilityLabel() ?? (view as? NSButton)?.title ?? String(describing: type(of: view)), "frame": [frame.minX, frame.minY, frame.width, frame.height]]
    }
    @MainActor static func run() async throws {
        let scope = try unwrap(CompanionQAScope.current, "Refusing fixture without explicit private CompanionQAScope")
        try require(scope.serial == "emulator-5580" && DroidAllyPreferences.defaultURL == scope.preferencesURL, "Fixture storage not isolated")
        let defaults = UserDefaults(suiteName: "com.sloopworks.droidally.qa.\(scope.serviceSuffix)")!
        defer {
            defaults.removePersistentDomain(forName: "com.sloopworks.droidally.qa.\(scope.serviceSuffix)")
            UserDefaults(suiteName: "com.sloopworks.droidally.desktop.qa.\(scope.serviceSuffix)")?.removePersistentDomain(forName: "com.sloopworks.droidally.desktop.qa.\(scope.serviceSuffix)")
        }
        try DroidAllyPreferences.update { $0.bulkWrapperOnboardingEnabled = false; $0.screenOffDeviceSerials = ["emulator-5582"]; $0.deviceAudioRoutes = ["emulator-5580": .phone, "emulator-5582": .macAndPhone] }
        let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DROIDALLY_GUI_EVIDENCE"] ?? "verification/unified-desktop/fixture")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let fixtureADB = scope.root.appendingPathComponent("devices-fixture-adb")
        let fixtureAPKMarker = fixtureADB.appendingPathExtension("installed")
        let fixtureADBCalls = fixtureADB.appendingPathExtension("calls")
        let fixtureADBScript = """
        #!/bin/sh
        printf '%s\\n' "$*" >> "$0.calls"
        case "$*" in
          "devices -l") printf 'List of devices attached\\n' ;;
          "-s emulator-5580 shell cmd package list packages --user current com.sloopworks.droidally")
            if [ -f "$0.installed" ]; then printf 'package:com.sloopworks.droidally\\n'; fi ;;
          "-s emulator-5580 shell am start -W --user current -n com.sloopworks.droidally/.MainActivity")
            if [ ! -f "$0.installed" ]; then exit 1; fi
            printf 'Status: ok\\n' ;;
          *) exit 1 ;;
        esac
        """
        try fixtureADBScript.write(to: fixtureADB, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixtureADB.path)
        setenv("DROIDALLY_ADB", fixtureADB.path, 1)
        let peer = UnifiedFixtureBroker(), listener = NSXPCListener.anonymous(); listener.delegate = peer; listener.resume(); defer { listener.invalidate() }
        let launcher = LauncherController(); launcher.onboardingPending = true; launcher.timer?.invalidate(); launcher.pending = []
        try require(launcher.toolchain.adb == fixtureADB.path, "Device setup fixture failed to isolate ADB")
        let manifest = """
        {"version":"1.14.2","architecture":"arm64","minimum_macos":"26.0","size_bytes":1024,
        "sha256":"\(String(repeating: "a", count: 64))","signing":"ad_hoc_not_notarized",
        "download_url":"https://github.com/SloopWorks/DroidBridge/releases/download/v1.14.2/DroidAlly-1.14.2-arm64.dmg",
        "release_url":"https://github.com/SloopWorks/DroidBridge/releases/tag/v1.14.2"}
        """
        var releaseAttempts = 0
        let adapter = CompanionDesktopAdapter(launcher: launcher, broker: CompanionBrokerIPCClient(endpoint: listener.endpoint, nonce: "unified-fixture"), fetchRelease: {
            releaseAttempts += 1
            if releaseAttempts == 1 { throw CompanionBoundaryError("release_metadata_unavailable", "Fixture has no current release") }
            return try CompanionReleaseMetadata.decode(Data(manifest.utf8))
        }); launcher.companion = adapter
        let window = try unwrap(launcher.window, "Main window missing"), content = try unwrap(launcher.window?.contentView, "Main content missing")
        try require(launcher.persistenceURL == scope.sessionsURL, "Session persistence escaped private fixture root")
        let primary = AndroidDevice(serial: "emulator-5580", model: "QA Primary Phone With A Long Readable Name")
        let other = AndroidDevice(serial: "emulator-5582", model: "QA Other Phone")
        launcher.devices = [primary, other]; launcher.readySerials = [primary.serial, other.serial]
        launcher.devicePicker.removeAllItems(); launcher.devicePicker.addItems(withTitles: [primary.model, other.model]); launcher.devicePicker.selectItem(at: 0)
        launcher.showWorkspace(.apps); window.orderFrontRegardless(); try await adapter.refreshStatus()
        try await wait("primary catalog") { launcher.applications.count == 1000 && launcher.appsDeviceSerial == primary.serial }
        let primaryIntent = SessionDescriptor(device: primary, application: AndroidApplication(packageName: "com.sloopworks.droidally.fixture.restore0", name: "Restore primary"), configuration: SessionConfiguration(backend: .native))
        let otherIntent = SessionDescriptor(device: other, application: AndroidApplication(packageName: "com.sloopworks.droidally.fixture.restore1", name: "Restore other"), configuration: SessionConfiguration(backend: .native))
        launcher.pending = [primaryIntent, otherIntent]
        try require(launcher.restorableSessions.map(\.id) == [primaryIntent.id], "Restore includes another phone's saved intent")
        launcher.devicePicker.selectItem(at: -1)
        try require(Set(launcher.restorableSessions.map(\.id)) == [primaryIntent.id, otherIntent.id], "No-selection Restore lost saved intents")
        launcher.devicePicker.selectItem(at: 0)
        let search = launcher.search, table = launcher.table
        search.stringValue = "dIsTiNcT uNiFiEd"; launcher.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        try require(launcher.filtered.count == 1 && launcher.filtered[0].packageName == "com.sloopworks.droidally.fixture.phone0.app17", "Unified label search failed")
        search.stringValue = "com.sloopworks.droidally.fixture.phone0.app42"; launcher.filterApps()
        try require(!launcher.filtered.isEmpty && launcher.filtered.allSatisfy { $0.packageName.contains(search.stringValue) } && launcher.filtered.contains { $0.packageName == "com.sloopworks.droidally.fixture.phone0.app42" }, "Unified package substring search failed")
        search.stringValue = "Distinct Unified"; launcher.filterApps(); table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let selection = launcher.selectedApp?.packageName
        let sections: [DesktopWorkspaceSection] = [.apps, .sessions, .handoff, .notifications, .devices, .deviceSettings, .diagnostics, .delivery]
        let sectionNames = ["apps", "sessions", "handoff", "notifications", "devices", "deviceSettings", "diagnostics", "delivery"]
        let expectedActions: [[String]] = [[], ["Refresh Sessions", "Stop"], ["Send Text", "Send Web Link", "Send Clipboard", "Send File…", "Cancel Transfer", "Refresh Inbox", "Clear Inbox…", "Retry File Confirmation", "Reveal Saved File"], ["Mirror permitted phone notifications", "Check Mac Notification Permission", "Apply Notification Settings", "Reload Saved Settings"], ["Browse Android Apps", "Connect over Wi-Fi…", "Install / Update Android Companion", "Open Android Companion", "Disconnect Companion", "Forget Pairing on This Mac…", "Refresh Trusted Macs"], ["Apply to New App Windows", "Refresh Battery, Thermal and Network Status"], ["Refresh Diagnostics", "Export Report…"], ["Official Releases…", "Refresh Release Details", "Download Installer…", "Copy Download Link"]]
        let navigation = try unwrap(visible(content).compactMap { $0 as? NSTableView }.first { $0.accessibilityLabel() == "Workspace sections" }, "Workspace navigation table missing")
        launcher.showWorkspace(.sessions)
        try require(window.makeFirstResponder(navigation), "Could not focus the native workspace navigation table")
        try sendKey(window, 126, String(UnicodeScalar(NSUpArrowFunctionKey)!))
        print("Sidebar Up from Sessions: route=\(launcher.launcherUI?.currentSection.rawValue ?? "missing"), sidebarFocus=\(focusedView(in: window) === navigation), allControls=\(NSApp.isFullKeyboardAccessEnabled)")
        try require(launcher.launcherUI?.currentSection == .apps && focusedView(in: window) === navigation,
                    "Moving to Apps with the sidebar arrow key stole focus from the sidebar")
        try sendKey(window, 125, String(UnicodeScalar(NSDownArrowFunctionKey)!))
        try require(launcher.launcherUI?.currentSection == .sessions && focusedView(in: window) === navigation,
                    "Continuing from Apps with the sidebar arrow key no longer navigated")
        launcher.showWorkspace(.apps)
        try require(focusedView(in: window) === search, "Opening Apps directly did not focus search")
        try sendKey(window, 48, "\t")
        try require(focusedView(in: window) === table, "Tab did not advance from Apps search to results")
        try sendKey(window, 48, "\u{19}", modifiers: .shift)
        try require(focusedView(in: window) === search, "Shift-Tab did not return from the results to search")
        print("Keyboard verification: sidebar Up and Down retained focus; Apps Tab and Shift-Tab moved between search and results")

        var keyboardRoutes: [String: String] = [:]
        let keyboardActions = ["Launch App", "Restore Previous Sessions", "Send Text", "Check Mac Notification Permission", "Browse Android Apps", "Apply to New App Windows", "Refresh Diagnostics", "Refresh Release Details"]
        for (section, title) in zip(sections, keyboardActions) {
            launcher.showWorkspace(section)
            content.layoutSubtreeIfNeeded()
            if section == .notifications {
                try await wait("saved notification settings for keyboard navigation") { notificationResult(in: content).contains("Saved on phone") }
            }
            let group = try workspaceGroup(section, in: content)
            try require(group.accessibilityChildren()?.isEmpty == false, "Accessible workspace group hid its contents in \(section.title)")
            let action = try button(title, in: group)
            try await wait("enabled keyboard action in \(section.title)") { action.isEnabled }
            try require(action.isEnabled && action.target != nil && action.action != nil, "Primary keyboard action unavailable in \(section.title)")
            try require(window.makeFirstResponder(navigation), "Could not focus the sidebar in \(section.title)")
            // Tab asks AppKit to calculate its key-view loop. When the host is
            // set to text boxes and lists, buttons are still linked in the loop.
            try sendKey(window, 48, "\t")
            let linked = keyLoop(from: navigation)
            try require(linked.contains { $0 === action }, "Primary action missing from native key loop in \(section.title)")
            try require(linked.allSatisfy { $0.window === window }, "Native key loop retained a detached view in \(section.title)")
            if NSApp.isFullKeyboardAccessEnabled {
                try require(action.canBecomeKeyView, "Enabled action cannot be tabbed to in \(section.title)")
            }
            keyboardRoutes[section.rawValue] = title
        }
        launcher.showWorkspace(.handoff)
        let handoffEditor = try unwrap(visible(content).compactMap { $0 as? NSTextView }.first { $0.accessibilityLabel() == "Text or web link to share with phone" }, "Handoff editor missing for keyboard verification")
        try require(window.makeFirstResponder(handoffEditor), "Handoff draft is not keyboard-focusable")
        handoffEditor.string = "Keyboard fixture draft"
        handoffEditor.setSelectedRange(NSRange(location: 2, length: 4))
        launcher.showWorkspace(.handoff)
        try require(focusedView(in: window) === handoffEditor && handoffEditor.selectedRange() == NSRange(location: 2, length: 4),
                    "Reopening the active pane stole focus or changed the draft selection")
        try sendKey(window, 48, "\t", modifiers: .control)
        try require(focusedView(in: window) !== handoffEditor && handoffEditor.string == "Keyboard fixture draft", "Control-Tab did not leave the Handoff editor with its draft intact")
        let split = try unwrap(window.contentViewController as? NSSplitViewController, "Native workspace split controller missing")
        let sidebar = try unwrap(split.splitViewItems.first, "Native sidebar split item missing")
        sidebar.isCollapsed = true
        launcher.showWorkspace(.apps)
        launcher.showWorkspace(.handoff)
        let handoffGroup = try workspaceGroup(.handoff, in: content)
        try require(focusedView(in: window)?.isDescendant(of: handoffGroup) == true,
                    "Opening a pane with the sidebar hidden left focus outside its controls")
        sidebar.isCollapsed = false
        print("Keyboard verification: eight named workspace groups and their primary native key views; Control-Tab kept the draft; collapsed sidebar retained a pane focus")
        let appearances: [NSAppearance.Name] = [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]
        var cases: [[String: Any]] = []
        let minimum = window.contentMinSize
        for appearance in appearances {
            window.appearance = try unwrap(NSAppearance(named: appearance), "Missing AppKit appearance \(appearance.rawValue)")
            for size in [NSSize(width: 1160, height: 780), minimum] {
                window.setContentSize(size)
                for (index, section) in sections.enumerated() {
                    launcher.showWorkspace(section); content.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(60))
                    if section == .notifications {
                        try await wait("saved notification settings") { notificationResult(in: content).contains("Saved on phone") }
                    }
                    try require(launcher.window === window && launcher.launcherUI?.currentSection == section, "Route changed host or destination: \(sectionNames[index])")
                    try require(!NSApp.windows.contains { $0.title == "DroidAlly Companion" }, "Production route allocated standalone Companion window")
                    try require(launcher.search === search && launcher.table === table && search.stringValue == "Distinct Unified" && launcher.selectedApp?.packageName == selection, "Route lost unified catalog/search/selection")
                    for title in expectedActions[index] {
                        let action = try button(title, in: content)
                        try require(action.target != nil && action.action != nil, "Disconnected action: \(title)")
                    }
                    if section == .apps {
                        try require(visible(content).compactMap { $0 as? NSSearchField }.count == 1, "Apps route has competing catalog searches")
                        try require(visible(content).contains { $0 === table }, "Apps route lost shipping app table")
                    } else { try require(!visible(content).contains { $0 === search }, "App search remains active outside Apps") }
                    var controls: [[String: Any]] = []
                    for control in visible(content).filter({ $0 is NSButton || $0 is NSPopUpButton || $0 is NSSearchField || $0 is NSTableView || $0 is NSTextView || ($0 as? NSTextField)?.isEditable == true }) {
                        controls.append(try assertReachable(control, in: content, context: "\(sectionNames[index]) \(appearance.rawValue) \(size)"))
                    }
                    let chrome = try unwrap(content.superview, "Native window chrome missing")
                    controls.append(try assertReachable(launcher.devicePicker, in: chrome, context: "Toolbar selected device"))
                    let tag = "\(appearance.rawValue)-\(Int(size.width))x\(Int(size.height))-\(sectionNames[index])"
                    for scroll in visible(content).compactMap({ $0 as? NSScrollView }) { scroll.documentView?.scrollToVisible(NSRect(x: 0, y: 0, width: 1, height: 1)) }
                    try capture(content, to: output.appendingPathComponent(tag + ".png"))
                    cases.append(["section": sectionNames[index], "appearance": appearance.rawValue, "size": [size.width, size.height], "controls": controls])
                }
            }
        }
        // Use the real sidebar table selection path as well as the route API.
        try require(navigation.numberOfRows >= 5, "Primary workspace destinations missing")
        for row in 0..<navigation.numberOfRows {
            navigation.scrollRowToVisible(row)
            try require(navigation.rect(ofRow: row).intersects(navigation.visibleRect), "Sidebar destination unreachable: \(row)")
        }
        navigation.selectRowIndexes(IndexSet(integer: 4), byExtendingSelection: false)
        try require(launcher.launcherUI?.currentSection == .devices && launcher.window === window, "Sidebar selection did not route inside the existing host")
        func showTransport(_ devices: [AndroidDevice], selected: Int = 0, ready: Set<String> = []) {
            launcher.devices = devices; launcher.readySerials = ready
            launcher.devicePicker.removeAllItems(); launcher.devicePicker.addItems(withTitles: devices.map(\.model))
            launcher.devicePicker.selectItem(at: selected); launcher.updateLauncherPresentation()
            adapter.windowController?.refreshState()
        }
        var setupResults: [String: String] = [:]
        func recordSetup(_ state: String, expectedTitle: String, instruction: String) throws {
            let action = try unwrap(setupPrimary(in: content), "Primary setup action missing for \(state)")
            try require(action.title == expectedTitle && action.isEnabled && action.target != nil && action.action != nil, "Wrong primary setup action for \(state): \(action.title)")
            let guidance = setupInstructions(in: content)
            try require(guidance.contains(instruction), "Missing recovery steps for \(state): \(guidance)")
            setupResults[state] = action.title
            _ = try assertReachable(action, in: content, context: "Device setup \(state)")
        }
        showTransport([], selected: -1)
        try recordSetup("no_device", expectedTitle: "Refresh Devices", instruction: "USB data cable")
        try require((try? button("Pair Companion…", in: content)) == nil, "Pairing must stay out of unconnected setup")
        try activateWithSpace(button("Refresh Devices", in: content), in: window)
        try await wait("device refresh dispatch") { !launcher.refreshing && (try? String(contentsOf: fixtureADBCalls, encoding: .utf8).contains("devices -l")) == true }
        showTransport([primary, other], selected: -1)
        try recordSetup("no_selection", expectedTitle: "Choose Android Device…", instruction: "Select the phone")
        showTransport([AndroidDevice(serial: primary.serial, model: primary.model, state: "unauthorized"), other])
        try recordSetup("unauthorized", expectedTitle: "Refresh Devices", instruction: "tap Allow")
        showTransport([AndroidDevice(serial: primary.serial, model: primary.model, state: "offline"), other])
        try recordSetup("offline_transport", expectedTitle: "Refresh Devices", instruction: "Wireless debugging")
        showTransport([primary, other])
        try recordSetup("android_starting", expectedTitle: "Refresh Devices", instruction: "finishes starting")

        peer.setCompanion(0, paired: false, online: false); peer.setCompanion(1, paired: true, online: false)
        try await adapter.refreshStatus()
        showTransport([primary, other], ready: [primary.serial, other.serial])
        try await wait("missing Android companion") { setupPrimary(in: content)?.title == "Install / Update Android Companion" }
        try recordSetup("missing_companion", expectedTitle: "Install / Update Android Companion", instruction: "You can already launch")
        try button("Install / Update Android Companion", in: content).performClick(nil)
        try await wait("unbundled companion guidance") { actionResult(in: content).contains("Install the complete Mac app release") }
        try "".write(to: fixtureAPKMarker, atomically: true, encoding: .utf8)
        // Re-enter the page after simulating an installation on the phone.
        launcher.showWorkspace(.apps); launcher.showWorkspace(.devices)
        try await wait("installed Android companion") { setupPrimary(in: content)?.title == "Open Android Companion" }
        try recordSetup("installed_companion", expectedTitle: "Open Android Companion", instruction: "Pair a new Mac")

        launcher.showWorkspace(.deviceSettings)
        let refreshHealth = try button("Refresh Battery, Thermal and Network Status", in: content)
        try require(!refreshHealth.isEnabled && refreshHealth.accessibilityHelp()?.contains("Pair your Android phone in Devices") == true, "Unpaired device health refresh must explain how to enable it")
        let healthLabels = visible(content).compactMap { ($0 as? NSTextField)?.stringValue }
        try require(!healthLabels.contains { $0.contains("Refresh to request") }, "Device health asks users to click a disabled action")
        launcher.showWorkspace(.notifications)
        try require(notificationResult(in: content).contains("Pair the phone in Devices"), "Unpaired notification settings must direct users to pairing")
        let notificationLabels = visible(content).compactMap { ($0 as? NSTextField)?.stringValue }
        try require(notificationLabels.contains("No mirrored notifications.") && !notificationLabels.contains { $0.contains("Enable permissions and mirroring on the phone") }, "The notification inbox gives steps that depend on a pairing it does not have")
        launcher.showWorkspace(.devices)
        try await wait("resume setup after checking unpaired workspace") { setupPrimary(in: content)?.title == "Open Android Companion" }

        let savedPicker = try unwrap(visible(content).compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "Saved phone pairing to manage" }, "Saved pairing selector missing")
        let otherPairing = try unwrap(savedPicker.itemArray.first { $0.representedObject as? String == UnifiedFixtureBroker.phones[1] }, "Offline saved pairing missing")
        savedPicker.select(otherPairing)
        let pickerAction = try unwrap(savedPicker.action, "Saved pairing selector has no action")
        try require(NSApp.sendAction(pickerAction, to: savedPicker.target, from: savedPicker), "Saved pairing selector did not dispatch")
        let forget = try button("Forget Pairing on This Mac…", in: content)
        let refreshTrusts = try button("Refresh Trusted Macs", in: content)
        try require(forget.isEnabled && !refreshTrusts.isEnabled, "Offline pairing must allow local forget and require reconnection to read remote trust")
        try require(peer.count("trust_list") == 0 && peer.count("connect") == 0, "Saved selection initiated a phone action")
        try button("Open Android Companion", in: content).performClick(nil)
        try await wait("Open Android Companion receipt") { setupPrimary(in: content)?.title == "Pair Companion…" }
        try recordSetup("open_companion", expectedTitle: "Pair Companion…", instruction: "Start connection service")
        let calls = try String(contentsOf: fixtureADBCalls, encoding: .utf8)
        try require(calls.contains("-s emulator-5580 shell am start -W") && !calls.contains("-s emulator-5582 shell am start"), "Saved pairing selection redirected the Open Android Companion action")
        let pair = try button("Pair Companion…", in: content)
        pair.performClick(nil)
        let scanner = try unwrap(NSApp.windows.first { $0.title == "Pair Android Companion" && $0.isVisible }, "An authorized phone must open the scanner")
        let scannerContent = try unwrap(scanner.contentView, "Pairing scanner has no content")
        let scannerStatus = try unwrap(descendants(scannerContent).compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Pairing scanner status" }, "Pairing scanner has no status")
        launcher.devicePicker.selectItem(at: -1)
        launcher.updateLauncherPresentation()
        try require(scanner.isVisible && scannerStatus.stringValue.contains("USB debugging enabled"), "Transport loss must keep the scanner visible with recovery instructions")
        launcher.devicePicker.selectItem(at: 1)
        launcher.updateLauncherPresentation()
        try require(scanner.isVisible && scannerStatus.stringValue.contains("original phone"), "Pairing must remain tied to the original phone")
        launcher.devicePicker.selectItem(at: 0)
        launcher.updateLauncherPresentation()
        try require(scanner.isVisible && scannerStatus.stringValue.contains("Scan with Camera"), "Original phone reconnect must resume the same scanner")
        try await wait("Pair Companion alternative") { (try? button("Pair Companion…", in: content).isEnabled) == true }
        try button("Pair Companion…", in: content).performClick(nil)
        try require(NSApp.windows.filter { $0.title == "Pair Android Companion" && $0.isVisible } == [scanner], "Repeated Pair click must reuse the visible scanner")
        scanner.close()

        peer.setCompanion(0, paired: true, online: false)
        try await adapter.refreshStatus()
        try await wait("saved disconnected pairing") { setupPrimary(in: content)?.title == "Connect Companion" }
        try recordSetup("saved_disconnected", expectedTitle: "Connect Companion", instruction: "saved pairing")
        try require((try? button("Retry", in: content)) == nil, "An independent Retry duplicates Connect Companion")
        launcher.showWorkspace(.deviceSettings)
        try require(!refreshHealth.isEnabled && refreshHealth.accessibilityHelp()?.contains("reconnect it in Devices") == true, "Disconnected device health refresh must explain how to reconnect")
        launcher.showWorkspace(.devices)
        try await wait("resume setup after checking disconnected device health") { setupPrimary(in: content)?.title == "Connect Companion" }
        try button("Connect Companion", in: content).performClick(nil)
        try await wait("saved connection receipt") { peer.count("connect") == 1 && actionResult(in: content).contains("Authenticated companion connected") }
        try require(peer.last("connect")?.payload["serial"]?.string == primary.serial, "Reconnect must use the setup device")
        try recordSetup("saved_connected", expectedTitle: "Browse Android Apps", instruction: "Handoff")
        try button("Browse Android Apps", in: content).performClick(nil)
        try require(launcher.launcherUI?.currentSection == .apps, "Browse Android Apps did not navigate to Apps")
        peer.setCompanion(1, paired: true, online: true)
        try await adapter.refreshStatus()

        // Action receipts prove the retained controls still dispatch to the exact selected phone.
        launcher.showWorkspace(.handoff)
        let outgoing = try unwrap(visible(content).compactMap { $0 as? NSTextView }.first { $0.accessibilityLabel() == "Text or web link to share with phone" }, "Handoff editor missing")
        outgoing.string = "Isolated unified desktop fixture text"
        try activateWithSpace(button("Send Text", in: content), in: window)
        try await wait("handoff receipt") { peer.count("share_send") == 1 && actionResult(in: content).contains("Phone receipt:") }
        try require(peer.last("share_send")?.payload["device_id"]?.string == UnifiedFixtureBroker.phones[0], "Handoff targeted wrong phone")
        launcher.showWorkspace(.sessions); try activateWithSpace(button("Stop", in: content), in: window)
        try await wait("stop receipt") { peer.count("host_command") == 1 && peer.count("command_status") > 0 && actionResult(in: content).contains("Applied") }
        try require(peer.last("host_command")?.payload["device_id"]?.string == UnifiedFixtureBroker.phones[0] && peer.last("host_command")?.payload["payload"]?.object?["session_id"]?.string == "6803ee5e-496c-413e-ac22-e740b23043eb", "Stop lost exact owner scope")
        launcher.showWorkspace(.deviceSettings)
        try require(refreshHealth.isEnabled && refreshHealth.accessibilityHelp() == nil, "An online paired device should offer an enabled health refresh")
        print("PASS Health refresh and notification inbox guide unpaired and disconnected users to the available recovery action")
        let profile = try unwrap(visible(content).compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "Companion performance profile" }, "Device profile missing")
        profile.selectItem(at: 1); try button("Apply to New App Windows", in: content).performClick(nil)
        try await wait("profile receipt") { peer.count("profile_set") == 1 && actionResult(in: content).contains("New app windows only") }
        try require(peer.last("profile_set")?.payload["device_id"]?.string == UnifiedFixtureBroker.phones[0], "Profile targeted wrong phone")
        launcher.showWorkspace(.notifications)
        try await wait("primary phone notification settings") { notificationResult(in: content).contains("Saved on phone") }
        let filters = try unwrap(visible(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Advanced notification package allowlist" }, "Notification filters missing")
        filters.stringValue = "com.sloopworks.droidally.fixture.phone0.app17"
        // Mirroring stays off: no system authorization prompt or OS notification is allowed.
        let mirror = try button("Mirror permitted phone notifications", in: content); mirror.state = .off
        adapter.windowController?.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: filters))
        try activateWithSpace(button("Apply Notification Settings", in: content), in: window)
        try await wait("notification policy receipt") { peer.count("notification_preferences") == 1 && notificationResult(in: content).contains("Changes saved on the phone") }
        try require(peer.last("notification_preferences")?.payload["device_id"]?.string == UnifiedFixtureBroker.phones[0] && peer.last("notification_preferences")?.payload["expected_trust_id"]?.string == UnifiedFixtureBroker.trusts[0], "Notifications lost selected phone/trust scope")
        let responder = window.firstResponder
        let catalogReads = peer.count("catalog")
        for _ in 0..<3 { try await adapter.refreshStatus(); launcher.updateLauncherPresentation() }
        try require(filters.stringValue == "com.sloopworks.droidally.fixture.phone0.app17" && window.firstResponder === responder, "Unchanged polling replaced notification filter/focus")
        launcher.showWorkspace(.handoff)
        try require(outgoing.string == "Isolated unified desktop fixture text", "Hidden handoff page lost draft")
        window.makeFirstResponder(outgoing)
        for _ in 0..<3 { try await adapter.refreshStatus(); launcher.updateLauncherPresentation() }
        try require(window.firstResponder === outgoing && outgoing.string == "Isolated unified desktop fixture text", "Hidden-page/poll refresh stole active editor focus")
        launcher.showWorkspace(.apps)
        try require(peer.count("catalog") == catalogReads && launcher.search === search, "Route switching duplicated app catalog reads/control")
        // Change selected context without admitting ADB discovery; fixture broker owns all catalog data.
        launcher.devicePicker.selectItem(at: 1); launcher.applications = []; launcher.appsDeviceSerial = nil; launcher.filterApps()
        launcher.showWorkspace(.apps); adapter.catalogVisibilityChanged()
        try await wait("other catalog") { launcher.appsDeviceSerial == other.serial && launcher.applications.count == 1000 }
        launcher.showWorkspace(.deviceSettings); launcher.pollPhoneDisplayControls()
        try require(launcher.restorableSessions.map(\.id) == [otherIntent.id], "Restore did not follow the changed selected phone")
        try require(launcher.phoneScreenPreference.state == .on, "Per-device screen policy did not follow selected device")
        try require(profile.indexOfSelectedItem == 2, "Performance profile stayed attached to previous phone")
        profile.selectItem(at: 0); try button("Apply to New App Windows", in: content).performClick(nil)
        try await wait("other profile receipt") { peer.count("profile_set") == 2 && actionResult(in: content).contains("New app windows only") }
        try require(peer.last("profile_set")?.payload["device_id"]?.string == UnifiedFixtureBroker.phones[1], "Changed selected device did not scope profile action")
        launcher.showWorkspace(.notifications)
        try await wait("other phone notification settings") { notificationResult(in: content).contains("Saved on phone") && filters.stringValue.isEmpty }
        filters.stringValue = "com.sloopworks.droidally.fixture.phone1.app17"; mirror.state = .off
        adapter.windowController?.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: filters))
        try button("Apply Notification Settings", in: content).performClick(nil)
        try await wait("other notification receipt") { peer.count("notification_preferences") == 2 && notificationResult(in: content).contains("Changes saved on the phone") }
        try require(peer.last("notification_preferences")?.payload["device_id"]?.string == UnifiedFixtureBroker.phones[1] && peer.last("notification_preferences")?.payload["expected_trust_id"]?.string == UnifiedFixtureBroker.trusts[1], "Changed selected device did not scope notifications")
        launcher.showWorkspace(.diagnostics); try activateWithSpace(button("Refresh Diagnostics", in: content), in: window)
        try await wait("diagnostics action") { peer.count("diagnostics") > 0 && actionResult(in: content).contains("Redacted diagnostic snapshot updated") }
        launcher.showWorkspace(.delivery)
        let releaseDetails = try unwrap(visible(content).compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "Release details" }, "Release feedback missing")
        let releaseRefresh = try button("Refresh Release Details", in: content)
        let releaseDownload = try button("Download Installer…", in: content)
        try activateWithSpace(releaseRefresh, in: window)
        try await wait("unavailable release recovery") { releaseDetails.stringValue.contains("Open Official Releases") && releaseRefresh.isEnabled && !releaseDownload.isEnabled }
        releaseRefresh.performClick(nil)
        try await wait("release validation") { releaseDownload.isEnabled && releaseDetails.stringValue.contains("DroidAlly 1.14.2") }
        try require(peer.count("delivery") == 0, "Mac release lookup depended on the Companion broker")
        let deviceSettingsItem = try unwrap(window.toolbar?.items.first { $0.itemIdentifier.rawValue == "device-settings" }, "Device Settings toolbar item missing")
        let deviceSettingsAction = try unwrap(deviceSettingsItem.action, "Device Settings toolbar action missing")
        try require(NSApp.sendAction(deviceSettingsAction, to: deviceSettingsItem.target, from: deviceSettingsItem), "Device Settings toolbar action did not dispatch")
        try require(launcher.launcherUI?.currentSection == .deviceSettings && launcher.window === window, "Toolbar did not route to Device Settings in existing host")
        let destinationBeforeSettings = launcher.launcherUI?.currentSection
        launcher.showLauncherSettings()
        let settings = try unwrap(NSApp.windows.first { $0 !== window && $0.isVisible && $0.title.localizedCaseInsensitiveContains("Settings") }, "Settings did not open a real separate NSWindow")
        let settingsContent = try unwrap(settings.contentView, "Settings content missing")
        try button("Settings…", in: content).performClick(nil)
        try require(NSApp.windows.filter { $0 !== window && $0.isVisible && $0.title.localizedCaseInsensitiveContains("Settings") }.count == 1 && launcher.launcherUI?.currentSection == destinationBeforeSettings, "Settings duplicated host or navigated workspace")
        let settingsTabs = try unwrap(settings.contentViewController as? NSTabViewController, "Native Settings tabs missing")
        try require(settingsTabs.tabViewItems.map(\.label) == ["General", "Integration", "About"], "Settings scopes missing")
        settingsTabs.selectedTabViewItemIndex = 0; settingsContent.layoutSubtreeIfNeeded()
        try require(launcher.decorationsPreference.window === settings && launcher.backendPicker.window === settings && launcher.reconnect.window === settings, "General defaults do not live in Settings")
        settingsTabs.selectedTabViewItemIndex = 1; settingsContent.layoutSubtreeIfNeeded()
        try require(launcher.bulkPreference.window === settings, "Spotlight default does not live in Integration Settings")
        settingsTabs.selectedTabViewItemIndex = 0; settingsContent.layoutSubtreeIfNeeded()
        try require(launcher.phoneScreenPreference.window === window && launcher.audioRoutePicker.window === window, "Per-device policies moved into global Settings")
        let previous = try DroidAllyPreferences.load()
        try activateWithSpace(launcher.decorationsPreference, in: settings)
        try await wait("private preference write") { (try? DroidAllyPreferences.load().showAndroidSystemDecorations) != previous.showAndroidSystemDecorations }
        let persisted = try DroidAllyPreferences.load()
        try require(persisted.screenOffDeviceSerials == previous.screenOffDeviceSerials && persisted.deviceAudioRoutes == previous.deviceAudioRoutes, "Global preference action overwrote per-device policy")
        for appearance in appearances {
            settings.appearance = try unwrap(NSAppearance(named: appearance), "Missing Settings appearance \(appearance.rawValue)")
            // Settings is a fixed-size native window; its unspecified minimum is zero.
            for (index, item) in settingsTabs.tabViewItems.enumerated() {
                settingsTabs.selectedTabViewItemIndex = index; settingsContent.layoutSubtreeIfNeeded()
                for control in visible(settingsContent).filter({ $0 is NSButton || $0 is NSPopUpButton }) { _ = try assertReachable(control, in: settingsContent, context: "Settings \(item.label) \(appearance.rawValue)") }
                try capture(settingsContent, to: output.appendingPathComponent("\(appearance.rawValue)-settings-\(item.label.lowercased()).png"))
            }
        }
        let prohibited = Set(["host_register", "begin_pair", "poll_pair", "recover_pairing", "export_selection_set", "clipboard_send", "inbox_clear"])
        try require(prohibited.isDisjoint(with: Set(peer.operations())), "Read/layout fixtures triggered unauthorized effect")
        settings.orderOut(nil); window.orderOut(nil)
        await launcher.shutdownAndWait()
        let keyboard: [String: Any] = ["scope": "In-process AppKit key events and native key-view links", "host_all_controls_tab_mode": NSApp.isFullKeyboardAccessEnabled, "primary_actions_linked": keyboardRoutes, "focused_controls_activated_with_space": ["Devices refresh", "Handoff send", "Session stop", "Notification settings apply", "Diagnostics refresh", "Release details refresh", "Settings decorations checkbox"], "sidebar_arrow_focus_retained": true, "apps_tab_and_shift_tab": true, "active_pane_focus_and_selection_retained": true, "handoff_control_tab_retains_draft": true, "collapsed_sidebar_focus_enters_pane": true]
        let result: [String: Any] = ["passed": true, "scope": "Shipping AppKit controls + anonymous NSXPC and private ADB stand-in; no physical-input, Android-video, OS-notification, Spotlight, signing or installer acceptance", "private_storage": true, "workspace_host_windows": 1, "settings_windows": 1, "routes": sectionNames, "appearances": appearances.map(\.rawValue), "layout_cases": cases, "broker_operations": peer.operations(), "device_setup_states": setupResults, "action_receipts": ["reconnect_selected_setup_phone": true, "open_selected_setup_phone": true, "handoff_selected_phone": true, "stop_exact_session": true, "profiles_follow_selected_phone": true, "notifications_follow_exact_trust": true, "diagnostics": true, "delivery_metadata": true], "focus_and_drafts_retained": true, "keyboard": keyboard]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("results.json"))
    }
}
