import AppKit
import AVFoundation
import Vision
import ImageIO
import DroidAllyCore

private final class CompanionCameraDetector: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private var lastScan = 0.0
    private let onCode: @Sendable (String) -> Void

    init(onCode: @escaping @Sendable (String) -> Void) { self.onCode = onCode }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastScan > 0.3, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastScan = now
        let request = VNDetectBarcodesRequest(); request.symbologies = [.qr]
        do {
            try VNImageRequestHandler(cvPixelBuffer: buffer).perform([request])
            if let code = request.results?.compactMap(\.payloadStringValue).first { onCode(code) }
        } catch { /* A damaged frame can be retried; content is never logged. */ }
    }
}

/// Session configuration/start/stop are serialized off the main actor. AppKit
/// only observes the session through the public preview layer.
private final class CompanionCameraCapture: @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "DroidAlly.CompanionCamera")
    private let lock = NSLock()
    private var intent: UUID?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var detector: CompanionCameraDetector?

    func start(detector: CompanionCameraDetector, completion: @escaping @Sendable (Bool) -> Void) {
        let ticket = UUID()
        lock.withLock { intent = ticket }
        queue.async { [self] in
            guard lock.withLock({ intent == ticket }) else { return }
            if videoOutput == nil {
                guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else { completion(false); return }
                session.beginConfiguration(); session.sessionPreset = .medium; session.addInput(input)
                let output = AVCaptureVideoDataOutput(); output.alwaysDiscardsLateVideoFrames = true
                guard session.canAddOutput(output) else { session.removeInput(input); session.commitConfiguration(); completion(false); return }
                session.addOutput(output)
                session.commitConfiguration()
                videoOutput = output
            }
            guard lock.withLock({ intent == ticket }) else { return }
            self.detector = detector
            videoOutput?.setSampleBufferDelegate(detector, queue: queue)
            if !session.isRunning { session.startRunning() }
            guard lock.withLock({ intent == ticket }) else { return }
            completion(session.isRunning)
        }
    }

    func stop() {
        lock.withLock { intent = nil }
        queue.async { [self] in
            videoOutput?.setSampleBufferDelegate(nil, queue: nil)
            detector = nil
            if session.isRunning { session.stopRunning() }
        }
    }
}

@MainActor final class CompanionPairingScanner: NSWindowController, NSWindowDelegate {
    private static let instructions = "Scan with Camera, import a QR image, or paste the complete current pairing link. Its server fingerprint authenticates the phone; pairing still requires phone approval."
    private static let cameraDenied = "Camera access is off. Allow DroidAlly in System Settings → Privacy & Security → Camera, or import a QR image or paste the pairing link."
    private static let cameraRestricted = "This Mac restricts camera access. Import a QR image or paste the pairing link."
    private static let cameraUnavailable = "Camera scanning is unavailable. Import a QR image or paste the pairing link."

    struct Camera {
        let session: AVCaptureSession?
        let authorization: () -> AVAuthorizationStatus?
        let requestAccess: (@escaping @Sendable (Bool) -> Void) -> Void
        let start: (@escaping @Sendable (String) -> Void, @escaping @Sendable (Bool) -> Void) -> Void
        let stop: () -> Void
        var unavailableReason: String?

        static func live(isWrapper: Bool) -> Self {
            let blocker: String?
            if isWrapper {
                blocker = "Open the main DroidAlly app for camera scanning, or import a QR image or paste the pairing link here."
            } else if (Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") as? String)?.isEmpty != false {
                blocker = "Camera scanning is unavailable in this copy of DroidAlly. Import a QR image or paste the pairing link."
            } else {
                blocker = nil
            }
            if let blocker {
                return Self(session: nil, authorization: { nil }, requestAccess: { $0(false) },
                            start: { _, completion in completion(false) }, stop: {}, unavailableReason: blocker)
            }
            let capture = CompanionCameraCapture()
            return Self(session: capture.session, authorization: { AVCaptureDevice.authorizationStatus(for: .video) },
            requestAccess: { AVCaptureDevice.requestAccess(for: .video, completionHandler: $0) },
            start: { onCode, completion in capture.start(detector: CompanionCameraDetector(onCode: onCode), completion: completion) },
            stop: { capture.stop() })
        }
    }

    typealias ChooseImage = (NSWindow, @escaping (URL?) -> Void) -> (() -> Void)
    typealias ReadImage = (URL) async throws -> String

