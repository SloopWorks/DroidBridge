import Foundation
import CryptoKit
import Darwin

public enum CompanionBrokerInstaller {
    /// Independent from Spotlight onboarding and its historical generation cap.
    /// Stage only the broker and a hash-bound portable ADB cohort, never app content.
    public static func ensureInstalled(executable: URL, adb: URL? = nil) async throws {
        try await Task.detached(priority: .utility) {
            try CompanionBrokerIPC.prepareDirectory()
            _ = try CompanionBrokerIPC.nonce(create: true)
            let root = CompanionBrokerIPC.directory
            let lock = open(root.appendingPathComponent("install.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
            guard lock >= 0 else { throw CompanionBoundaryError("install_unavailable", "Companion service installation lock is unavailable.") }
            defer { close(lock) }
            var lockInfo = stat()
            guard fstat(lock, &lockInfo) == 0, lockInfo.st_uid == geteuid(), lockInfo.st_mode & S_IFMT == S_IFREG, lockInfo.st_mode & 0o077 == 0 else { throw CompanionBoundaryError("unsafe_install_lock", "Companion installation lock has unsafe ownership.") }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw CompanionBoundaryError("install_busy", "Another DroidAlly process is updating the companion service.", retryable: true) }
            defer { flock(lock, LOCK_UN) }
            let adbSource = adb ?? executable.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/Runtime/bin/adb")
            for file in [executable, adbSource] {
                var info = stat()
                guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size < 128 * 1024 * 1024,
                      FileManager.default.isExecutableFile(atPath: file.path) else { throw CompanionBoundaryError("invalid_broker_runtime", "The packaged companion service or ADB helper is unavailable.") }
            }
            let runtime = try ADBPortableRuntime.inventory(adb: adbSource)
            try await runtime.verifyLoadClosure()
            let generation = try identity(executable: executable, adb: adbSource, suffix: runtime.identitySuffix)
            let generations = root.appendingPathComponent("generations", isDirectory: true)
            try CompanionBrokerIPC.prepareDirectory(generations)
            let plistURL = CompanionBrokerIPC.launchAgentURL
            let agents = plistURL.deletingLastPathComponent()
            let pinned = try configuredGeneration(plistURL: plistURL, parent: generations)
            let target = generations.appendingPathComponent(generation, isDirectory: true)
            if !FileManager.default.fileExists(atPath: target.path) {
                // Admission happens before copying. Never remove a generation holding a live lease.
                let entries = try boundedEntries(generations, maximum: 64)
                var count = entries.count
                if count >= 4, entries.contains(where: isAbandonedStageName) {
                    // A stage was never published. Recover only bytes that can
                    // be attributed to this verified package's exact cohort.
                    _ = try await ProcessRunner.run("/usr/bin/codesign", arguments: ["--verify", "--strict", executable.path], timeout: 10)
                    let resources = try stagingInventory(executable: executable, runtime: runtime)
                    let deadline = ProcessInfo.processInfo.systemUptime + 8
                    for stage in entries where isAbandonedStageName(stage) {
                        guard ProcessInfo.processInfo.systemUptime < deadline else { break }
                        if await recoverStage(stage, matching: resources, deadline: deadline, inUse: { files, timeout in
                            try await referenced(files, timeout: timeout, excludingInspector: true)
                        }) { count -= 1 }
                    }
                }
                let leases = root.appendingPathComponent("leases", isDirectory: true)
                try CompanionBrokerIPC.prepareDirectory(leases)
                for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where count >= 4 {
                    guard validGeneration(entry.lastPathComponent), entry.standardizedFileURL.path != pinned?.standardizedFileURL.path else { continue }
                    do {
                        try await validateGeneration(entry, identity: entry.lastPathComponent)
                        let lease = try AvailabilityRuntimeLease.acquire(url: leases.appendingPathComponent(entry.lastPathComponent + ".lock"), exclusive: true, wait: 0)
                        defer { withExtendedLifetime(lease) {} }
                        let files = try mappedFiles(entry)
                        guard try await !referenced(files) else { continue }
                        let retired = generations.appendingPathComponent("retiring-" + entry.lastPathComponent + "-" + UUID().uuidString)
                        try FileManager.default.moveItem(at: entry, to: retired)
                        do {
                            try await validateGeneration(retired, identity: entry.lastPathComponent)
                            guard try await !referenced(mappedFiles(retired)) else {
                                try FileManager.default.moveItem(at: retired, to: entry); continue
                            }
                            try FileManager.default.removeItem(at: retired); count -= 1
                        } catch {
                            if !FileManager.default.fileExists(atPath: entry.path) { try? FileManager.default.moveItem(at: retired, to: entry) }
                            throw error
                        }
                    } catch { continue }
                }
                guard count < 4 else { throw CompanionBoundaryError("broker_generation_capacity", "The companion runtime store is full. Quit older copies of DroidAlly and retry. If setup is still blocked, contact DroidAlly support for help with the retained runtime files.", retryable: true) }
                let stage = generations.appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: stage) }
                try FileManager.default.copyItem(at: executable, to: stage.appendingPathComponent("DroidAllyCompanionBroker"))
                try runtime.copy(to: stage)
                try await validateGeneration(stage, identity: generation)
                try FileManager.default.moveItem(at: stage, to: target)
            }
            try CompanionBrokerIPC.prepareDirectory(target)
            try await validateGeneration(target, identity: generation)
            if CompanionQAScope.current != nil {
                try CompanionBrokerIPC.prepareDirectory(agents)
            } else {
                try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
            }
            var st = stat()
            guard lstat(agents.path, &st) == 0, st.st_uid == geteuid(), st.st_mode & S_IFMT == S_IFDIR else { throw CompanionBoundaryError("unsafe_launchagents", "The user LaunchAgents folder has unsafe ownership.") }
            var arguments = [target.appendingPathComponent("DroidAllyCompanionBroker").path]
            if let scope = CompanionQAScope.current { arguments += ["--companion-qa-root", scope.root.path, "--serial", scope.serial] }
            let plist: [String: Any] = ["Label": CompanionBrokerIPC.serviceName,
                "ProgramArguments": arguments,
                "MachServices": [CompanionBrokerIPC.serviceName: true], "RunAtLoad": true,
                "AssociatedBundleIdentifiers": ["com.sloopworks.droidally"],
                "KeepAlive": ["SuccessfulExit": false], "ThrottleInterval": 10,
                "EnvironmentVariables": ["DROIDALLY_ADB": target.appendingPathComponent("adb").path, "ADB_MDNS": "0"]]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            let old = try? Data(contentsOf: plistURL)
            if old != data {
                if FileManager.default.fileExists(atPath: plistURL.path) {
                    guard lstat(plistURL.path, &st) == 0, st.st_uid == geteuid(), st.st_mode & S_IFMT == S_IFREG else { throw CompanionBoundaryError("unsafe_launchagent", "The companion LaunchAgent has unsafe ownership.") }
                }
                // Do not publish the replacement plist while an old owner is
                // still stopping. A timeout must remain retryable against the
                // original pin rather than making unchanged-byte retry skip it.
                try await stopPrevious()
                try data.write(to: plistURL, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: plistURL.path)
            }
            try await install(plistURL)
        }.value
    }
    /// A generation lease is outside the immutable cohort. Startup refuses an
    /// unsafe/missing lease instead of silently allowing live-runtime pruning.
    public static func holdRunning(executable: URL) throws -> AvailabilityRuntimeLease? {
        let generation = executable.deletingLastPathComponent()
        guard validGeneration(generation.lastPathComponent), generation.deletingLastPathComponent().lastPathComponent == "generations" else { return nil }
        let leases = generation.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("leases")
        try CompanionBrokerIPC.prepareDirectory(leases)
        return try AvailabilityRuntimeLease.acquire(url: leases.appendingPathComponent(generation.lastPathComponent + ".lock"), exclusive: false, wait: 0)
    }
    private static func validGeneration(_ name: String) -> Bool { ADBPortableRuntime.validHash(name) }

    private static func boundedEntries(_ directory: URL, maximum: Int) throws -> [URL] {
        var failure: Error?
        guard let iterator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil,
                                                            options: [.skipsSubdirectoryDescendants],
                                                            errorHandler: { _, error in failure = error; return false }) else {
            throw CompanionBoundaryError("broker_runtime_unknown", "The companion runtime directory could not be read.")
        }
        var entries: [URL] = []
        for case let entry as URL in iterator {
            guard entries.count < maximum else {
                throw CompanionBoundaryError("broker_generation_capacity", "The companion runtime store contains more entries than DroidAlly can verify. Contact DroidAlly support for help with the retained runtime files.")
            }
            entries.append(entry)
        }
        if let failure { throw failure }
        return entries
    }

    private static func isAbandonedStageName(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        guard name.hasPrefix("staging-") else { return false }
        let suffix = String(name.dropFirst("staging-".count))
        return UUID(uuidString: suffix)?.uuidString == suffix
    }

    private static func stagingInventory(executable: URL, runtime: ADBPortableRuntime) throws -> [String: ADBPortableRuntime.File] {
        var metadata = stat()
        guard lstat(executable.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size > 0, metadata.st_size < 128 * 1024 * 1024 else {
            throw CompanionBoundaryError("invalid_broker_runtime", "The source companion service could not be verified for runtime recovery.")
        }
        let broker = ADBPortableRuntime.File(name: "DroidAllyCompanionBroker",
                                             sha256: try AvailabilityRuntimeStore.digest(executable), size: metadata.st_size)
        return Dictionary(uniqueKeysWithValues: (runtime.files + [broker]).map { ($0.name, $0) })
    }

    private struct StagedFile {
        let name: String
        let handle: FileHandle
        let metadata: stat
    }

    /// The caller holds the install lock. A no-follow directory descriptor
    /// anchors operations, and unverified entries are never removed recursively.
    static func recoverStage(_ stage: URL, matching resources: [String: ADBPortableRuntime.File], deadline: TimeInterval,
                             inUse: ([URL], TimeInterval) async throws -> Bool) async -> Bool {
        guard isAbandonedStageName(stage) else { return false }
        let directory = open(stage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return false }
        defer { close(directory) }
        var original = stat()
        guard fstat(directory, &original) == 0, original.st_uid == geteuid(), original.st_mode & 0o7777 == 0o700 else { return false }
        do {
            let entries = try boundedEntries(stage, maximum: resources.count)
            var files: [StagedFile] = []
            for entry in entries {
                guard let expected = resources[entry.lastPathComponent],
                      let file = try verifiedStagedFile(directory, expected: expected, deadline: deadline) else { return false }
                files.append(file)
            }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0, try await !inUse([stage] + entries, min(5, remaining)) else { return false }

            var onDisk = stat()
            guard ProcessInfo.processInfo.systemUptime < deadline,
                  lstat(stage.path, &onDisk) == 0, unchanged(original, onDisk),
                  Set(try boundedEntries(stage, maximum: resources.count)) == Set(entries) else { return false }
            for file in files {
                guard fstatat(directory, file.name, &onDisk, AT_SYMLINK_NOFOLLOW) == 0,
                      unchanged(file.metadata, onDisk) else { return false }
            }
            // Retain the descriptors until removal so an unlinked file's inode
            // cannot be reused during the final ownership check.
            return withExtendedLifetime(files) {
                for file in files where unlinkat(directory, file.name, 0) != 0 { return false }
                return rmdir(stage.path) == 0
            }
        } catch { return false }
    }

    private static func verifiedStagedFile(_ directory: Int32, expected: ADBPortableRuntime.File,
                                           deadline: TimeInterval) throws -> StagedFile? {
        let descriptor = openat(directory, expected.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var before = stat(), after = stat()
        guard fstat(descriptor, &before) == 0, before.st_uid == geteuid(), before.st_mode & S_IFMT == S_IFREG,
              before.st_nlink == 1, before.st_mode & 0o7022 == 0, before.st_size == expected.size else { return nil }
        var hash = SHA256(), offset: Int64 = 0
        while offset < expected.size {
            guard ProcessInfo.processInfo.systemUptime < deadline,
                  let bytes = try handle.read(upToCount: Int(min(1_048_576, expected.size - offset))),
                  !bytes.isEmpty else { return nil }
            hash.update(data: bytes)
            offset += Int64(bytes.count)
        }
        guard fstat(descriptor, &after) == 0, unchanged(before, after),
              hash.finalize().map({ String(format: "%02x", $0) }).joined() == expected.sha256 else { return nil }
        return StagedFile(name: expected.name, handle: handle, metadata: before)
    }

    private static func unchanged(_ before: stat, _ after: stat) -> Bool {
        before.st_dev == after.st_dev && before.st_ino == after.st_ino && before.st_mode == after.st_mode &&
            before.st_uid == after.st_uid && before.st_nlink == after.st_nlink && before.st_size == after.st_size &&
            before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec &&
            before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec && before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
    }
    private static func configuredGeneration(plistURL: URL, parent: URL) throws -> URL? {
        var metadata = stat()
        if lstat(plistURL.path, &metadata) != 0 {
            guard errno == ENOENT else { throw CompanionBoundaryError("unsafe_launchagent", "The companion service configuration is unreadable.") }
            return nil
        }
        guard metadata.st_uid == geteuid(), metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_nlink == 1, metadata.st_mode & 0o022 == 0, metadata.st_size > 0, metadata.st_size <= 65_536,
              let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), format: nil) as? [String: Any],
              plist["Label"] as? String == CompanionBrokerIPC.serviceName,
              let arguments = plist["ProgramArguments"] as? [String], let first = arguments.first else {
            throw CompanionBoundaryError("unsafe_launchagent", "The companion service configuration cannot be verified; it was preserved.")
        }
        let executable = URL(fileURLWithPath: first).standardizedFileURL
        let generation = executable.deletingLastPathComponent()
        guard executable.lastPathComponent == "DroidAllyCompanionBroker", validGeneration(generation.lastPathComponent),
              generation.deletingLastPathComponent().path == parent.standardizedFileURL.path else {
            throw CompanionBoundaryError("unsafe_launchagent", "The companion service points outside its owned runtime store; it was preserved.")
        }
        return generation
    }
    private static func identity(executable: URL, adb: URL, suffix: String) throws -> String {
        var hash = SHA256()
        hash.update(data: try Data(contentsOf: executable, options: .mappedIfSafe))
        hash.update(data: try Data(contentsOf: adb, options: .mappedIfSafe))
        hash.update(data: Data(suffix.utf8))
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private static func mappedFiles(_ directory: URL) throws -> [URL] {
        let runtime = try ADBPortableRuntime.inventory(adb: directory.appendingPathComponent("adb"), requireOwned: true)
        return [directory.appendingPathComponent("DroidAllyCompanionBroker")] + runtime.files.filter { $0.name != ADBPortableRuntime.manifestName }.map { directory.appendingPathComponent($0.name) }
    }
    private static func validateGeneration(_ directory: URL, identity expected: String) async throws {
        try CompanionBrokerIPC.prepareDirectory(directory)
        let runtime = try ADBPortableRuntime.inventory(adb: directory.appendingPathComponent("adb"), requireOwned: true)
        let names = Set(runtime.files.map(\.name) + ["DroidAllyCompanionBroker"])
        let actual = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        guard actual == names || actual == names.union(["running.lock"]) else { throw CompanionBoundaryError("invalid_broker_runtime", "A staged companion runtime contains unknown bytes.") }
        let broker = directory.appendingPathComponent("DroidAllyCompanionBroker")
        var info = stat()
        guard lstat(broker.path, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_mode & 0o022 == 0, info.st_size > 0, info.st_size < 128 * 1024 * 1024 else { throw CompanionBoundaryError("invalid_broker_runtime", "A staged companion runtime has unsafe ownership or size.") }
        guard try identity(executable: broker, adb: directory.appendingPathComponent("adb"), suffix: runtime.identitySuffix) == expected else { throw CompanionBoundaryError("broker_integrity_failed", "The staged companion runtime failed its integrity check.") }
        _ = try await ProcessRunner.run("/usr/bin/codesign", arguments: ["--verify", "--strict", broker.path], timeout: 10)
        try await runtime.verifyLoadClosure()
        if actual.contains("running.lock") {
            let lock = directory.appendingPathComponent("running.lock")
            guard lstat(lock.path, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_mode & 0o077 == 0, info.st_size == 0 else { throw CompanionBoundaryError("invalid_broker_runtime", "A legacy companion runtime lease is unsafe.") }
        }
    }
    private static func referenced(_ files: [URL], timeout: TimeInterval = 5, excludingInspector: Bool = false) async throws -> Bool {
        // Stage recovery holds read descriptors to anchor exact file identity.
        let selection = excludingInspector ? ["-a", "-p", "^\(getpid())"] : []
        let arguments = ["-nP", "-F", "pn"] + selection + ["--"] + files.map(\.path)
        let result = try await ProcessRunner.run("/usr/sbin/lsof", arguments: arguments, timeout: timeout, allowNonZeroExit: true)
        if result.status == 0 { return true }
        guard result.status == 1, result.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CompanionBoundaryError("broker_runtime_unknown", "Companion runtime process references could not be verified.") }
        return false
    }
    private static func stopPrevious() async throws {
        let domain = "gui/\(geteuid())"
        let job = "\(domain)/\(CompanionBrokerIPC.serviceName)"
        let previous = try await ProcessRunner.run("/bin/launchctl", arguments: ["print", job], timeout: 5, allowNonZeroExit: true)
        if previous.status == 0 {
            let pid = previous.output.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.first(where: { $0.hasPrefix("pid = ") }).flatMap { Int32($0.dropFirst(6)) }
            let owner = pid.flatMap(CompanionBrokerOwner.live)
            _ = try await ProcessRunner.run("/bin/launchctl", arguments: ["bootout", job], timeout: 5)
            if let owner {
                let deadline = Date().addingTimeInterval(15)
                while owner.isAlive {
                    guard Date() < deadline else { throw CompanionBoundaryError("broker_still_stopping", "The previous companion service is still stopping. Retry after it exits.", retryable: true) }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            try Task.checkCancellation()
        }
    }
    private static func install(_ plist: URL) async throws {
        let domain = "gui/\(geteuid())"
        let present = try await ProcessRunner.run("/bin/launchctl", arguments: ["print", "\(domain)/\(CompanionBrokerIPC.serviceName)"], timeout: 5, allowNonZeroExit: true)
        if present.status != 0 {
            _ = try await ProcessRunner.run("/bin/launchctl", arguments: ["bootstrap", domain, plist.path], timeout: 10)
        }
    }
}
