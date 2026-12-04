import AppKit
import ApplicationServices
import CryptoKit
import DroidAllyCore
import DroidAllyStreaming
import ImageIO
import UniformTypeIdentifiers

/// Uses the shipping AppDelegate, menu and video view and reads Android's result
/// from a separate app. A transport receipt alone cannot pass this test.
@main
struct VerifyImageClipboard {
    private static let serial = "emulator-5580"
    private static let fixturePackage = "com.sloopworks.droidally.imageclipboardfixture"
    private static let fixtureTag = "DroidAllyImageClipQA"
    private static let sentinelType = NSPasteboard.PasteboardType("com.sloopworks.droidally.qa.temporary-clipboard-owner")

    private struct HardwareRequest: Codable {
        let pid: Int32
        let x: Double
        let y: Double
    }

    @MainActor static func main() {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--drive-hardware" {
            do {
                try runHardwareDriver(URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
                exit(0)
            } catch {
                fputs("FAIL: hardware paste driver: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        guard let qa = CompanionQAScope.current, qa.serial == serial else {
            fputs("FAIL: image clipboard verification needs the private emulator-5580 QA scope\n", stderr)
            exit(1)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.finishLaunching()
        Task { @MainActor in
            let launcher = delegate.launcher!
            let virtualOnly = ProcessInfo.processInfo.environment["DROIDALLY_CLIPBOARD_TEST_MODE"] == "--run-virtual"
            let exitCode: Int32
            do {
                try await run(launcher, virtualOnly: virtualOnly)
                let surfaces = virtualOnly ? "the native virtual Android display" : "physical and virtual Android displays"
                print("PASS: normal AppKit Paste delivered exact fixture pixels and preserved plain-text paste on \(surfaces)")
                exitCode = 0
            } catch {
                fputs("FAIL: image clipboard: \(error.localizedDescription)\n", stderr)
                exitCode = 1
            }
            await launcher.shutdownAndWait()
            DesktopSettingsWindowController.defaults.removePersistentDomain(forName: "com.sloopworks.droidally.desktop.qa.\(qa.serviceSuffix)")
            fflush(stdout)
            exit(exitCode)
        }
        withExtendedLifetime(delegate) { app.run() }
    }

    @MainActor private static func run(_ launcher: LauncherController, virtualOnly: Bool) async throws {
        let evidencePath = try requireValue(ProcessInfo.processInfo.environment["DROIDALLY_CLIPBOARD_EVIDENCE"], "No evidence directory")
        let evidence = URL(fileURLWithPath: evidencePath, isDirectory: true)
        var results: [[String: Any]] = []
        var loggedCommands = Set<String>()

        func adb(_ arguments: [String]) async throws -> String {
            let command = "adb -s \(serial) \(arguments.joined(separator: " "))"
            if loggedCommands.insert(command).inserted { print("COMMAND: \(command)") }
            return try await ProcessRunner.run(launcher.toolchain.adb, arguments: ["-s", serial] + arguments,
                environment: launcher.toolchain.environment, timeout: 12).output
        }

        if virtualOnly { launcher.showWorkspace(.apps) }
        try await wait("selected Android device is ready") {
            launcher.selectedDevice?.serial == serial && launcher.readySerials.contains(serial)
        }
        _ = try await Task.detached { try DeviceAudioPreferences.setRoute(.phone, for: serial) }.value
        if !virtualOnly {
            _ = try await adb(["shell", "input", "keyevent", "KEYCODE_WAKEUP"])
            _ = try await adb(["shell", "wm", "dismiss-keyguard"])
            let start = try await adb(["shell", "am", "start", "-S", "-W", "--display", "0", "-n", fixturePackage + "/.MainActivity"])
            try require(start.contains("Status: ok"), "Could not start the Android fixture on display 0")
            launcher.showWorkspace(.phoneScreen)
            let mirror = try requireValue(launcher.launcherUI?.phoneMirrorView.video, "No shipping inline video view")
            try await wait("decoded inline Android video") { mirror.acceptsAndroidInput }
            let physical = try await verifyPaste(into: mirror, image: makeImage(seed: 23), text: "Clipboard text 0 ✦",
                throughEditMenu: false, display: 0, evidence: evidence, adb: adb)
            results.append(physical)
            try writeResults(results, to: evidence)
        }

        // Stop only this fixture before relaunch so the virtual display has a
        // distinct Activity instance, without bringing over the previous draft.
        launcher.showWorkspace(.apps)
        _ = try await adb(["shell", "am", "force-stop", fixturePackage])
        let device = try requireValue(launcher.selectedDevice, "Lost selected QA device")
        let fixture = AndroidApplication(packageName: fixturePackage, name: "DroidAlly Image Clipboard Fixture")
        let session = try requireValue(await launcher.launch(device: device, app: fixture,
            configuration: .init(backend: .native), readinessChecked: true), "Could not launch native Android app window")
        let host = try requireValue(launcher.hosts[session.descriptor.id], "No native window for Android fixture")
        try await wait("decoded Android fixture in native app window") { host.video.acceptsAndroidInput }
        let display = try await boundDisplay(session)
        let virtual: [String: Any]
        do {
            virtual = try await verifyPaste(into: host.video, image: makeImage(seed: 113), text: "Clipboard text 1 ✦",
                throughEditMenu: !virtualOnly, display: display, hardware: virtualOnly, evidence: evidence, adb: adb)
        } catch {
            let focus = try? await androidFocus(display: display, adb: adb)
            try? focus?.write(to: evidence.appendingPathComponent("native-virtual-display-focus.log"), atomically: true, encoding: .utf8)
            throw error
        }
        results.append(virtual)
        try writeResults(results, to: evidence)
        launcher.close(session.descriptor.id, reason: "image_clipboard_fixture_qa")
        await session.stopAndWait()
        _ = try await adb(["shell", "am", "force-stop", fixturePackage])
    }

    private static func androidFocus(display: Int, adb: ([String]) async throws -> String) async throws -> String {
        let dump = try await adb(["shell", "dumpsys", "window", "displays"])
        var inDisplay = false
        var rows = ["Android display \(display)"]
        for line in dump.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            let displayPrefix = "Display: mDisplayId="
            if text.hasPrefix(displayPrefix) {
                inDisplay = Int(text.dropFirst(displayPrefix.count).prefix(while: \.isNumber)) == display
            } else if inDisplay {
                for prefix in ["mCurrentFocus=", "mFocusedApp="] where text.hasPrefix(prefix) {
                    let classifier = text.contains(fixturePackage) ? "fixture" : text == prefix + "null" ? "null" : "other"
                    rows.append(prefix + classifier)
                }
            }
        }
        return rows.joined(separator: "\n") + "\n"
    }

    @MainActor private static func verifyPaste(into video: AndroidVideoView, image: TestImage,
        text: String, throughEditMenu: Bool, display: Int, hardware: Bool = false, evidence: URL,
        adb: ([String]) async throws -> String) async throws -> [String: Any] {
        let pid = try await adb(["shell", "pidof", fixturePackage]).trimmingCharacters(in: .whitespacesAndNewlines)
        try require(Int(pid) != nil, "Expected a single Android fixture process")
        let logArguments = ["logcat", "-d", "--pid=" + pid, "-s", fixtureTag + ":I", "*:S"]
        let point = try await editorCenter(display: display, adb: adb, arguments: logArguments)
        let before = try await adb(logArguments)
        try require(!before.contains("image_display="), "Fixture already held an image before Paste")
        let window = try requireValue(video.window, "Android video is detached")
        if hardware {
            try await waitForHardwarePaste(image, point: point, video: video, window: window)
        } else {
            try await activate(window: window)
            try require(window.makeFirstResponder(video) && window.firstResponder === video, "Android view did not take Mac keyboard focus")
            try click(pixel: point, in: video, window: window)
            try withTemporaryPasteboardItem { item in
                try require(item.setData(image.png, forType: .png), "Could not write image representation")
            } paste: {
                try dispatchPaste(in: window, throughEditMenu: throughEditMenu)
            }
        }
        print("AppKit key window ready for Android display \(display) (activation policy \(NSApp.activationPolicy().rawValue))")
        try await verifyImageReceived(image, display: display, video: video, adb: adb, arguments: logArguments)
        let caseName = display == 0 ? "inline-display-0" : "native-virtual-display"
        try capture(video, to: evidence.appendingPathComponent(caseName + "-image-draft.png"))

        // Select only the contents of this disposable receiving editor so any
        // incidental keystroke before verification cannot alter the test receipt.
        try commandKey("a", code: 0, in: window)
        try withTemporaryPasteboardItem { item in
            try require(item.setString(text, forType: .string), "Could not write text representation")
        } paste: {
            try dispatchPaste(in: window, throughEditMenu: !throughEditMenu)
        }
        let textHash = hex(SHA256.hash(data: Data(text.utf8)))
        let textReceipt = "text_display=\(display) bytes=\(text.utf8.count) utf8_sha256=\(textHash)"
        let imageReceipt = "image_display=\(display) count=1 size=\(image.width)x\(image.height) argb_sha256=\(image.argbSHA)"
        var receipts = ""
        try await wait("Android editor receives the ordinary text paste") {
            let output = try await adb(logArguments)
            guard output.contains(textReceipt) else { return false }
            try require(output.split(separator: "\n").filter { $0.contains("image_display=") }.count == 1,
                        "Android received more than one image for a single Paste")
            receipts = output.split(separator: "\n").filter { $0.contains(imageReceipt) || $0.contains(textReceipt) }.joined(separator: "\n")
            return true
        }
        try (receipts + "\n").write(to: evidence.appendingPathComponent(caseName + "-android-receipts.log"), atomically: true, encoding: .utf8)
        return ["surface": caseName, "android_display": display, "image_pixels_sha256": image.argbSHA,
            "image_size": [image.width, image.height], "image_action": throughEditMenu ? "Edit → Paste" : "Command–V",
            "plain_text_sha256": textHash, "plain_text_action": throughEditMenu ? "Command–V" : "Edit → Paste"]
    }

    @MainActor private static func activate(window: NSWindow) async throws {
        let activated = NSRunningApplication.current.activate(options: [.activateAllWindows])
        window.makeKeyAndOrderFront(nil)
        if !activated && !NSApp.isActive {
            let path = Bundle.main.bundleURL.path
            print("COMMAND: /usr/bin/open -a \(path)")
            _ = try await ProcessRunner.run("/usr/bin/open", arguments: ["-a", path], timeout: 4)
            window.makeKeyAndOrderFront(nil)
        }
        do {
            try await wait("Android video’s window becomes key", timeout: 8) {
                if NSApp.isActive && !window.isKeyWindow { window.makeKey() }
                return window.isKeyWindow
            }
        } catch {
            let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
            throw BridgeError.message("Could not activate the Android window (request=\(activated), foreground=\(foreground), active=\(NSApp.isActive), visible=\(window.isVisible), canKey=\(window.canBecomeKey), keyWindow=\(NSApp.keyWindow?.windowNumber ?? 0), target=\(window.windowNumber))")
        }
    }

    @MainActor private static func waitForHardwarePaste(_ image: TestImage, point: NSPoint, video: AndroidVideoView, window: NSWindow) async throws {
        let root = try requireValue(CompanionQAScope.current?.root, "No private QA directory")
        let screen = try requireValue(NSScreen.screens.first, "No primary Mac screen")
        let coordinate = window.convertPoint(toScreen: try windowPoint(pixel: point, in: video))
        let request = HardwareRequest(pid: getpid(), x: coordinate.x, y: screen.frame.maxY - coordinate.y)
        try image.png.write(to: root.appendingPathComponent("hardware.png"), options: .atomic)
        try JSONEncoder().encode(request).write(to: root.appendingPathComponent("hardware.json"), options: .atomic)
        let focused = root.appendingPathComponent("hardware.focused")
        let sent = root.appendingPathComponent("hardware.sent")
        try await wait("external HID click and Command–V", timeout: 15) {
            if window.isKeyWindow && window.firstResponder === video && !FileManager.default.fileExists(atPath: focused.path) {
                try Data().write(to: focused, options: .atomic)
            }
            return FileManager.default.fileExists(atPath: sent.path)
        }
    }

    @MainActor private static func runHardwareDriver(_ root: URL) throws {
        try require(AXIsProcessTrusted() && CGPreflightPostEventAccess(), "HID driver requires Accessibility and event-posting permission")
        let requestFile = root.appendingPathComponent("hardware.json")
        try pollHardware("fixture editor coordinates", timeout: 35) { FileManager.default.fileExists(atPath: requestFile.path) }
        let request = try JSONDecoder().decode(HardwareRequest.self, from: Data(contentsOf: requestFile))
        let bundle = Bundle.main.bundleURL.standardizedFileURL
        let target = try requireValue(NSRunningApplication(processIdentifier: request.pid), "QA app ceased running")
        try require(target.bundleURL?.standardizedFileURL == bundle, "HID target is not the exact QA bundle")
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-a", bundle.path]
        try open.run()
        open.waitUntilExit()
        try require(open.terminationStatus == 0, "LaunchServices could not activate the exact QA bundle")
        try pollHardware("exact QA bundle in foreground", timeout: 5) { target.isActive }
        let mouse = CGPoint(x: request.x, y: request.y)
        let app = AXUIElementCreateApplication(request.pid)
        var hit: AXUIElement?
        try require(AXUIElementCopyElementAtPosition(app, Float(mouse.x), Float(mouse.y), &hit) == .success && hit != nil,
            "The Android editor point does not hit the active QA bundle")
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            try require(target.isActive, "The QA bundle lost foreground during the HID click")
            let event = try requireValue(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: mouse, mouseButton: .left), "Could not construct HID click")
            event.post(tap: .cghidEventTap)
        }
        let focused = root.appendingPathComponent("hardware.focused")
        try pollHardware("native Android video first responder", timeout: 5) { target.isActive && FileManager.default.fileExists(atPath: focused.path) }
        let png = try Data(contentsOf: root.appendingPathComponent("hardware.png"))
        try require(target.isActive, "The QA bundle lost foreground before clipboard staging")
        try withTemporaryPasteboardItem { item in
            try require(item.setData(png, forType: .png), "Could not write HID image representation")
        } paste: {
            for down in [true, false] {
                try require(target.isActive, "The QA bundle lost foreground during HID Command–V")
                let event = try requireValue(CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: down), "Could not construct HID Command–V")
                event.flags = .maskCommand
                event.post(tap: .cghidEventTap)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        try Data().write(to: root.appendingPathComponent("hardware.sent"), options: .atomic)
        print("HID click and Command–V sent to the exact foreground QA bundle")
    }

    private static func pollHardware(_ description: String, timeout: TimeInterval, until check: () -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        repeat {
            if check() { return }
            Thread.sleep(forTimeInterval: 0.04)
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw BridgeError.message("Timed out: \(description)")
    }

    @MainActor private static func boundDisplay(_ session: BridgeSession) async throws -> Int {
        let url = session.logURL.appendingPathExtension("jsonl")
        var result: Int?
        try await wait("native session binds its Android display") {
            result = await Task.detached {
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil as Int? }
                for line in text.split(separator: "\n") {
                    if let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                       object["event"] as? String == "app_display_bound" { return object["display"] as? Int }
                }
                return nil
            }.value
            return result.map { $0 > 0 } == true
        }
        return try requireValue(result, "No exact virtual display binding")
    }

    @MainActor private static func editorCenter(display: Int, adb: ([String]) async throws -> String,
        arguments: [String]) async throws -> NSPoint {
        let pattern = try NSRegularExpression(pattern: "editor_display=\(display) center=(\\d+),(\\d+)")
        var center: NSPoint?
        try await wait("Android fixture editor lays out on display \(display)") {
            let log = try await adb(arguments)
            guard let match = pattern.firstMatch(in: log, range: NSRange(log.startIndex..., in: log)),
                  let x = Range(match.range(at: 1), in: log), let y = Range(match.range(at: 2), in: log),
                  let px = Double(log[x]), let py = Double(log[y]) else { return false }
            center = NSPoint(x: px, y: py)
            return true
        }
        return try requireValue(center, "No fixture editor position")
    }

    @MainActor private static func windowPoint(pixel: NSPoint, in video: AndroidVideoView) throws -> NSPoint {
        let frame = try requireValue(video.frameImage, "No decoded frame for input coordinates")
        let rect = video.videoRect
        return video.convert(NSPoint(x: rect.minX + pixel.x * rect.width / CGFloat(frame.width),
            y: rect.minY + pixel.y * rect.height / CGFloat(frame.height)), to: nil)
    }

    @MainActor private static func click(pixel: NSPoint, in video: AndroidVideoView, window: NSWindow) throws {
        let location = try windowPoint(pixel: pixel, in: video)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try requireValue(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1), "Could not click the Android editor")
            window.sendEvent(event)
        }
    }

    @MainActor private static func verifyImageReceived(_ image: TestImage, display: Int, video: AndroidVideoView,
        adb: ([String]) async throws -> String, arguments: [String]) async throws {
        var log = ""
        var observedStatus = Set<String>()
        try await wait("Android editor reads the typed clipboard PNG") {
            if let status = pasteStatus(in: video), observedStatus.insert(status).inserted {
                print("AppKit paste status: \(status)")
                if status.hasSuffix("…") == false { throw BridgeError.message(status) }
            }
            log = try await adb(arguments)
            if log.contains("image_display=") || log.contains("rejected:") { return true }
            let window = video.window
            let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
            try require(window?.isKeyWindow == true && window?.firstResponder === video,
                "The Mac Android video lost focus before the paste reached Android (foreground=\(foreground), active=\(NSApp.isActive), key=\(window?.isKeyWindow == true), first=\(window?.firstResponder === video), keyWindow=\(NSApp.keyWindow?.windowNumber ?? 0), target=\(window?.windowNumber ?? 0))")
            return false
        }
        try require(log.contains("image_display=\(display) count=1 size=\(image.width)x\(image.height) argb_sha256=\(image.argbSHA)"),
            "Decoded Android image pixels or receiving display did not match the copied fixture")
    }

    @MainActor private static func pasteStatus(in view: NSView) -> String? {
        guard !view.isHiddenOrHasHiddenAncestor else { return nil }
        if let label = view as? NSTextField, label.accessibilityIdentifier() == "android.clipboard-image-status" { return label.stringValue }
        for child in view.subviews {
            if let status = pasteStatus(in: child) { return status }
        }
        return nil
    }

    @MainActor private static func dispatchPaste(in window: NSWindow, throughEditMenu: Bool) throws {
        if throughEditMenu {
            let editMenu = try requireValue(NSApp.mainMenu?.item(withTitle: "Edit")?.submenu, "No shipping Edit menu")
            let paste = try requireValue(editMenu.item(withTitle: "Paste"), "No shipping Edit → Paste item")
            try require(paste.action == #selector(AndroidVideoView.paste(_:)) && paste.target == nil, "Paste does not use the AppKit responder chain")
            editMenu.performActionForItem(at: editMenu.index(of: paste))
        } else {
            try commandKey("v", code: 9, in: window)
        }
    }

    @MainActor private static func commandKey(_ character: String, code: UInt16, in window: NSWindow) throws {
        let event = try requireValue(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code),
            "Could not generate AppKit keyboard shortcut")
        NSApp.sendEvent(event)
    }

    private struct TestImage {
        let width: Int
        let height: Int
        let png: Data
        let argbSHA: String
    }

    private static func makeImage(seed: Int) throws -> TestImage {
        let width = 64
        let height = 48
        var rgba = Data()
        var argb = Data()
        for y in 0..<height {
            for x in 0..<width {
                let red = UInt8(truncatingIfNeeded: x * 12 + y * 5 + seed)
                let green = UInt8(truncatingIfNeeded: x * 3 + y * 17 + seed)
                let blue = UInt8(truncatingIfNeeded: x * 23 + y * 7 + seed)
                rgba.append(contentsOf: [red, green, blue, 255])
                argb.append(contentsOf: [255, red, green, blue])
            }
        }
        let provider = try requireValue(CGDataProvider(data: rgba as CFData), "Could not create synthetic image data")
        let colorSpace = try requireValue(CGColorSpace(name: CGColorSpace.sRGB), "Could not create sRGB color space")
        let image = try requireValue(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue).union(.byteOrder32Big),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent), "Could not create synthetic clipboard image")
        let data = NSMutableData()
        let output = try requireValue(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil), "Could not start synthetic PNG")
        CGImageDestinationAddImage(output, image, nil)
        try require(CGImageDestinationFinalize(output), "Could not finish synthetic PNG")
        return TestImage(width: width, height: height, png: data as Data, argbSHA: hex(SHA256.hash(data: argb)))
    }

    @MainActor private static func withTemporaryPasteboardItem(_ prepare: (NSPasteboardItem) throws -> Void,
        paste: () throws -> Void) throws {
        let board = NSPasteboard.general
        let originalChange = board.changeCount
        var bytes = 0
        let original = try (board.pasteboardItems ?? []).map { source in
            let snapshot = NSPasteboardItem()
            let types = source.types
            try require(!types.isEmpty, "The Mac clipboard contained an item that could not be snapshotted")
            for type in types {
                guard let data = source.data(forType: type), data.count <= 128 * 1024 * 1024 - bytes,
                      snapshot.setData(data, forType: type) else {
                    throw BridgeError.message("The Mac clipboard could not be safely snapshotted. It was left untouched.")
                }
                bytes += data.count
            }
            return snapshot
        }
        let item = NSPasteboardItem()
        let sentinel = UUID().uuidString
        try require(item.setString(sentinel, forType: sentinelType), "Could not mark the synthetic clipboard item")
        try prepare(item)
        try require(board.changeCount == originalChange, "The Mac clipboard changed during verification setup")
        let cleared = board.clearContents()
        guard board.writeObjects([item]) else {
            if board.changeCount == cleared, (board.pasteboardItems ?? []).isEmpty, !original.isEmpty {
                _ = board.writeObjects(original)
            }
            throw BridgeError.message("Could not write the synthetic clipboard item")
        }
        let testChange = board.changeCount
        let outcome = Result { try paste() }
        if board.changeCount == testChange, board.string(forType: sentinelType) == sentinel, board.changeCount == testChange {
            board.clearContents()
            if !original.isEmpty {
                try require(board.writeObjects(original), "The Mac rejected restoration of the clipboard snapshot")
            }
        }
        try outcome.get()
    }

    @MainActor private static func wait(_ description: String, timeout: TimeInterval = 25,
        until check: () async throws -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        repeat {
            if try await check() { return }
            try await Task.sleep(for: .milliseconds(250))
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw BridgeError.message("Timed out: \(description)")
    }

    private static func writeResults(_ results: [[String: Any]], to evidence: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: evidence.appendingPathComponent("results.json"), options: .atomic)
    }

    @MainActor private static func capture(_ view: NSView, to file: URL) throws {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try requireValue(view.bitmapImageRepForCachingDisplay(in: view.bounds), "Could not capture Android attachment draft")
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try requireValue(bitmap.representation(using: .png, properties: [:]), "Could not encode attachment draft capture")
        try png.write(to: file, options: .atomic)
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func require(_ condition: Bool, _ description: String) throws {
        guard condition else { throw BridgeError.message(description) }
    }

    private static func requireValue<Value>(_ value: Value?, _ description: String) throws -> Value {
        guard let value else { throw BridgeError.message(description) }
        return value
    }
}