    let serial: String
    private let camera: Camera
    private let chooseImage: ChooseImage
    private let readImage: ReadImage
    private let preview = NSView()
    private let status = NSTextField(wrappingLabelWithString: CompanionPairingScanner.instructions)
    private let code = NSSecureTextField(string: "")
    private let cameraButton = NSButton(title: "Scan with Camera", target: nil, action: nil)
    private let imageButton = NSButton(title: "Import QR Image…", target: nil, action: nil)
    private let useCodeButton = NSButton(title: "Use Pairing Link", target: nil, action: nil)
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var finished = false
    private var cameraIntent: UUID?
    private var imageIntent: UUID?
    private var dismissImage: (() -> Void)?
    private var imageTask: Task<Void, Never>?
    private var cameraPermissionIssue: String?
    private var activationObserver: NSObjectProtocol?
    var onPairCode: ((CompanionPairCode) -> Void)?
    private var instructions: String { camera.unavailableReason ?? cameraPermissionIssue ?? Self.instructions }
    var connectionIssue: String? {
        didSet {
            guard !finished, connectionIssue != oldValue else { return }
            if connectionIssue != nil {
                stopCamera()
                cancelImage()
            }
            status.stringValue = connectionIssue ?? instructions
            updateControlAvailability()
        }
    }

    convenience init(serial: String, isWrapper: Bool = false) {
        self.init(serial: serial, camera: .live(isWrapper: isWrapper), chooseImage: Self.openImagePanel, readImage: Self.decodeImage)
    }

