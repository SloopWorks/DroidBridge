import Foundation
import CryptoKit
import DroidAllyCore

/// Installs only DroidAlly's own per-user job, after an explicit onboarding
/// request. Immutable generation paths never overwrite a mapped executable.
enum DeviceOnboardingAgent {
    struct LaunchAgentOperations: Sendable {
        let run: @Sendable ([String], TimeInterval) async throws -> String
        let processPath: @Sendable (Int32) -> String?
        let requirePolicySafe: @Sendable (ManagedAppsPaths) async throws -> Void

        static let system = Self(run: { arguments, timeout in
            try await ProcessRunner.run("/bin/launchctl", arguments: arguments, timeout: timeout).output
        }, processPath: { pid in
            var path = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
            return String(cString: path)
        }, requirePolicySafe: { try await CoreAvailabilityAuthority.requireCompanionPolicySafe(paths: $0) })
    }

    static var label: String { CoreAvailabilityAuthority.label }
    static var plistURL: URL { CoreAvailabilityAuthority.plistURL }
    static func digest(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom:url); defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount:1_048_576), !data.isEmpty { hash.update(data:data) }
        return hash.finalize().map { String(format:"%02x",$0) }.joined()
    }
    static func ensureInstalled(hostBundleURL: URL, toolchain: Toolchain, paths: ManagedAppsPaths,
                                maintaining preferences: QuickOpenPreferences? = nil,
                                operations: LaunchAgentOperations = .system) async throws {
        let runtime = hostBundleURL.appendingPathComponent("Contents/Resources/Runtime")
        let packaged = runtime.appendingPathComponent("bin/DroidAllyAvailability")
        let sibling = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("DroidAllyAvailability")
        let developer = URL(fileURLWithPath:FileManager.default.currentDirectoryPath+"/.build/debug/DroidAllyAvailability")
        guard let helper = [packaged,sibling,developer].compactMap({$0}).first(where:{FileManager.default.isExecutableFile(atPath:$0.path)}) else { throw BridgeError.message("Availability helper is missing. Build or reinstall DroidAlly.") }
        let adb = URL(fileURLWithPath:toolchain.adb)
        let parent = paths.privateRoot.appendingPathComponent("availability/generations")
        let installLease = try await AvailabilityRuntimeStore.lock(parent: parent)
        defer { withExtendedLifetime(installLease) {} }
        try Task.checkCancellation()
        let configuration = plistURL
        let existing = try configurationIfPresent(configuration)
        let pinned = try existing.map { try installedExecutable($0, parent: parent).deletingLastPathComponent() }
        let domain = "gui/\(getuid())", job = domain + "/" + label
        if let preferences {
            guard try QuickOpenPreferences.load() == preferences else { return }
            _ = try await runningMaintenanceJob(domain: domain, job: job, executable: pinned?.appendingPathComponent("DroidAllyAvailability"), operations: operations)
        }
        let destination = try await AvailabilityRuntimeStore.prepare(parent: parent, helper: helper, adb: adb, preservedGeneration: pinned)
        let executable = destination.appendingPathComponent("DroidAllyAvailability")
        let scope = CompanionQAScope.current
        var arguments = [executable.path,"--adb",destination.appendingPathComponent("adb").path,"--private-root",paths.privateRoot.path,"--active-root",paths.activeRoot.path,"--preferences",DroidAllyPreferences.defaultURL.path,"--log",paths.privateRoot.appendingPathComponent("availability/availability.jsonl").path]
        if let scope { arguments += ["--companion-qa-root", scope.root.path, "--serial", scope.serial] }
        let plist: [String:Any] = ["Label":label,"ProgramArguments":arguments,"RunAtLoad":true,"KeepAlive":true,"ThrottleInterval":30,"ProcessType":"Background","StandardOutPath":"/dev/null","StandardErrorPath":"/dev/null","AssociatedBundleIdentifiers":["com.sloopworks.droidally"],"EnvironmentVariables":["ADB_MDNS":"0"]]
        if let existing, existing["ProgramArguments"] as? [String] == arguments,
           existing["AssociatedBundleIdentifiers"] as? [String] == ["com.sloopworks.droidally"],
           (existing["EnvironmentVariables"] as? [String:String])?["ADB_MDNS"] == "0",
           let running = try? await operations.run(["print", job], 3), let pid = loadedPID(running),
           operations.processPath(pid) == executable.path {
            try await operations.requirePolicySafe(paths); return
        }
        let launchAgents = plistURL.deletingLastPathComponent()
        if scope != nil {
            try CompanionBrokerIPC.prepareDirectory(launchAgents)
        } else {
            try FileManager.default.createDirectory(at:launchAgents,withIntermediateDirectories:true)
        }
        let data = try PropertyListSerialization.data(fromPropertyList:plist,format:.xml,options:0)
        let previous: String?
        if let preferences {
            previous = try await runningMaintenanceJob(domain: domain, job: job, executable: pinned?.appendingPathComponent("DroidAllyAvailability"), operations: operations)
            guard try QuickOpenPreferences.load() == preferences else { return }
        } else {
            previous = try? await operations.run(["print", job], 3)
        }
        let previousOwner = previous.flatMap(loadedPID).flatMap(CompanionBrokerOwner.live)
        let mayEnable = scope == nil && preferences == nil
        let saveBeforeStopping = preferences != nil
        try await completeJobReplacement {
            // Once an automatic upgrade starts, the next login must also use
            // the verified new generation if launchd cannot finish the switch.
            if saveBeforeStopping { try writeConfiguration(data, to: configuration) }
            if previous != nil {
                _ = try await operations.run(["bootout", job], 5)
            }
            if let previousOwner {
                let deadline = Date().addingTimeInterval(15)
                while previousOwner.isAlive {
                    guard Date() < deadline else { throw BridgeError.message("The previous availability service is still stopping. Retry after it exits.") }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            if !saveBeforeStopping { try writeConfiguration(data, to: configuration) }
            if mayEnable {
                _ = try await operations.run(["enable", job], 5)
            }
            _ = try await operations.run(["bootstrap", domain, configuration.path], 10)
            let deadline = Date().addingTimeInterval(5)
            while true {
                do { try await operations.requirePolicySafe(paths); break }
                catch { guard Date() < deadline else { throw error }; try await Task.sleep(nanoseconds: 100_000_000) }
            }
        }
    }

    private static func writeConfiguration(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func configurationIfPresent(_ url: URL) throws -> [String: Any]? {
        var metadata = stat()
        if lstat(url.path, &metadata) != 0, errno == ENOENT { return nil }
        guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_uid == geteuid(), metadata.st_mode & 0o022 == 0,
              metadata.st_size <= 65_536,
              let configuration = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any],
              configuration["Label"] as? String == label else {
            throw BridgeError.message("Availability service configuration could not be verified. It was kept as found.")
        }
        return configuration
    }

    private static func installedExecutable(_ configuration: [String: Any], parent: URL) throws -> URL {
        guard let first = (configuration["ProgramArguments"] as? [String])?.first else {
            throw BridgeError.message("Availability service configuration is missing its executable.")
        }
        let executable = URL(fileURLWithPath: first).standardizedFileURL
        guard executable.lastPathComponent == "DroidAllyAvailability",
              executable.deletingLastPathComponent().deletingLastPathComponent().path == parent.standardizedFileURL.path else {
            throw BridgeError.message("Availability service points outside its owned store. Its configuration was kept as found.")
        }
        // Preserve the spelling launchd uses, including /private/tmp in QA.
        return URL(fileURLWithPath: first)
    }

    private static func loadedPID(_ output: String) -> Int32? {
        let line = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix("pid = ") }
        guard let line, let pid = Int32(line.dropFirst(6)), pid > 1 else { return nil }
        return pid
    }

    private static func runningMaintenanceJob(domain: String, job: String, executable: URL?, operations: LaunchAgentOperations) async throws -> String {
        let settings = try await operations.run(["print-disabled", domain], 3)
        try requireEnabledForMaintenance(settings)
        guard let executable,
              let loaded = try? await operations.run(["print", job], 3),
              let pid = loadedPID(loaded) else {
            throw BridgeError.message("The automatic opening service is not running. Retry saving to set it up again.")
        }
        guard operations.processPath(pid) == executable.path else {
            throw BridgeError.message("The running availability service could not be matched to its saved executable. Retry saving from Settings.")
        }
        return loaded
    }

    static func requireEnabledForMaintenance(_ settings: String, serviceLabel: String = label) throws {
        let key = "\"\(serviceLabel)\""
        let lines = settings.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.contains("disabled services = {") else {
            throw BridgeError.message("DroidAlly couldn’t verify whether automatic opening is enabled in macOS.")
        }
        if let record = lines.first(where: { $0.hasPrefix(key) }), record != "\(key) => enabled", record != "\(key) => false" {
            throw BridgeError.message("macOS has disabled automatic opening. Check System Settings → General → Login Items & Extensions before retrying.")
        }
    }

    /// Cancel can stop preparing a generation. Once we start replacing the
    /// owned job, keep the install lease until the bounded replacement settles.
    static func completeJobReplacement(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        try Task.checkCancellation()
        try await Task.detached(priority: .utility, operation: operation).value
        try Task.checkCancellation()
    }
}
