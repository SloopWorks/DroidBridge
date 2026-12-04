import AppKit

enum PhoneMirrorState: Equatable {
    case noDevice, unauthorized, unavailable, waitingForDevice
    case starting, live, off, sleeping, separateWindow, failed(String)

    fileprivate var status: String {
        switch self {
        case .noDevice: return "No device connected"
        case .unauthorized: return "Authorization required"
        case .unavailable: return "Device unavailable"
        case .waitingForDevice: return "Waiting for Android"
        case .starting: return "Starting mirror"
        case .live: return "Connected and mirroring"
        case .off: return "Mirroring off"
        case .sleeping: return "Phone asleep"
        case .separateWindow: return "Phone screen in use"
        case .failed: return "Mirroring interrupted"
        }
    }

    fileprivate var placeholder: (symbol: String, title: String, detail: String) {
        switch self {
        case .noDevice:
            return ("iphone", "Connect your Android device", "Connect over USB or set up wireless debugging in Devices.")
        case .unauthorized:
            return ("lock.shield", "Authorize this Mac", "Unlock your phone and allow debugging when prompted.")
        case .unavailable:
            return ("iphone", "Reconnect your Android device", "Check your USB or wireless connection, then reconnect your phone.")
        case .waitingForDevice:
            return ("", "Android is getting ready", "Your screen will appear when Android finishes starting.")
        case .starting:
            return ("", "Opening your phone screen", "")
        case .live:
            return ("", "", "")
        case .off:
            return ("rectangle.on.rectangle.slash", "Screen mirroring is off", "Turn on Mirror screen to use your phone here.")
        case .sleeping:
            return ("moon.zzz", "Wake your phone", "Your screen will appear when your phone wakes.")
        case .separateWindow:
            return ("macwindow.on.rectangle", "Phone screen is open", "Use the other DroidAlly window to control your phone.")
        case .failed:
            return ("exclamationmark.circle", "Couldn’t mirror your phone", "Check your phone connection and try again.")
        }
    }
}

/// Retained presentation for the selected phone's native screen session.
@MainActor
final class PhoneMirrorView: NSView {
    let video = AndroidVideoView()
    var onEnabledChanged: ((Bool) -> Void)?
    var onBrowseApps: (() -> Void)?
    var onConnect: (() -> Void)?
    var onRetry: (() -> Void)?
    var onNavigation: ((UInt32) -> Void)?

    private let toggle = NSSwitch()
    private let titleLabel = NSTextField(labelWithString: "Phone Screen")
    private let statusLabel = NSTextField(labelWithString: "")
    private let statusSymbol = NSImageView()
    private let stage = PhoneMirrorStage()
    private let placeholder = NSStackView()
    private let placeholderIcon = NSImageView()
    private let placeholderTitle = NSTextField(labelWithString: "")
    private let placeholderDetail = NSTextField(wrappingLabelWithString: "")
    private let progress = NSProgressIndicator()
    private let connect = NSButton(title: "Open Devices", target: nil, action: nil)
    private let retry = NSButton(title: "Retry", target: nil, action: nil)
    private let browse = NSButton(title: "Browse Apps", target: nil, action: nil)
    private let hint = NSTextField(labelWithString: "Click to control. Tab to leave.")
    private var navigationButtons: [NSButton] = []
    private var currentState: PhoneMirrorState?
    private var currentModel: String?
    private var currentEnabled = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        video.isEmbedded = true
        video.setAccessibilityElement(true)
        video.setAccessibilityRole(.image)
        video.setAccessibilityIdentifier("phone-mirror.video")
        toggle.target = self
        toggle.action = #selector(changeEnabled)
        toggle.setAccessibilityLabel("Mirror screen")
        toggle.setAccessibilityIdentifier("phone-mirror.toggle")
        toggle.toolTip = "Automatically mirror the selected device when Phone Screen is open."

