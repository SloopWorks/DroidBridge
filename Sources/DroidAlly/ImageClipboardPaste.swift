import AppKit
import Darwin
import DroidAllyCore
import ImageIO
import UniformTypeIdentifiers

enum ImageClipboardSource: Sendable {
    case bytes(Data)
    case file(URL)

    static let maximumSourceBytes = 48 * 1024 * 1024
    static let maximumSourcePixels = 32_000_000

    private static let imageTypes: [NSPasteboard.PasteboardType] = [
        .png, .tiff, .init(UTType.jpeg.identifier), .init(UTType.heic.identifier),
        .init(UTType.heif.identifier), .init(UTType.gif.identifier), .init(UTType.webP.identifier),
        .init(UTType.bmp.identifier),
    ]

    @MainActor
    static func read(from pasteboard: NSPasteboard) throws -> Self? {
        let items = pasteboard.pasteboardItems ?? []
        let images = items.compactMap { item -> (NSPasteboardItem, NSPasteboard.PasteboardType)? in
            guard let type = item.availableType(from: imageTypes) else { return nil }
            return (item, type)
        }
        if let (item, type) = images.first {
            guard images.count == 1 else { throw ImageClipboardPasteError.oneImage }
            guard let data = item.data(forType: type), !data.isEmpty else { throw ImageClipboardPasteError.unreadable }
            guard data.count <= maximumSourceBytes else { throw ImageClipboardPasteError.tooLarge }
            return .bytes(data)
        }
        let imageFiles = items.compactMap { item -> URL? in
            guard let value = item.string(forType: .fileURL), let url = URL(string: value),
                  url.isFileURL, url.path.hasPrefix("/"), !url.hasDirectoryPath,
                  UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true else { return nil }
            return url
        }
        if let file = imageFiles.first {
            guard items.count == 1 else { throw ImageClipboardPasteError.oneImage }
            if let host = file.host, !host.isEmpty, host.lowercased() != "localhost" {
                throw ImageClipboardPasteError.localFile
            }
            return .file(file)
        }
        return nil
    }
}

enum ImageClipboardPasteError: LocalizedError {
    case oneImage, localFile, unreadable, tooLarge

    var errorDescription: String? {
        switch self {
        case .oneImage: return "Copy one image at a time."
        case .localFile: return "Copy the image itself or a file stored on this Mac."
        case .unreadable: return "Couldn’t read the copied image. Try copying it again."
        case .tooLarge: return "The copied image is too large. Copy a smaller image and try again."
        }
    }
}

/// Image reads and encodes run serially away from AppKit and stop before transfer
/// if the originating video loses focus while work is queued.
actor ImageClipboardEncoder {
    static let shared = ImageClipboardEncoder()

    func png(from clipboard: ImageClipboardSource) throws -> Data {
        try Task.checkCancellation()
        let data: Data
        switch clipboard {
        case .bytes(let bytes): data = bytes
        case .file(let url): data = try readLocalFile(url)
        }
        guard data.count <= ImageClipboardSource.maximumSourceBytes else { throw ImageClipboardPasteError.tooLarge }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { throw ImageClipboardPasteError.unreadable }
        guard width <= ImageClipboardSource.maximumSourcePixels / height else {
            throw ImageClipboardPasteError.tooLarge
        }

        let thumbnail = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: ImageClipboardLimits.maximumDimension,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnail) else {
            throw ImageClipboardPasteError.unreadable
        }
        try Task.checkCancellation()
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            throw ImageClipboardPasteError.unreadable
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination), output.length > 0 else { throw ImageClipboardPasteError.unreadable }
        guard output.length <= ImageClipboardLimits.maximumBytes else { throw ImageClipboardPasteError.tooLarge }
        try Task.checkCancellation()
        return output as Data
    }

    private func readLocalFile(_ url: URL) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw ImageClipboardPasteError.unreadable }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }

        var filesystem = statfs()
        guard fstatfs(descriptor, &filesystem) == 0, filesystem.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw ImageClipboardPasteError.localFile
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size > 0 else {
            throw ImageClipboardPasteError.unreadable
        }
        let limit = ImageClipboardSource.maximumSourceBytes
        guard info.st_size <= limit else { throw ImageClipboardPasteError.tooLarge }
        guard let data = try? file.read(upToCount: limit + 1), !data.isEmpty else {
            throw ImageClipboardPasteError.unreadable
        }
        guard data.count <= limit else { throw ImageClipboardPasteError.tooLarge }
        return data
    }
}

@MainActor
final class ImageClipboardStatusView: NSView {
    private let label = NSTextField(wrappingLabelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.84).cgColor
        layer?.cornerRadius = 8
        isHidden = true
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.maximumNumberOfLines = 4
        label.setAccessibilityIdentifier("android.clipboard-image-status")
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ message: String) {
        label.stringValue = message
        isHidden = false
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: message,
            .priority: NSAccessibilityPriorityLevel.medium.rawValue,
        ])
    }
}
