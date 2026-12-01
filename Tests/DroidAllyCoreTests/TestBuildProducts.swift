import Foundation

enum TestBuildProducts {
    private final class BundleAnchor: NSObject {}

    /// SwiftPM puts executable products next to the test bundle, including
    /// when the caller selects a separate scratch path or release build.
    static let supervisor = Bundle(for: BundleAnchor.self).bundleURL
        .deletingLastPathComponent()
        .appendingPathComponent("DroidAllySupervisor", isDirectory: false)
}
