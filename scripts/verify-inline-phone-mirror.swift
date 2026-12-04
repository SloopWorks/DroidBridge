import AppKit
import CryptoKit
import DroidAllyCore
import DroidAllyStreaming

/// Exercises the shipping launcher and AndroidVideoView with a live display-0
/// fixture. The QA scope restricts discovery and storage to this dedicated AVD.
@main
struct VerifyInlinePhoneMirror {
    static let serial = "emulator-5580"
    static let fixture = "dev.droidally.testapp126"

    struct Displays: Equatable {
        let deviceCount: Int
        let captureSinks: Int
        var taskDisplayDevices: Int { deviceCount - captureSinks }
    }

    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.finishLaunching()
        Task { @MainActor in
            do {
                try await run()
                print("PASS: automatic inline display-0 video, AppKit touch and keyboard input, independent app session, navigation, persisted off, exact cleanup")
                fflush(stdout)
                exit(0)
            } catch {
                fputs("FAIL: inline phone mirror: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        NSApplication.shared.run()
    }

    @MainActor static func run() async throws {
        let scope = try unwrap(CompanionQAScope.current, "A private Companion QA scope is required")
        try require(scope.serial == serial, "Refusing to use an Android device other than \(serial)")
        defer {
            DesktopSettingsWindowController.defaults.removePersistentDomain(forName: "com.sloopworks.droidally.desktop.qa.\(scope.serviceSuffix)")
        }
        let environment = ProcessInfo.processInfo.environment
        let androidCLI = try unwrap(environment["DROIDALLY_ANDROID_CLI"], "Android CLI path required")
        let evidence = URL(fileURLWithPath: try unwrap(environment["DROIDALLY_MIRROR_EVIDENCE"], "Evidence path required"))
        let launcher = LauncherController()
        var reloaded: LauncherController?
        var commands: [[String: Any]] = []
        var observations: [String: Any] = [:]

        func command(_ executable: String, _ arguments: [String]) async throws -> String {
            print("COMMAND: \(([executable] + arguments).joined(separator: " "))")
            let result = try await ProcessRunner.run(executable, arguments: arguments, environment: launcher.toolchain.environment, timeout: 20)
            commands.append(["executable": executable, "arguments": arguments, "output": result.output])
            return result.output
        }
        func adb(_ arguments: [String]) async throws -> String {
            try await command(launcher.toolchain.adb, ["-s", serial] + arguments)
        }
        func forwards() async throws -> Set<String> {
            let mappings = try await adb(["forward", "--list"])
            return Set(mappings.split(separator: "\n").map(String.init).filter { $0.hasPrefix(serial + " ") })
        }
        func displays() async throws -> Displays {
            let rows = try await adb(["shell", "dumpsys", "display"]).split(separator: "\n").filter { $0.contains("DisplayDeviceInfo{") }
            // The pinned ScreenCapture uses a private, 1-dpi sink on API 35.
            // That encoder surface differs from NewDisplayCapture's display for tasks.
            let sinks = rows.filter { $0.contains("DisplayDeviceInfo{\"scrcpy\":") && $0.contains("density 1,") && $0.contains("touch NONE") && $0.contains("FLAG_PRIVATE") }
            return Displays(deviceCount: rows.count, captureSinks: sinks.count)
        }
        func writeEvidence() throws {
            for (name, payload) in [("android-commands.json", commands as Any), ("results.json", observations as Any)] {
                try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]).write(to: evidence.appendingPathComponent(name))
            }
        }

        do {
            _ = try await adb(["shell", "input", "keyevent", "KEYCODE_WAKEUP"])
            _ = try await adb(["shell", "wm", "dismiss-keyguard"])
            let started = try await adb(["shell", "am", "start", "-S", "-W", "--display", "0", "-n", fixture + "/.MainActivity"])
            try require(started.contains("Status: ok"), "Android input fixture did not open on display 0: \(started)")
            let initialForwards = try await forwards(), initialDisplays = try await displays()
            let initialSize = try await adb(["shell", "wm", "size"])
            try require(try await adb(["shell", "getprop", "ro.build.version.sdk"]).trimmingCharacters(in: .whitespacesAndNewlines) == "35", "Expected Android API 35")
            _ = try await Task.detached { try DeviceAudioPreferences.setRoute(.phone, for: serial) }.value

            let window = try unwrap(launcher.window, "No launcher window")
            let root = try unwrap(window.contentView, "No launcher content")
            let ui = try unwrap(launcher.launcherUI, "No launcher UI")
            let video = ui.phoneMirrorView.video
            try require(ui.currentSection == .phoneScreen, "Normal launch did not select Phone Screen")
            let begin = ProcessInfo.processInfo.systemUptime
            launcher.showWindow(nil)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            launcher.beginPolling()
            try await wait("live decoded pixels in main window") { video.window === window && video.frameImage != nil && !video.isHiddenOrHasHiddenAncestor }
            let elapsed = ProcessInfo.processInfo.systemUptime - begin
            let first = try unwrap(video.frameImage, "No decoded image")
            try require(first.height > first.width && first.width > 200, "Unexpected decoded phone frame \(first.width)×\(first.height)")
            try require(window.firstResponder !== video, "Automatic mirror stole keyboard focus")
            try require(launcher.sessions.isEmpty && launcher.hosts.isEmpty, "Inline mirror allocated a normal app session/window")
            let liveForwards = try await forwards()
            try require(liveForwards.isSuperset(of: initialForwards) && liveForwards.subtracting(initialForwards).count == 1, "Expected one owned inline mirror forward: \(liveForwards)")
            let mirrorDisplays = try await displays()
            try require(mirrorDisplays.taskDisplayDevices == initialDisplays.taskDisplayDevices && mirrorDisplays.captureSinks == initialDisplays.captureSinks + 1, "Inline mirror must own only a private encoder capture sink: \(mirrorDisplays)")
            let before = try capture(video, evidence.appendingPathComponent("video-before.png"))
            try await Task.sleep(for: .milliseconds(650))
            let later = try capture(video, evidence.appendingPathComponent("video-later.png"))
            try require(before != later, "The AppKit mirror did not draw changing Android pixels")
            _ = try capture(root, evidence.appendingPathComponent("live-main-window.png"))
            observations["initial_mirror"] = ["seconds_to_frame": elapsed, "frame": [first.width, first.height], "appkit_draw_hashes": [before, later], "task_display_devices": mirrorDisplays.taskDisplayDevices, "private_capture_sinks": mirrorDisplays.captureSinks]

            let layout = try await command(androidCLI, ["layout", "--device=" + serial, "--flat", "--no-idle"])
            let tree = try JSONSerialization.jsonObject(with: Data(layout.utf8))
            let counter = try elementCenter(tree, text: "Increment counter")
            let input = try elementCenter(tree, text: "Type a session-specific word")
            let pid = try await adb(["shell", "pidof", fixture]).trimmingCharacters(in: .whitespacesAndNewlines)
            try require(Int(pid) != nil, "Fixture did not have one exact running process: \(pid)")
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            try await wait("launcher is key (running AppKit PID \(getpid()))", timeout: 5) { window.isKeyWindow }
            try clickPixel(counter, in: video)
            try clickPixel(input, in: video)
            try require(window.firstResponder === video, "Android image click did not take keyboard focus, key=\(window.isKeyWindow) active=\(NSApp.isActive) first=\(String(describing: window.firstResponder))")
            try sendKey("InlineMirror", in: window)
            try await wait("Android counter and text receipts on display 0") {
                let log = try await adb(["logcat", "-d", "--pid=" + pid, "-s", "DroidAllyProbe:I", "*:S"])
                return log.contains("click=1 display=0") && log.contains("text=InlineMirror display=0")
            }
            _ = try capture(root, evidence.appendingPathComponent("input-main-window.png"))
            try sendKey("\t", code: 48, in: window)
            try require(window.firstResponder !== video, "Tab did not return focus to a Mac control")
            observations["android_input"] = ["DroidAllyProbe click=1 display=0", "DroidAllyProbe text=InlineMirror display=0", "Tab returned focus to Mac controls"]

            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: appearance)
                window.setContentSize(window.contentMinSize)
                root.layoutSubtreeIfNeeded()
                let image = try unwrap(video.frameImage, "Resize removed live video")
                try require(image.width == first.width && image.height == first.height, "Resizing the Mac window resized Android")
                for id in ["phone-mirror.toggle", "phone-mirror.browse-apps"] {
                    let view = try find(id, in: root)
                    try require(!view.isHiddenOrHasHiddenAncestor && view.visibleRect.width > 0 && view.visibleRect.height > 0, "\(id) clipped at minimum size")
                }
                _ = try capture(root, evidence.appendingPathComponent("minimum-\(appearance.rawValue).png"))
            }
            try require(try await adb(["shell", "wm", "size"]) == initialSize, "Android display size changed")

