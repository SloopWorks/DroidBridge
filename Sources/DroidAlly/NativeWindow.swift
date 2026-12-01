import AppKit
import CryptoKit
import DroidAllyCore
import DroidAllyStreaming

/// A video view with one aspect-fit transform shared by drawing and all pointer events.
@MainActor
final class AndroidVideoView: NSView {
    var frameImage: CGImage? {
        didSet {
            if (oldValue == nil) != (frameImage == nil) {
                if frameImage == nil { releaseAndroidInput(frame: oldValue) }
                updatePresentation()
            }
            needsDisplay = true
        }
    }
    var applicationName = "Android app" {
        didSet { setAccessibilityLabel("\(applicationName) Android screen"); needsDisplay = true }
    }
    var applicationIcon: NSImage?
    let progress = NSProgressIndicator()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    let revealVideoButton = NSButton(title: "Show Android Screen", target: nil, action: nil)
    let retryButton = NSButton(title: "Retry", target: nil, action: nil)
    private enum RecoveryAction { case revealVideo, retry }
    private var recoveryAction: RecoveryAction? {
        didSet { if recoveryAction != oldValue { updateRecoveryAction() } }
    }
    var canRetry: Bool {
        get { recoveryAction == .retry }
        set {
            if newValue { recoveryAction = .retry }
            else if canRetry { recoveryAction = nil }
        }
    }
    func setRetryTitle(_ title: String) {
        retryButton.title = title
        retryButton.setAccessibilityLabel(title == "Retry" ? "Retry Android connection" : title)
    }
    var onRetry: (() -> Void)?
    @objc private func retry(_ sender: Any?) { onRetry?() }
    var canRevealVideo: Bool {
        get { recoveryAction == .revealVideo }
        set {
            if newValue && !canRetry { recoveryAction = .revealVideo }
            else if !newValue && canRevealVideo { recoveryAction = nil }
        }
    }
    var onRevealVideo: (() -> Void)?
    @objc private func revealVideo(_ sender:Any?) {onRevealVideo?()}
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("\(applicationName) Android screen")
        progress.style = .spinning; progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        progress.setAccessibilityElement(false)
        addSubview(progress)
        statusLabel.alignment = .center
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.setAccessibilityElement(true)
        statusLabel.setAccessibilityRole(.staticText)
        addSubview(statusLabel)
        revealVideoButton.bezelStyle = .rounded;revealVideoButton.target=self;revealVideoButton.action=#selector(revealVideo(_:));revealVideoButton.isHidden=true
        addSubview(revealVideoButton)
        retryButton.bezelStyle = .rounded; retryButton.target = self; retryButton.action = #selector(retry(_:)); retryButton.isHidden = true
        retryButton.setAccessibilityLabel("Retry Android connection")
        addSubview(retryButton)
        updatePresentation()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow { releaseAndroidInput() }
        super.viewWillMove(toWindow: newWindow)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateRecoveryAction()
        updatePresentation()
    }
    override func layout() {
        super.layout()
        let compact = bounds.height < 360
        let actionFrame = NSRect(x: max(8, bounds.midX - 90), y: min(bounds.midY + 125, bounds.height - 40), width: max(0, min(180, bounds.width - 16)), height: 28)
        revealVideoButton.frame = actionFrame
        retryButton.frame = actionFrame
        let messageY = bounds.midY + (compact ? -4 : 43)
        let messageBottom = recoveryAction == nil ? bounds.height - 32 : actionFrame.minY - 8
        let messageWidth = max(0, bounds.width - 48)
        statusLabel.font = .systemFont(ofSize: compact ? 11 : 13)
        let availableHeight = max(0, messageBottom - messageY)
        if messageWidth > 0, let cell = statusLabel.cell {
            let fittingHeight = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: messageWidth, height: availableHeight)).height
            statusLabel.frame = NSRect(x: 24, y: messageY, width: messageWidth, height: min(fittingHeight, availableHeight))
        }
        progress.frame = NSRect(x: bounds.midX - 8, y: min(statusLabel.frame.maxY + 10, bounds.height - 24), width: 16, height: 16)
    }
    private func updateRecoveryAction() {
        let focusedRecoveryAction = window?.firstResponder === revealVideoButton || window?.firstResponder === retryButton
        revealVideoButton.isHidden = !canRevealVideo
        retryButton.isHidden = !canRetry
        needsLayout = true
        guard let window else { return }
        let action = canRetry ? retryButton : (canRevealVideo ? revealVideoButton : nil)
        window.defaultButtonCell = action?.cell as? NSButtonCell
        if focusedRecoveryAction || window.firstResponder === window || window.firstResponder === self {
            if let action {
                window.makeFirstResponder(action)
            } else if focusedRecoveryAction {
                window.makeFirstResponder(acceptsAndroidInput ? self : nil)
            }
        }
    }
    private func updatePresentation() {
        if !acceptsAndroidInput { releaseAndroidInput() }
        if frameImage == nil && statusMessage == nil { progress.startAnimation(nil) }
        else { progress.stopAnimation(nil) }
        statusLabel.stringValue = statusMessage ?? loadingMessage
        statusLabel.toolTip = statusMessage
        statusLabel.isHidden = acceptsAndroidInput
        setAccessibilityHelp(acceptsAndroidInput ? "Keyboard input goes to Android when this screen has focus." : nil)
        if let window {
            if acceptsAndroidInput && window.firstResponder === window { window.makeFirstResponder(self) }
            else if !acceptsAndroidInput && window.firstResponder === self { window.makeFirstResponder(nil) }
        }
        needsLayout = true
    }
    var loadingMessage = "Connecting to Android…" { didSet { if loadingMessage != oldValue { updatePresentation() } } }
    var input: ((AndroidInputEvent) -> Void)?
    override var acceptsFirstResponder: Bool { acceptsAndroidInput }
    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        releaseAndroidInput()
        return true
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isFlipped: Bool { true }
    var statusMessage: String? {
        didSet {
            guard statusMessage != oldValue else { return }
            updatePresentation()
            needsDisplay = true
        }
    }
    var acceptsAndroidInput: Bool {frameImage != nil && statusMessage == nil}
    private struct TouchLocation {
        let x: Int
        let y: Int
        let width: Int
        let height: Int

        func event(action: UInt8) -> AndroidInputEvent {
            .touch(action: action, x: x, y: y, width: width, height: height)
        }

        func resized(to frame: CGImage?) -> Self {
            guard let frame, frame.width != width || frame.height != height else { return self }
            return Self(x: Int(Double(x) * Double(frame.width) / Double(width)),
                        y: Int(Double(y) * Double(frame.height) / Double(height)),
                        width: frame.width, height: frame.height)
        }
    }
    private var activeTouch: TouchLocation?
    private var heldKeys: [UInt16: UInt32] = [:]

    func releaseAndroidInput(frame: CGImage? = nil) {
        guard activeTouch != nil || !heldKeys.isEmpty else { return }
        let touch = activeTouch
        let keys = Set(heldKeys.values).sorted()
        activeTouch = nil
        heldKeys.removeAll(keepingCapacity: true)
        guard let input else { return }
        // scrcpy 5.0.1 retires a finger pointer when it receives ACTION_UP.
        if let touch { input(touch.resized(to: frame ?? frameImage).event(action: 1)) }
        for code in keys { input(.key(action: 1, keycode: code, metastate: 0)) }
    }
    var videoRect: NSRect {
        guard let image = frameImage else { return bounds }
        return InputGeometry.aspectFitRect(videoWidth: image.width, videoHeight: image.height, bounds: bounds)
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let frameImage, statusMessage == nil else {
            NSColor.windowBackgroundColor.setFill(); bounds.fill()
            let compact=bounds.height<360
            let extent:CGFloat=compact ? 48 : 96
            let icon = applicationIcon ?? NSImage(systemSymbolName: "apps.iphone", accessibilityDescription: nil)
            icon?.draw(in: NSRect(x: bounds.midX - extent/2, y: bounds.midY - (compact ? 90 : 110), width: extent, height: extent), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            let paragraph = NSMutableParagraphStyle(); paragraph.alignment = .center
            (applicationName as NSString).draw(in: NSRect(x: 20, y: bounds.midY + (compact ? -31 : 5), width: max(0,bounds.width - 40), height: compact ? 22 : 30), withAttributes: [.foregroundColor: NSColor.labelColor, .font: NSFont.systemFont(ofSize: compact ? 16 : 22, weight: .semibold), .paragraphStyle: paragraph])
            return
        }
        NSColor.black.setFill(); bounds.fill()
        NSImage(cgImage: frameImage, size: NSSize(width: frameImage.width, height: frameImage.height)).draw(in: videoRect, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
    }
    private func point(_ event: NSEvent, clamp: Bool = false) -> TouchLocation? {
        guard let image = frameImage, statusMessage == nil else { return nil }
        let p = convert(event.locationInWindow, from: nil), rect = videoRect
        guard let mapped = InputGeometry.coordinates(point: p, rect: rect, videoWidth: image.width, videoHeight: image.height, clamp: clamp) else { return nil }
        return TouchLocation(x: mapped.x, y: mapped.y, width: image.width, height: image.height)
    }
    override func mouseDown(with event: NSEvent) {
        guard activeTouch == nil, let point = point(event), let input else { return }
        window?.makeFirstResponder(self)
        activeTouch = point
        input(point.event(action: 0))
    }
    override func mouseDragged(with event: NSEvent) {
        guard activeTouch != nil, let point = point(event, clamp: true), let input else { return }
        activeTouch = point
        input(point.event(action: 2))
    }
    override func mouseUp(with event: NSEvent) {
        guard let activeTouch else { return }
        self.activeTouch = nil
        let released = point(event, clamp: true) ?? activeTouch.resized(to: frameImage)
        input?(released.event(action: 1))
    }
    override func rightMouseDown(with event: NSEvent) { if acceptsAndroidInput {input?(.back)} }
    override func scrollWheel(with event: NSEvent) {
        guard let location = point(event) else { return }
        input?(.scroll(x: location.x, y: location.y, width: location.width, height: location.height,
                       horizontal: Double(event.scrollingDeltaX) / 30, vertical: Double(event.scrollingDeltaY) / 30))
    }
    func androidKey(_ event: NSEvent) -> UInt32? {
        switch event.keyCode {
        case 36, 76: return 66
        case 48: return 61
        case 51: return 67
        case 117: return 112
        case 53: return 4
        case 123: return 21
        case 124: return 22
        case 125: return 20
        case 126: return 19
        case 115: return 122
        case 119: return 123
        case 116: return 92
        case 121: return 93
        default: return nil
        }
    }
    func key(_ code: UInt32, action: UInt8 = 0, meta: UInt32 = 0) { guard acceptsAndroidInput else {return};input?(.key(action: action, keycode: code, metastate: meta)) }
    override func keyDown(with event: NSEvent) {
        guard acceptsAndroidInput else { super.keyDown(with: event); return }
        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "v": if let text = NSPasteboard.general.string(forType: .string) { input?(.clipboard(text, paste: true)) }
            case "a": key(29, meta: 0x1000); key(29, action: 1, meta: 0x1000)
            case "c": key(31, meta: 0x1000); key(31, action: 1, meta: 0x1000)
            case "x": key(52, meta: 0x1000); key(52, action: 1, meta: 0x1000)
            default: super.keyDown(with: event)
            }
        } else if let code = androidKey(event), let input {
            if heldKeys[event.keyCode] == nil {
                guard !event.isARepeat else { return }
                let sharedKey = heldKeys.values.contains(code)
                heldKeys[event.keyCode] = code
                if sharedKey { return }
            }
            input(.key(action: 0, keycode: code, metastate: event.modifierFlags.contains(.shift) ? 1 : 0))
        }
        else if let chars = event.characters, !chars.isEmpty { input?(.text(chars)) }
    }
    override func keyUp(with event: NSEvent) {
        guard let code = heldKeys.removeValue(forKey: event.keyCode) else { super.keyUp(with: event); return }
        if !heldKeys.values.contains(code) { input?(.key(action: 1, keycode: code, metastate: 0)) }
    }
    @objc func copy(_ sender: Any?) { key(31, meta: 0x1000); key(31, action: 1, meta: 0x1000) }
    @objc func cut(_ sender: Any?) { key(52, meta: 0x1000); key(52, action: 1, meta: 0x1000) }
    @objc func paste(_ sender: Any?) { guard acceptsAndroidInput else {return};if let text = NSPasteboard.general.string(forType: .string) { input?(.clipboard(text, paste: true)) } }
    @objc override func selectAll(_ sender: Any?) { key(29, meta: 0x1000); key(29, action: 1, meta: 0x1000) }
}

