import Darwin
import Foundation

/// A running wrapper keeps the same launch identity for preview, discovery and reconnect.
struct WrapperLaunchOptions {
    static let current = Self(
        resource: Bundle.main.url(forResource: "launch", withExtension: "json"),
        arguments: ProcessInfo.processInfo.arguments,
        wrapperFormat: Bundle.main.object(forInfoDictionaryKey: "DroidAllyWrapperFormat") as? Int
    )

    let isWrapper: Bool
    let isBundleWrapper: Bool
    let values: [String: String]

    init(resource: URL?, arguments: [String], wrapperFormat: Int? = nil) {
        isBundleWrapper = resource != nil || wrapperFormat == 2
        isWrapper = isBundleWrapper || arguments.contains("--wrapper")
        var values = resource.flatMap(Self.read) ?? [:]
        for (flag, key) in [("--launch", "package"), ("--serial", "serial"), ("--name", "name"), ("--backend", "backend")] {
            if let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) {
                values[key] = arguments[index + 1]
            }
        }
        if isWrapper, values["package"] == "" { values.removeValue(forKey: "package") }
        self.values = values
    }

    private static func read(_ resource: URL) -> [String: String]? {
        let limit = 16_384
        // Opening a substituted pipe must not block application startup.
        let descriptor = open(resource.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit,
              let data = try? file.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return try? JSONDecoder().decode([String: String].self, from: data)
    }
}