            let device = try unwrap(launcher.selectedDevice, "No selected device after automatic discovery")
            let settings = AndroidApplication(packageName: "com.android.settings", name: "Android Settings")
            let independent = try unwrap(await launcher.launch(device: device, app: settings, configuration: .init(backend: .native), readinessChecked: true), "Could not launch native app session")
            try await wait("app session decoded frame alongside mirror") { launcher.hosts[independent.descriptor.id]?.video.frameImage != nil }
            try require(video.frameImage != nil && independent.state == .running, "Native app session displaced inline capture")
            let bothForwards = try await forwards()
            try require(bothForwards.isSuperset(of: liveForwards) && bothForwards.subtracting(liveForwards).count == 1, "Separate app and mirror transports did not coexist")
            let appDisplays = try await displays()
            try require(appDisplays.taskDisplayDevices > mirrorDisplays.taskDisplayDevices && appDisplays.captureSinks == mirrorDisplays.captureSinks, "App session did not add a task-capable virtual display: \(appDisplays)")

            let browseApps = try unwrap(find("phone-mirror.browse-apps", in: root) as? NSButton, "Missing Browse Apps button")
            window.makeKeyAndOrderFront(nil)
            browseApps.performClick(nil)
            try require(ui.currentSection == .apps && video.frameImage == nil, "Browse Apps did not navigate and clear the mirror synchronously")
            let appOnly = initialForwards.union(bothForwards.subtracting(liveForwards))
            try await wait("navigation drains only the inline mirror forward") { try await forwards() == appOnly }
            try await wait("navigation removes only the private capture sink") {
                let current = try await displays()
                return current.captureSinks == initialDisplays.captureSinks && current.taskDisplayDevices == appDisplays.taskDisplayDevices
            }
            try require(independent.state == .running && launcher.hosts[independent.descriptor.id]?.video.frameImage != nil, "Navigation stopped the separate app session")
            launcher.close(independent.descriptor.id, reason: "inline_phone_mirror_qa")
            await independent.stopAndWait()
            try await wait("app virtual display cleanup") { try await displays() == initialDisplays }
            try require(try await forwards() == initialForwards, "App or mirror ADB forward survived cleanup")