@MainActor
final class NativeWindowController: NSWindowController, NSWindowDelegate {
    static var nextCascade: NSPoint = .zero
    let video = AndroidVideoView()
    private(set) var session: BridgeSession!
    let frameName: String
    var onClose: (() -> Void)?
    var resizing: DispatchWorkItem?
    var onFirstPresentation: (() -> Void)?
    private var reportedPresentation = false
    private var pendingBlankFrame:CGImage?
    private var firstBlankFrameAt: Double?
    private var blankNoticeTask: Task<Void,Never>?
    private var initialBlankFrames=0
    private var blankVideoNotice = false
    private var qaMetricsEnabled = false
    private var qaPreviewFrameProofEnabled = false
    private var qaMetricsSamples = 0
    private var qaMetricsLastTime = Double.leastNormalMagnitude
    private var opticalCorrection: (x:CGFloat,y:CGFloat,width:CGFloat,height:CGFloat)?
    convenience init(session: BridgeSession) {
        self.init(deviceSerial: session.descriptor.device.serial, application: session.descriptor.application, configuration: session.descriptor.configuration)
        attach(session)
    }
    init(deviceSerial: String, application: AndroidApplication, configuration config: SessionConfiguration, icon: NSImage? = nil) {
        frameName = "AndroidApp." + SHA256.hash(data: Data((deviceSerial + ":" + application.packageName).utf8)).map { String(format:"%02x",$0) }.joined()
        video.applicationName = application.name
        video.applicationIcon = icon
        let size = NSSize(width: CGFloat(config.width) * 0.65, height: CGFloat(config.height) * 0.65)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = application.name
        window.minSize = NSSize(width: 240, height: 240)
        window.contentView = video
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.managed, .fullScreenPrimary]
        super.init(window: window)
        window.center()
        Self.nextCascade = window.cascadeTopLeft(from: Self.nextCascade)
        if CompanionQAScope.current == nil, window.setFrameUsingName(frameName) {
            // A removed display must not strand the restored window offscreen.
            if let screen = window.screen ?? NSScreen.main {
                let visible = screen.visibleFrame
                var frame = window.frame
                frame.size.width = min(max(240,frame.width), visible.width)
                frame.size.height = min(max(240,frame.height), visible.height)
                frame.origin.x = min(max(frame.minX,visible.minX),visible.maxX-frame.width)
                frame.origin.y = min(max(frame.minY,visible.minY),visible.maxY-frame.height)
                window.setFrame(frame, display:false)
            }
        }
        if CompanionQAScope.current == nil { window.setFrameAutosaveName(frameName) }
        window.delegate = self
    }
    func attach(_ session: BridgeSession) {
        blankNoticeTask?.cancel(); blankNoticeTask = nil
        pendingBlankFrame = nil; firstBlankFrameAt = nil; initialBlankFrames = 0; blankVideoNotice = false
        video.frameImage = nil; video.statusMessage = nil; video.canRevealVideo = false; video.canRetry = false
        video.setRetryTitle("Retry")
        self.session = session
        video.loadingMessage = session.startupProgress ?? "Connecting to Android…"
        reportedPresentation = false
        let scope = CompanionQAScope.current
        let arguments = scope == nil ? [] : ProcessInfo.processInfo.arguments
        qaMetricsEnabled = arguments.contains("--companion-launch-trace")
        qaPreviewFrameProofEnabled = false
        if arguments.contains("--companion-preview-metrics"),
           CompanionPreviewObservation.matchesProbe(arguments: arguments, scope: scope),
           let packageIndex = arguments.firstIndex(of: "--launch"),
           arguments.indices.contains(packageIndex + 1) {
            let descriptor = session.descriptor
            qaPreviewFrameProofEnabled = descriptor.device.serial == scope?.serial
                && descriptor.configuration.backend == .native
                && descriptor.application.packageName == arguments[packageIndex + 1]
        }
        qaMetricsSamples = 0; qaMetricsLastTime = Double.leastNormalMagnitude
        if qaMetricsEnabled {
            let previous = session.onMetrics
            session.onMetrics = { [weak self, weak session] metrics in
                previous?(metrics)
                guard let self, let session, self.session === session else { return }
                self.recordQAMetrics(metrics)
            }
        }
        video.onRevealVideo={ [weak self] in
            guard let self,let image=self.pendingBlankFrame,self.session?.state == .running else {return}
            self.video.statusMessage=nil;self.video.canRevealVideo=false;self.blankVideoNotice=false
            self.video.frameImage=image;self.pendingBlankFrame=nil;self.blankNoticeTask?.cancel();self.blankNoticeTask=nil
            self.reportFirstPresentation()
            self.session?.recordClientEvent("native_blank_video_revealed",details:["window_number":String(self.window?.windowNumber ?? -1)])
            self.resizeDisplay()
        }
        video.input = { [weak session] event in session?.sendInput(event) }
        session.onStartupProgress = { [weak self, weak session] message in
            guard let self, let session, self.session === session else { return }
            self.video.loadingMessage = message
        }
        session.onFrame = { [weak self, weak session] frame in
            guard let self, let session, self.session === session else { return }
            let first = self.video.frameImage == nil
            if first && !StartupFrameVisibility.hasVisibleContent(frame) {
                self.initialBlankFrames += 1;self.pendingBlankFrame=frame
                if self.firstBlankFrameAt == nil {
                    self.firstBlankFrameAt=ProcessInfo.processInfo.systemUptime
                    self.blankNoticeTask=Task { [weak self] in
                        do {try await Task.sleep(for:.seconds(5))} catch {return}
                        guard let self,self.video.frameImage == nil,self.session?.state == .running else {return}
                        self.video.statusMessage="Android video is blank.\nThe app may still be starting.\nOpen Window → DroidAlly, then choose Help → Diagnostics."
                        self.blankVideoNotice=true;self.video.canRevealVideo=true
                    }
                }
                self.video.loadingMessage = session.descriptor.configuration.mirrorDeviceScreen
                    ? "Waiting for Android screen content…" : "Waiting for \(self.video.applicationName) to appear…"
                return
            }
            if self.blankVideoNotice {self.video.statusMessage=nil;self.blankVideoNotice=false}
            self.video.frameImage = frame;self.pendingBlankFrame=nil;self.video.canRevealVideo=false
            if first {
                let measuredContentUptime = self.qaPreviewFrameProofEnabled ? ProcessInfo.processInfo.systemUptime : nil
                self.reportFirstPresentation()
                self.blankNoticeTask?.cancel();self.blankNoticeTask=nil
                var details = ["window_number": String(self.window?.windowNumber ?? -1),
                               "initial_blank_frames": String(self.initialBlankFrames)]
                if let measuredContentUptime {
                    // Reuse the ordinary content event instead of logging
                    // periodic metrics on the measured startup path.
                    details["frames"] = String(session.metrics.frames)
                    details["config_fps"] = String(session.descriptor.configuration.maximumFramesPerSecond)
                    details["uptime"] = String(measuredContentUptime)
                }
                session.recordClientEvent("native_content_presented", details: details)
                self.resizeDisplay()
            }
        }
    }
    private func reportFirstPresentation() {
        guard !reportedPresentation else { return }
        reportedPresentation = true
        onFirstPresentation?()
    }
    private func recordQAMetrics(_ metrics: SessionMetrics, final: Bool = false) {
        guard qaMetricsEnabled, let session else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        guard qaMetricsSamples < (final ? 120 : 119), final || uptime - qaMetricsLastTime >= 1 else { return }
        qaMetricsSamples += 1; qaMetricsLastTime = uptime
        session.recordClientEvent("qa_video_metrics", details: ["frames": String(metrics.frames), "bytes": String(metrics.bytes), "width": String(metrics.width), "height": String(metrics.height), "uptime": String(uptime), "config_fps": String(session.descriptor.configuration.maximumFramesPerSecond), "final": String(final)])
    }
    func prepareExternalHandoff() {
        guard let window,let screen=NSScreen.screens.first else {return}
        // macOS may report the optical WindowServer rectangle, inset from the
        // true AppKit frame. Calibrate on our own same-style window, never a
        // hardcoded titlebar/shadow size or another application's geometry.
        if let info=(CGWindowListCopyWindowInfo(.optionIncludingWindow,CGWindowID(window.windowNumber)) as? [[String:Any]])?.first,
           let dictionary=info[kCGWindowBounds as String] as? [String:Any],let optical=CGRect(dictionaryRepresentation:dictionary as CFDictionary) {
            let actual=CGRect(x:window.frame.minX,y:screen.frame.maxY-window.frame.maxY,width:window.frame.width,height:window.frame.height)
            let delta=(x:actual.minX-optical.minX,y:actual.minY-optical.minY,width:actual.width-optical.width,height:actual.height-optical.height)
            if [delta.x,delta.y,delta.width,delta.height].allSatisfy({$0.isFinite && abs($0)<100}) {opticalCorrection=delta}
        }
        onClose=nil
        video.releaseAndroidInput()
        window.delegate=nil
        close()
    }
    func rememberExternalFrame(_ optical:CGRect) {
        guard let window, let main=NSScreen.screens.first,let delta=opticalCorrection else {return}
        let bounds=CGRect(x:optical.minX+delta.x,y:optical.minY+delta.y,width:optical.width+delta.width,height:optical.height+delta.height)
        window.setFrame(NSRect(x:bounds.minX,y:main.frame.maxY-bounds.maxY,width:bounds.width,height:bounds.height),display:false)
        if CompanionQAScope.current == nil { window.saveFrame(usingName:frameName) }
    }
    func resizeDisplay() {
        guard let session else { return }
        let size = video.bounds.size
        let scale = min(1.5, 1600 / max(size.width, size.height))
        session.resize(width: max(240, Int(size.width * scale) / 8 * 8), height: max(240, Int(size.height * scale) / 8 * 8))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    func windowDidResize(_ notification: Notification) {
        resizing?.cancel()
        if CompanionQAScope.current == nil { window?.saveFrame(usingName: frameName) }
        let item = DispatchWorkItem { [weak self] in self?.resizeDisplay() }
        resizing = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }
    func windowDidMove(_ notification: Notification) { if CompanionQAScope.current == nil { window?.saveFrame(usingName: frameName) } }
    func windowDidResignKey(_ notification: Notification) { video.releaseAndroidInput() }
    func windowWillClose(_ notification: Notification) { video.releaseAndroidInput(); if let session { recordQAMetrics(session.metrics, final: true) };blankNoticeTask?.cancel();blankNoticeTask=nil;if CompanionQAScope.current == nil { window?.saveFrame(usingName: frameName) }; resizing?.cancel(); onClose?() }
}