        titleLabel.font = .systemFont(ofSize: 25, weight: .bold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.font = .systemFont(ofSize: 12, weight: .medium)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.setAccessibilityIdentifier("phone-mirror.status")
        statusSymbol.imageScaling = .scaleProportionallyUpOrDown
        statusSymbol.setAccessibilityElement(false)
        statusSymbol.widthAnchor.constraint(equalToConstant: 8).isActive = true
        statusSymbol.heightAnchor.constraint(equalToConstant: 8).isActive = true
        let statusRow = NSStackView(views: [statusSymbol, statusLabel])
        statusRow.alignment = .centerY
        statusRow.spacing = 6
        let heading = NSStackView(views: [titleLabel, statusRow])
        heading.orientation = .vertical
        heading.alignment = .leading
        heading.spacing = 4
        let toggleLabel = NSTextField(labelWithString: "Mirror screen")
        toggleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        toggleLabel.setAccessibilityElement(false)
        let controls = NSStackView(views: [toggleLabel, toggle])
        controls.alignment = .centerY
        controls.spacing = 8
        let header = NSStackView(views: [heading, NSView(), controls])
        header.alignment = .centerY
        header.spacing = 16

        placeholderIcon.imageScaling = .scaleProportionallyUpOrDown
        placeholderIcon.contentTintColor = .secondaryLabelColor
        placeholderIcon.setAccessibilityElement(false)
        placeholderIcon.widthAnchor.constraint(equalToConstant: 36).isActive = true
        placeholderIcon.heightAnchor.constraint(equalToConstant: 36).isActive = true
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        progress.widthAnchor.constraint(equalToConstant: 20).isActive = true
        progress.heightAnchor.constraint(equalToConstant: 20).isActive = true
        placeholderTitle.font = .systemFont(ofSize: 17, weight: .semibold)
        placeholderTitle.alignment = .center
        placeholderDetail.font = .systemFont(ofSize: 13)
        placeholderDetail.textColor = .secondaryLabelColor
        placeholderDetail.alignment = .center
        placeholderDetail.maximumNumberOfLines = 3

        connect.target = self
        connect.action = #selector(openDevices)
        connect.bezelStyle = .rounded
        retry.target = self
        retry.action = #selector(retryMirror)
        retry.bezelStyle = .rounded
        retry.setAccessibilityIdentifier("phone-mirror.retry")
        placeholder.orientation = .vertical
        placeholder.alignment = .centerX
        placeholder.spacing = 10
        [placeholderIcon, progress, placeholderTitle, placeholderDetail, connect, retry].forEach(placeholder.addArrangedSubview)

        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        hint.lineBreakMode = .byTruncatingTail
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        browse.target = self
        browse.action = #selector(browseApps)
        browse.bezelStyle = .rounded
        browse.setAccessibilityIdentifier("phone-mirror.browse-apps")
        navigationButtons = [
            navigationButton("Back", symbol: "chevron.left", key: 4),
            navigationButton("Home", symbol: "circle", key: 3),
            navigationButton("Overview", symbol: "square", key: 187),
        ]
        let navigation = NSStackView(views: navigationButtons)
        navigation.alignment = .centerY
        navigation.spacing = 6
        let footer = NSView()

        for view in [header, stage, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        for view in [video, placeholder] {
            view.translatesAutoresizingMaskIntoConstraints = false
            stage.addSubview(view)
        }
        for view in [hint, navigation, browse] {
            view.translatesAutoresizingMaskIntoConstraints = false
            footer.addSubview(view)
        }

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            stage.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 16),
            stage.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            stage.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            stage.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -12),
            video.topAnchor.constraint(equalTo: stage.topAnchor, constant: 18),
            video.bottomAnchor.constraint(equalTo: stage.bottomAnchor, constant: -18),
            video.leadingAnchor.constraint(equalTo: stage.leadingAnchor, constant: 18),
            video.trailingAnchor.constraint(equalTo: stage.trailingAnchor, constant: -18),
            placeholder.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: stage.centerYAnchor),
            placeholder.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
            placeholder.widthAnchor.constraint(lessThanOrEqualTo: stage.widthAnchor, constant: -32),
            placeholderDetail.widthAnchor.constraint(equalTo: placeholder.widthAnchor),
            footer.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            footer.heightAnchor.constraint(equalToConstant: 28),
            hint.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            hint.trailingAnchor.constraint(lessThanOrEqualTo: navigation.leadingAnchor, constant: -10),
            hint.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            navigation.centerXAnchor.constraint(equalTo: footer.centerXAnchor),
            navigation.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            browse.leadingAnchor.constraint(greaterThanOrEqualTo: navigation.trailingAnchor, constant: 10),
            browse.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            browse.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
        ])

        present(.noDevice, model: nil, enabled: true)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    func present(_ state: PhoneMirrorState, model: String?, enabled: Bool) {
        guard state != currentState || model != currentModel || enabled != currentEnabled else { return }
        currentState = state
        currentModel = model
        currentEnabled = enabled

        let live = state == .live
        let pending = state == .starting || state == .waitingForDevice
        toggle.state = enabled ? .on : .off
        titleLabel.stringValue = model ?? "Phone Screen"
        titleLabel.toolTip = model
        statusLabel.stringValue = state.status
        statusSymbol.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
        statusSymbol.contentTintColor = live ? .systemGreen : .tertiaryLabelColor

        if !live && window?.firstResponder === video {
            window?.makeFirstResponder(toggle)
        }
        video.isHidden = !live
        hint.isHidden = !live
        for button in navigationButtons { button.isHidden = !live }

        placeholder.isHidden = live
        let message = state.placeholder
        placeholderIcon.image = message.symbol.isEmpty ? nil : NSImage(systemSymbolName: message.symbol, accessibilityDescription: nil)
        placeholderIcon.isHidden = pending || live
        placeholderTitle.stringValue = message.title
        placeholderDetail.stringValue = message.detail
        placeholderDetail.isHidden = message.detail.isEmpty
        if pending {
            progress.isHidden = false
            progress.startAnimation(nil)
        } else {
            progress.isHidden = true
            progress.stopAnimation(nil)
        }
        connect.isHidden = state != .noDevice && state != .unauthorized && state != .unavailable
        if case .failed(let reason) = state {
            retry.isHidden = false
            placeholderDetail.toolTip = reason
        } else {
            retry.isHidden = true
            placeholderDetail.toolTip = nil
        }
    }

    private func navigationButton(_ title: String, symbol: String, key: Int) -> NSButton {
        let button = NSButton(title: title, target: self, action: #selector(navigate(_:)))
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.tag = key
        button.setAccessibilityLabel("Android \(title)")
        return button
    }

    @objc private func changeEnabled() { onEnabledChanged?(toggle.state == .on) }
    @objc private func openDevices() { onConnect?() }
    @objc private func retryMirror() { onRetry?() }
    @objc private func browseApps() { onBrowseApps?() }
    @objc private func navigate(_ sender: NSButton) { onNavigation?(UInt32(sender.tag)) }
}

@MainActor
private final class PhoneMirrorStage: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let background = dark
            ? NSColor(srgbRed: 0.10, green: 0.11, blue: 0.12, alpha: 1)
            : NSColor(srgbRed: 0.90, green: 0.92, blue: 0.94, alpha: 1)
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        background.setFill()
        path.fill()
        NSColor.separatorColor.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
