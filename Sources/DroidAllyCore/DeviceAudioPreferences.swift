import Foundation
import CryptoKit
import Darwin

/// Audio intent has its own authority so older DroidAlly binaries, which
/// rewrite preferences.json with their earlier schema, cannot erase Phone intent.
/// The existing envelope provides the same bounded, locked, atomic merge rules;
/// other envelope fields in this file are unused by audio consumers.
public enum DeviceAudioPreferences {
    public struct Snapshot: Equatable, Sendable {
        public let routes: [String: DeviceAudioRoute]
        public let occupiedDeviceCount: Int
        private let identityByAlias: [String: String]

        public init(routes: [String: DeviceAudioRoute], occupiedDeviceCount: Int) {
            self.init(routes: routes, occupiedDeviceCount: occupiedDeviceCount, identityByAlias: [:])
        }

        fileprivate init(routes: [String: DeviceAudioRoute], occupiedDeviceCount: Int, identityByAlias: [String: String]) {
            self.routes = routes
            self.occupiedDeviceCount = occupiedDeviceCount
            self.identityByAlias = identityByAlias
        }

        public func route(for serial: String) -> DeviceAudioRoute {
            routes[serial] ?? (occupiedDeviceCount >= DroidAllyPreferences.maximumAudioDevices ? .phone : .mac)
        }

        public func audioKey(for serial: String) throws -> String {
            try AndroidDiscovery.validateSerial(serial)
            let identity = identityByAlias[serial] ?? serial
            return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        }
    }

    public static var defaultURL: URL {
        DroidAllyPreferences.defaultURL.deletingLastPathComponent().appendingPathComponent("audio-preferences.json")
    }
    private static let canonicalPrefix = "droidally-canonical-"

    public static func loadSnapshot(url: URL = defaultURL, paths: ManagedAppsPaths = .userDefault) throws -> Snapshot {
        let stored = try DroidAllyPreferences.load(url: url).deviceAudioRoutes
        let groups = try CanonicalAliasAdmission.groups(paths: paths)
        return snapshot(stored, groups: groups)
    }

    /// Keep the preference version stable while a caller checks and publishes
    /// an effect derived from it. The synchronous body must stay bounded.
    public static func withCurrentSnapshot<Value>(url: URL = defaultURL, paths: ManagedAppsPaths = .userDefault, _ body: (Snapshot) throws -> Value) throws -> Value {
        try DroidAllyPreferences.withStorageLock(url: url, operation: LOCK_SH) {
            try body(loadSnapshot(url: url, paths: paths))
        }
    }

    @discardableResult public static func saveSnapshot(_ route: DeviceAudioRoute, for serial: String,
                                                       url: URL = defaultURL, paths: ManagedAppsPaths = .userDefault,
                                                       beforeCommit: @Sendable () throws -> Void = {}) throws -> Snapshot {
        try AndroidDiscovery.validateSerial(serial)
        // Use the captured policy for the merge and result. A second read after
        // the write could fail or describe another process's newer selection.
        var groups: [String: [String]] = [:]
        let committed = try DroidAllyPreferences.update(url: url, beforeCommit: beforeCommit) { preferences in
            groups = try CanonicalAliasAdmission.groups(paths: paths)
            var routes = preferences.deviceAudioRoutes
            // Compact all verified legacy aliases before capacity admission.
            for (identity, aliases) in groups where aliases.contains(where: { routes[$0] != nil }) {
                let key = canonicalPrefix + identity
                let accepted = resolvedRoute(key: key, aliases: aliases, in: routes)
                for alias in aliases { routes.removeValue(forKey: alias) }
                routes[key] = accepted
            }
            if let identity = groups.first(where: { $0.value.contains(serial) })?.key {
                routes[canonicalPrefix + identity] = route
            } else {
                routes[serial] = route
            }
            preferences.deviceAudioRoutes = routes
        }
        return snapshot(committed.deviceAudioRoutes, groups: groups)
    }

    public static func loadRoutes(url: URL = defaultURL, paths: ManagedAppsPaths = .userDefault) throws -> [String: DeviceAudioRoute] {
        try loadSnapshot(url: url, paths: paths).routes
    }

    public static func capacityCount(_ routes: [String: DeviceAudioRoute], paths: ManagedAppsPaths = .userDefault) -> Int {
        guard let groups = try? CanonicalAliasAdmission.groups(paths: paths) else { return DroidAllyPreferences.maximumAudioDevices }
        return capacityCount(routes, identityByAlias: identities(in: groups))
    }

    @discardableResult public static func setRoute(_ route: DeviceAudioRoute, for serial: String,
                                                   url: URL = defaultURL, paths: ManagedAppsPaths = .userDefault) throws -> [String: DeviceAudioRoute] {
        try saveSnapshot(route, for: serial, url: url, paths: paths).routes
    }

    private static func snapshot(_ stored: [String: DeviceAudioRoute], groups: [String: [String]]) -> Snapshot {
        var expanded = stored
        for (identity, aliases) in groups where !aliases.isEmpty {
            let key = canonicalPrefix + identity
            guard let route = resolvedRoute(key: key, aliases: aliases, in: stored) else { continue }
            for alias in aliases { expanded[alias] = route }
            expanded.removeValue(forKey: key)
        }
        let identityByAlias = identities(in: groups)
        return Snapshot(routes: expanded, occupiedDeviceCount: capacityCount(stored, identityByAlias: identityByAlias), identityByAlias: identityByAlias)
    }

    private static func resolvedRoute(key: String, aliases: [String], in stored: [String: DeviceAudioRoute]) -> DeviceAudioRoute? {
        if let canonical = stored[key] { return canonical }
        let legacy = aliases.compactMap { stored[$0] }
        if legacy.contains(.phone) { return .phone }
        if legacy.contains(.macAndPhone) { return .macAndPhone }
        return legacy.first
    }

    private static func identities(in groups: [String: [String]]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: groups.flatMap { identity, aliases in aliases.map { ($0, identity) } })
    }

    private static func capacityCount(_ routes: [String: DeviceAudioRoute], identityByAlias: [String: String]) -> Int {
        Set(routes.keys.map { key in
            key.hasPrefix(canonicalPrefix) ? String(key.dropFirst(canonicalPrefix.count)) : identityByAlias[key] ?? key
        }).count
    }
}
