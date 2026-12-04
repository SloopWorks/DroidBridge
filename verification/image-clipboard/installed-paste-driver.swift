import AppKit
import ApplicationServices
import Foundation

func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
    return result
}

func find(_ identifier: String, in element: AXUIElement, depth: Int = 0) -> AXUIElement? {
    if attribute(element, kAXIdentifierAttribute) as? String == identifier { return element }
    guard depth < 16 else { return nil }
    for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
        if let match = find(identifier, in: child, depth: depth + 1) { return match }
    }
    return nil
}

func run() throws {
    func ready(_ condition: Bool, _ reason: String) throws {
        guard condition else { throw NSError(domain: reason, code: 1) }
    }

    let args = CommandLine.arguments
    try ready(args.count == 7 && AXIsProcessTrusted(), "Expected exact app, image, Android point and display geometry with Accessibility available")
    guard let x = Double(args[3]), let y = Double(args[4]), let width = Double(args[5]), let height = Double(args[6]),
        x >= 0, y >= 0, x < width, y < height else { throw NSError(domain: "Invalid Android editor coordinates", code: 2) }
    let bundle = URL(fileURLWithPath: args[1]).standardizedFileURL
    let targets = NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.standardizedFileURL == bundle }
    guard targets.count == 1, let target = targets.first, target.isActive else {
        throw NSError(domain: "The exact packaged DroidAlly preview must be active", code: 3)
    }
    let pid = target.processIdentifier
    let applicationElement = AXUIElementCreateApplication(pid)
    guard let view = find("phone-mirror.video", in: applicationElement),
          let position = attribute(view, kAXPositionAttribute), let extent = attribute(view, kAXSizeAttribute),
          CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID() else {
        throw NSError(domain: "Could not determine the packaged Phone Screen surface", code: 4)
    }
    var origin = CGPoint.zero
    var size = CGSize.zero
    try ready(AXValueGetValue(position as! AXValue, .cgPoint, &origin) && AXValueGetValue(extent as! AXValue, .cgSize, &size), "Invalid video geometry")
    let scale = min(size.width / width, size.height / height)
    let mouse = CGPoint(x: origin.x + (size.width - width * scale) / 2 + x * scale,
                        y: origin.y + (size.height - height * scale) / 2 + y * scale)
    print("Video bounds: \(origin) \(size); selecting Android editor at screen point \(mouse)")
    var hit: AXUIElement?
    let hitResult = AXUIElementCopyElementAtPosition(applicationElement, Float(mouse.x), Float(mouse.y), &hit)
    try ready(hitResult == .success && hit != nil, "The calculated editor point is outside the active package")
    for type: CGEventType in [.leftMouseDown, .leftMouseUp] {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: mouse, mouseButton: .left) else {
            throw NSError(domain: "Could not construct editor click", code: 5)
        }
        try ready(target.isActive, "Preview lost foreground before editor focus")
        event.post(tap: .cghidEventTap)
    }
    Thread.sleep(forTimeInterval: 0.35)

    let board = NSPasteboard.general
    let previousChange = board.changeCount
    let previous = try (board.pasteboardItems ?? []).map { original -> NSPasteboardItem in
        let copy = NSPasteboardItem()
        for type in original.types {
            guard let data = original.data(forType: type), copy.setData(data, forType: type) else {
                throw NSError(domain: "Could not preserve an existing Mac clipboard item", code: 6)
            }
        }
        return copy
    }
    try ready(board.changeCount == previousChange && target.isActive, "Clipboard or foreground changed during test setup")
    let item = NSPasteboardItem()
    let tokenType = NSPasteboard.PasteboardType("com.sloopworks.droidally.qa.installed-messages")
    let token = UUID().uuidString
    let png = try Data(contentsOf: URL(fileURLWithPath: args[2]))
    try ready(item.setData(png, forType: .png) && item.setString(token, forType: tokenType), "Could not prepare synthetic clipboard image")
    let cleared = board.clearContents()
    let written = board.writeObjects([item])
    let ownedChange = board.changeCount
    defer {
        let ours = board.changeCount == ownedChange && board.string(forType: tokenType) == token
        if ours || (!written && board.changeCount == cleared) {
            board.clearContents()
            if !previous.isEmpty { _ = board.writeObjects(previous) }
        }
    }
    try ready(written, "Could not write synthetic clipboard image")
    for down in [true, false] {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: down) else {
            throw NSError(domain: "Could not construct Command–V", code: 7)
        }
        event.flags = .maskCommand
        try ready(target.isActive, "Preview lost foreground before Paste")
        event.post(tap: .cghidEventTap)
    }
    print("Command–V with synthetic image dispatched to packaged DroidAlly PID \(pid)")
    Thread.sleep(forTimeInterval: 2.5)
    try ready(target.isActive, "Preview lost foreground after Paste")
}

do { try run() }
catch { fputs("FAIL: \((error as NSError).domain)\n", stderr); exit(1) }