    init(serial: String, camera: Camera, chooseImage: @escaping ChooseImage, readImage: @escaping ReadImage) {
        self.serial = serial
        self.camera = camera
        self.chooseImage = chooseImage
        self.readImage = readImage
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 540), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Pair Android Companion"; window.contentMinSize = NSSize(width: 480, height: 380); window.contentView = LauncherBackground(); window.center()
        super.init(window: window); window.delegate = self
        cameraButton.target = self; cameraButton.action = #selector(scanCamera)
        imageButton.target = self
        imageButton.action = #selector(importImage)
        let actions = NSStackView(views: [cameraButton, imageButton]); actions.spacing = 8
        code.placeholderString = "Complete current pairing link from Android"; code.setAccessibilityLabel("Companion pairing link")
        useCodeButton.target = self
        useCodeButton.action = #selector(useManualCode)
        code.target = self; code.action = #selector(useManualCode); code.nextKeyView = useCodeButton
        let manual = NSStackView(views: [code, useCodeButton]); manual.spacing = 8
        preview.wantsLayer = true; preview.layer?.backgroundColor = NSColor.black.cgColor
        preview.heightAnchor.constraint(equalToConstant: 280).isActive = true
        preview.setAccessibilityLabel("QR camera preview")
        preview.isHidden = true
        status.maximumNumberOfLines = 0; status.lineBreakMode = .byWordWrapping; status.setAccessibilityLabel("Pairing scanner status")
        status.stringValue = instructions
        let heading = NSTextField(wrappingLabelWithString: "On Android, open DroidAlly → Pair a New Mac. Import its QR or paste the complete pairing link, including the server fingerprint. The link expires after two minutes and differs from the six-digit wireless debugging code.")
        let content = NSStackView(views: [heading, status, actions, preview, manual]); content.orientation = .vertical; content.alignment = .leading; content.spacing = 15
        content.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.drawsBackground = false; scroll.translatesAutoresizingMaskIntoConstraints = false
        let document = LauncherDocumentView(); document.translatesAutoresizingMaskIntoConstraints = false; document.addSubview(content); scroll.documentView = document; window.contentView?.addSubview(scroll)
        if let view = window.contentView { NSLayoutConstraint.activate([scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor), scroll.topAnchor.constraint(equalTo: view.topAnchor), scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor)]) }
        NSLayoutConstraint.activate([document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor), content.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 22), content.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -22), content.topAnchor.constraint(equalTo: document.topAnchor, constant: 22), content.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -22)])
        for child in content.arrangedSubviews { child.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true }
        refreshCameraAuthorization()
        activationObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshCameraAuthorization() }
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) } }

    private func refreshCameraAuthorization() {
        guard !finished, camera.unavailableReason == nil else {
            updateControlAvailability()
            return
        }
        showCameraAuthorization(camera.authorization())
    }

    private func showCameraAuthorization(_ authorization: AVAuthorizationStatus?) {
        let previous = cameraPermissionIssue
        if let authorization {
            switch authorization {
            case .denied: cameraPermissionIssue = Self.cameraDenied
            case .restricted: cameraPermissionIssue = Self.cameraRestricted
            case .authorized, .notDetermined: cameraPermissionIssue = nil
            @unknown default: cameraPermissionIssue = Self.cameraUnavailable
            }
        } else {
            cameraPermissionIssue = Self.cameraUnavailable
        }
        if cameraPermissionIssue != nil { stopCamera() }
        if previous != cameraPermissionIssue, connectionIssue == nil, imageIntent == nil {
            status.stringValue = instructions
        }
        updateControlAvailability()
    }

    @objc private func useManualCode() {
        accept(code.stringValue)
    }
    private func accept(_ text: String) {
        guard !finished else { return }
        if let connectionIssue { status.stringValue = connectionIssue; return }
        do {
            let value = try CompanionPairCode(text)
            finish()
            onPairCode?(value)
            close()
        } catch { status.stringValue = error.localizedDescription }
    }
    @objc private func scanCamera() {
        guard !finished, connectionIssue == nil, cameraIntent == nil, imageIntent == nil else { return }
        if let blocker = camera.unavailableReason { status.stringValue = blocker; return }
        let authorization = camera.authorization()
        showCameraAuthorization(authorization)
        if let cameraPermissionIssue {
            status.stringValue = cameraPermissionIssue
            return
        }
        switch authorization {
        case .authorized?, .notDetermined?:
            let intent = UUID()
            cameraIntent = intent
            updateControlAvailability()
            if authorization == .authorized {
                startCamera(intent: intent)
            } else {
                status.stringValue = "Waiting for camera permission…"
                camera.requestAccess { [weak self] allowed in
                    Task { @MainActor in
                        guard let self, self.cameraIntent == intent else { return }
                        if allowed {
                            self.startCamera(intent: intent)
                        } else {
                            self.showCameraAuthorization(self.camera.authorization() == .restricted ? .restricted : .denied)
                        }
                    }
                }
            }
        default: break
        }
    }
    private func startCamera(intent: UUID) {
        status.stringValue = "Starting camera…"
        camera.start({ [weak self] value in
            Task { @MainActor in
                guard let self, self.cameraIntent == intent else { return }
                self.accept(value)
            }
        }, { [weak self] running in
            Task { @MainActor in
                guard let self, self.cameraIntent == intent else { return }
                guard running else {
                    self.stopCamera()
                    self.status.stringValue = "No usable camera was found. Import a QR image or paste the pairing link."
                    self.updateControlAvailability()
                    return
                }
                if let session = self.camera.session {
                    let layer = AVCaptureVideoPreviewLayer(session: session)
                    layer.videoGravity = .resizeAspectFill
                    layer.frame = self.preview.bounds
                    layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
                    self.preview.layer?.addSublayer(layer)
                    self.previewLayer = layer
                    self.preview.isHidden = false
                }
                self.status.stringValue = "Point the camera at the current pairing QR code on the phone. No camera image is stored or sent."
            }
        })
    }

    private func stopCamera() {
        guard cameraIntent != nil else { return }
        cameraIntent = nil
        camera.stop()
        previewLayer?.removeFromSuperlayer()
        previewLayer = nil
        preview.isHidden = true
    }

    @objc private func importImage() {
        guard !finished, connectionIssue == nil, imageIntent == nil, let window else { return }
        stopCamera()
        status.stringValue = instructions
        let intent = UUID()
        imageIntent = intent
        updateControlAvailability()
        let dismiss = chooseImage(window) { [weak self] url in self?.pickedImage(url, intent: intent) }
        if imageIntent == intent, imageTask == nil { dismissImage = dismiss }
    }

    private func pickedImage(_ url: URL?, intent: UUID) {
        guard imageIntent == intent else { return }
        dismissImage = nil
        guard let url else {
            imageIntent = nil
            status.stringValue = instructions
            updateControlAvailability()
            return
        }
        status.stringValue = "Reading QR image…"
        imageTask = Task { [weak self, readImage] in
            let result: Result<String, Error>
            do { result = .success(try await readImage(url)) }
            catch { result = .failure(error) }
            guard let self, !Task.isCancelled, self.imageIntent == intent else { return }
            self.imageIntent = nil
            self.imageTask = nil
            self.updateControlAvailability()
            switch result {
            case .success(let code): self.accept(code)
            case .failure(let error): self.status.stringValue = error.localizedDescription
            }
        }
    }

    private static func openImagePanel(in window: NSWindow, onSelection: @escaping (URL?) -> Void) -> (() -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .heic, .tiff]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { result in onSelection(result == .OK ? panel.url : nil) }
        return { [weak window, weak panel] in
            guard let window, let panel, panel.sheetParent === window else { return }
            window.endSheet(panel, returnCode: .cancel)
        }
    }

    private static func decodeImage(_ url: URL) async throws -> String {
        let reader = Task.detached(priority: .userInitiated) { try CompanionQRImageReader.read(url) }
        return try await withTaskCancellationHandler(operation: { try await reader.value }, onCancel: { reader.cancel() })
    }

    private func cancelImage() {
        imageIntent = nil
        imageTask?.cancel()
        imageTask = nil
        let dismiss = dismissImage
        dismissImage = nil
        dismiss?()
    }

    private func updateControlAvailability() {
        let ready = !finished && connectionIssue == nil
        cameraButton.isEnabled = ready && camera.unavailableReason == nil && cameraPermissionIssue == nil && cameraIntent == nil && imageIntent == nil
        imageButton.isEnabled = ready && imageIntent == nil
        useCodeButton.isEnabled = ready
        cameraButton.toolTip = connectionIssue ?? camera.unavailableReason ?? cameraPermissionIssue
        cameraButton.setAccessibilityHelp(cameraButton.toolTip)
        for button in [imageButton, useCodeButton] { button.toolTip = connectionIssue; button.setAccessibilityHelp(connectionIssue) }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        activationObserver = nil
        stopCamera()
        cancelImage()
        code.stringValue = ""
        updateControlAvailability()
    }

    func windowWillClose(_ notification: Notification) { finish() }
}