            launcher.showWorkspace(.phoneScreen)
            try await wait("return to Phone Screen restarts live video") { video.frameImage != nil }
            let toggle = try unwrap(find("phone-mirror.toggle", in: root) as? NSSwitch, "Missing Mirror screen switch")
            let offInput = try await changeSwitch(toggle, to: .off)
            try require(video.frameImage == nil && !video.acceptsAndroidInput, "Turning off mirroring left pixels or input available")
            try await wait("turning off removes the exact mirror forward") { try await forwards() == initialForwards }
            _ = try capture(root, evidence.appendingPathComponent("mirroring-off.png"))
            await launcher.shutdownAndWait()
            window.close()

            let next = LauncherController()
            reloaded = next
            next.showWindow(nil)
            next.window?.makeKeyAndOrderFront(nil)
            next.beginPolling()
            let nextUI = try unwrap(next.launcherUI, "No UI after reopening")
            let nextRoot = try unwrap(next.window?.contentView, "No reopened content")
            try await wait("same ready device after reopening") { next.readySerials.contains(serial) && next.selectedDevice?.serial == serial }
            try require(nextUI.currentSection == .phoneScreen, "Reopening did not select Phone Screen")
            let nextVideo = nextUI.phoneMirrorView.video
            try await Task.sleep(for: .milliseconds(550))
            let reopenedForwards = try await forwards()
            try require(nextVideo.frameImage == nil && reopenedForwards == initialForwards, "Turning mirroring off did not persist through controller recreation")
            let nextToggle = try unwrap(find("phone-mirror.toggle", in: nextRoot) as? NSSwitch, "Missing reopened Mirror screen switch")
            let onInput = try await changeSwitch(nextToggle, to: .on)
            try await wait("turning on resumes decoded video") { nextVideo.frameImage != nil }
            next.window?.close()
            try require(nextVideo.frameImage == nil, "Closing launcher left frozen phone pixels")
            try await wait("window close drains mirror resources") { try await forwards() == initialForwards }
            await next.shutdownAndWait()
            try require(try await displays() == initialDisplays, "Final Android display count differs from baseline")
            observations["session_and_cleanup"] = ["mirror_and_app_coexisted": true, "navigation_kept_app": true, "persisted_off": true, "toggle_input": [offInput, onInput], "window_close_cleared_pixels": true, "exact_forward_baseline_restored": Array(initialForwards).sorted(), "display_baseline_restored": initialDisplays.deviceCount]
            try writeEvidence()
        } catch {
            await launcher.shutdownAndWait()
            await reloaded?.shutdownAndWait()
            observations["failure"] = error.localizedDescription
            try? writeEvidence()
            throw error
        }
    }

    static func require(_ success: Bool, _ message: String) throws {
        guard success else { throw BridgeError.message(message) }
    }

    static func unwrap<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw BridgeError.message(message) }
        return value
    }

    @MainActor static func wait(_ message: String, timeout: TimeInterval = 25, until predicate: () async throws -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if try await predicate() { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw BridgeError.message("Timed out: \(message)")
    }

    @MainActor static func find(_ identifier: String, in view: NSView) throws -> NSView {
        if view.accessibilityIdentifier() == identifier { return view }
        for child in view.subviews {
            if let result = try? find(identifier, in: child) { return result }
        }
        throw BridgeError.message("Missing AppKit control \(identifier)")
    }

    static func elementCenter(_ node: Any, text: String) throws -> NSPoint {
        func matching(_ node: Any) -> [NSPoint] {
            if let array = node as? [Any] { return array.flatMap(matching) }
            guard let object = node as? [String: Any] else { return [] }
            if let label = object["text"] as? String, label.caseInsensitiveCompare(text) == .orderedSame,
               let center = object["center"] as? String, center.first == "[", center.last == "]" {
                let axes = center.dropFirst().dropLast().split(separator: ",")
                if axes.count == 2, let x = Double(axes[0]), let y = Double(axes[1]) {
                    return [NSPoint(x: x, y: y)]
                }
            }
            return object.values.flatMap(matching)
        }
        let values = matching(node)
        try require(values.count == 1, "Expected one Android layout match for \(text), got \(values.count)")
        return values[0]
    }

    @MainActor static func clickPixel(_ pixel: NSPoint, in video: AndroidVideoView) throws {
        let image = try unwrap(video.frameImage, "No image for pixel mapping")
        let rect = video.videoRect
        try click(video, at: NSPoint(x: rect.minX + pixel.x * rect.width / CGFloat(image.width), y: rect.minY + pixel.y * rect.height / CGFloat(image.height)))
    }

    @MainActor static func click(_ view: NSView, at point: NSPoint) throws {
        let window = try unwrap(view.window, "View is detached from its window")
        let location = view.convert(point, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try mouseEvent(type, at: location, in: window))
        }
    }

    @MainActor static func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow) throws -> NSEvent {
        try unwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1), "Could not construct AppKit mouse event")
    }

    @MainActor static func changeSwitch(_ control: NSSwitch, to state: NSControl.StateValue) async throws -> String {
        let window = try unwrap(control.window, "Mirror switch is detached from the window")
        window.makeKeyAndOrderFront(nil)
        try await wait("launcher is key for mirror switch", timeout: 5) { window.isKeyWindow }
        try require(control.isEnabled && !control.isHiddenOrHasHiddenAncestor && control.state != state, "Mirror switch was not ready to change")
        let point = control.convert(NSPoint(x: control.bounds.midX, y: control.bounds.midY), to: nil)
        let down = try mouseEvent(.leftMouseDown, at: point, in: window)
        // Native controls may track the release inside mouseDown's run loop.
        NSApp.postEvent(try mouseEvent(.leftMouseUp, at: point, in: window), atStart: true)
        window.sendEvent(down)
        try await Task.sleep(for: .milliseconds(200))
        if control.state == state { return "NSWindow mouse dispatch" }
        control.state = state
        try require(control.sendAction(control.action, to: control.target), "Mirror switch action could not be delivered")
        return "NSSwitch target-action fallback"
    }

    @MainActor static func sendKey(_ value: String, code: UInt16 = 0, in window: NSWindow) throws {
        let event = try unwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: value, charactersIgnoringModifiers: value, isARepeat: false, keyCode: code), "Could not construct AppKit keyboard event")
        window.sendEvent(event)
    }

    @MainActor static func capture(_ view: NSView, _ path: URL) throws -> String {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bounds = view.bounds
        let buffer = try unwrap(view.bitmapImageRepForCachingDisplay(in: bounds), "Could not allocate AppKit view bitmap")
        view.cacheDisplay(in: bounds, to: buffer)
        let png = try unwrap(buffer.representation(using: .png, properties: [:]), "Could not encode AppKit view bitmap")
        try png.write(to: path)
        return SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
    }
}
