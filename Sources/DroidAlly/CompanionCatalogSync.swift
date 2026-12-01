import Foundation
import DroidAllyCore

/// One host-owned catalog reader serves the visible launcher and companion UI.
/// Cached local broker status is the only poll; Android is read after an opaque
/// authenticated change token advances, or an explicit Refresh. No hidden UI or
/// immutable wrapper launch starts catalog traffic.
@MainActor final class CompanionCatalogSync {
    private static let pageLimit = 64
    private static let itemsPerPage = 64
    struct Demand {
        let phone: CompanionDesktopDevice
        let serial: String
        let consumer: String
        var receivesPartialCatalog = false
        var origin: String { phone.id + ":" + (phone.trustID ?? "") }
    }
    struct Snapshot {
        let generation: String
        let apps: [CompanionApp]
        let selection: [String: Bool]
    }
    typealias Request = (String, [String: CompanionJSON]) async throws -> [String: CompanionJSON]
    private struct Entry {
        var snapshot: Snapshot?
        var token: String?
        var delivered = Set<String>()
        var task: Task<Void, Never>?
        var ticket = UUID()
        var needsFull = false
        var attempts = 0
        var retryAt: Double = 0
    }
    private let request: Request
    private let deliver: (Demand, Snapshot) -> Void
    private let report: (Demand, String) -> Void
    private let progress: (Demand, Snapshot) -> Void
    private let isVisible: (Demand) -> Bool
    private let now: () -> Double
    private var entries: [String: Entry] = [:]
    private var demands: [Demand] = []
    private var stopped = false
    init(request: @escaping Request, deliver: @escaping (Demand, Snapshot) -> Void, report: @escaping (Demand, String) -> Void, progress: @escaping (Demand, Snapshot) -> Void = { _, _ in }, isVisible: @escaping (Demand) -> Bool = { _ in true }, now: @escaping () -> Double = CompanionClock.nowMS) {
        self.request = request; self.deliver = deliver; self.report = report; self.progress = progress; self.isVisible = isVisible; self.now = now
    }
    func reconcile(_ values: [Demand]) {
        guard !stopped else { return }
        demands = Array(values.filter { $0.phone.connected && $0.phone.paired && $0.phone.trustID != nil && $0.phone.aliases.contains($0.serial) && isVisible($0) }.prefix(2))
        let active = Set(demands.map(\.origin))
        // Forget/re-pair can never reuse the former trust's catalog.
        let identities = Dictionary(grouping: demands, by: { $0.phone.id })
        for key in Array(entries.keys) where !active.contains(key) {
            entries[key]?.task?.cancel(); entries[key]?.task = nil; entries[key]?.ticket = UUID(); entries[key]?.delivered.removeAll(); entries[key]?.attempts = 0; entries[key]?.retryAt = 0
            if identities.keys.contains(where: { key.hasPrefix($0 + ":") }) { entries.removeValue(forKey: key) }
        }
        // At most two visible origins plus two recently hidden snapshots.
        if entries.count > 4 { for key in entries.keys.sorted() where !active.contains(key) { entries.removeValue(forKey: key); if entries.count <= 4 { break } } }
        for origin in active {
            guard let demand = demands.first(where: { $0.origin == origin }) else { continue }
            var entry = entries[origin] ?? Entry()
            entry.delivered.formIntersection(Set(demands.filter { $0.origin == origin }.map { $0.consumer + ":" + $0.serial }))
            let token = demand.phone.catalogChangeToken
            entries[origin] = entry
            let waiting = demands.filter { $0.origin == origin && !entry.delivered.contains($0.consumer + ":" + $0.serial) }
            if let snapshot = entry.snapshot, let token, entry.token == token, !entry.needsFull {
                for demand in waiting where entries[origin]?.delivered.contains(demand.consumer + ":" + demand.serial) == false {
                    entries[origin]?.delivered.insert(demand.consumer + ":" + demand.serial); deliver(demand, snapshot)
                }
            }
            if entry.snapshot == nil || entry.token != token || entry.needsFull || (token == nil && !waiting.isEmpty) {
                start(origin)
            }
        }
        if entries.count > 4 { for key in entries.keys.sorted() where !active.contains(key) { entries.removeValue(forKey: key); if entries.count <= 4 { break } } }
    }
    func refresh(deviceID: String, demands updated: [Demand]? = nil) {
        for key in entries.keys where key.hasPrefix(deviceID + ":") {
            entries[key]?.task?.cancel(); entries[key]?.task = nil; entries[key]?.ticket = UUID()
            entries[key]?.needsFull = true; entries[key]?.attempts = 0; entries[key]?.retryAt = 0; entries[key]?.delivered.removeAll()
        }
        reconcile(updated ?? demands)
    }
    private func current(_ origin: String, _ ticket: UUID) -> Bool {
        !stopped && !Task.isCancelled && entries[origin]?.ticket == ticket && demands.contains { $0.origin == origin && isVisible($0) }
    }
    private func start(_ origin: String) {
        guard var entry = entries[origin], entry.task == nil, entry.attempts < 3,
              now() >= entry.retryAt, let demand = demands.first(where: { $0.origin == origin }) else { return }
        for demand in demands.filter({ $0.origin == origin }) { report(demand, entry.snapshot == nil ? "Reading first app page…" : "Updating app catalog…") }
        let ticket = UUID(), token = demand.phone.catalogChangeToken, prior = entry.needsFull ? nil : entry.snapshot
        entry.ticket = ticket; entry.attempts += 1
        entry.task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.entries[origin]?.ticket == ticket {
                    self.entries[origin]?.task = nil
                    // A newer hint never cancels valid work. Only the captured
                    // token is settled; one successor reads the newest hint.
                    self.reconcile(self.demands)
                }
            }
            do {
                let selectionReply = try await self.request("export_selection_get", ["device_id": .string(demand.phone.id), "expected_trust_id": .string(demand.phone.trustID!)])
                guard self.current(origin, ticket) else { return }
                let selection = selectionReply["selection"]?.object?.compactMapValues(\.bool) ?? [:]
                let snapshot: Snapshot
                if let prior {
                    do {
                        let response = try await self.request("catalog_changes", ["device_id": .string(demand.phone.id), "expected_trust_id": .string(demand.phone.trustID!), "after": .string(prior.generation)])
                        guard self.current(origin, ticket) else { return }
                        let delta = try Self.decode(CompanionCatalogDelta.self, response)
                        guard delta.items.count + delta.deleted.count <= 64 else { throw CompanionBoundaryError("catalog_too_large", "The app delta exceeded its bound.") }
                        var map = Dictionary(uniqueKeysWithValues: prior.apps.map { ($0.packageName, $0) })
                        guard Set(delta.items.map(\.packageName)).count == delta.items.count, Set(delta.deleted).count == delta.deleted.count, Set(delta.items.map(\.packageName)).isDisjoint(with: Set(delta.deleted)) else { throw CompanionBoundaryError("invalid_catalog", "Duplicate app identities in catalog delta.") }
                        for package in delta.deleted { try AndroidDiscovery.validatePackage(package); map.removeValue(forKey: package) }
                        for app in delta.items { try Self.validate(app); map[app.packageName] = app }
                        try Self.validateGeneration(delta.generation)
                        guard map.count <= Self.pageLimit * Self.itemsPerPage else {
                            throw CompanionBoundaryError("invalid_catalog", "The app catalog contains too many identities.")
                        }
                        snapshot = Self.snapshot(generation: delta.generation, apps: Array(map.values), selection: selection)
                    } catch let error as CompanionBoundaryError where ["stale_cursor", "stale_catalog"].contains(error.code) {
                        guard self.current(origin, ticket) else { return }
                        snapshot = try await self.full(deviceID: demand.phone.id, trustID: demand.phone.trustID!, origin: origin, ticket: ticket, selection: selection)
                    }
                } else { snapshot = try await self.full(deviceID: demand.phone.id, trustID: demand.phone.trustID!, origin: origin, ticket: ticket, selection: selection) }
                guard self.current(origin, ticket) else { return }
                self.entries[origin]?.needsFull = false; self.entries[origin]?.snapshot = snapshot; self.entries[origin]?.token = token; self.entries[origin]?.attempts = 0; self.entries[origin]?.delivered.removeAll()
                for demand in self.demands.filter({ $0.origin == origin }) {
                    self.entries[origin]?.delivered.insert(demand.consumer + ":" + demand.serial); self.deliver(demand, snapshot)
                }
            } catch {
                guard self.current(origin, ticket) else { return }
                let attempts = self.entries[origin]?.attempts ?? 3
                self.entries[origin]?.retryAt = self.now() + Double(attempts * 1000)
                for demand in self.demands.filter({ $0.origin == origin }) { self.report(demand, String(error.localizedDescription.prefix(350)) + (attempts >= 3 ? " Choose Refresh Catalog to retry." : " Retrying catalog update…")) }
            }
        }
        entries[origin] = entry
    }
    private func full(deviceID: String, trustID: String, origin: String, ticket: UUID, selection: [String: Bool]) async throws -> Snapshot {
        var cursor: String?
        var generation: String?
        var apps: [CompanionApp] = []
        var packages = Set<String>()
        var cursors = Set<String>()
        for pageIndex in 0..<Self.pageLimit {
            var payload: [String: CompanionJSON] = ["device_id": .string(deviceID), "expected_trust_id": .string(trustID)]
            if let cursor { payload["cursor"] = .string(cursor) }
            guard current(origin, ticket) else { throw CancellationError() }
            let response = try await request("catalog", payload)
            guard current(origin, ticket) else { throw CancellationError() }
            let page = try Self.decode(CompanionCatalogPage.self, response)
            if let generation {
                guard generation == page.generation else { throw CompanionBoundaryError("stale_catalog", "Apps changed during discovery.") }
            } else {
                try Self.validateGeneration(page.generation)
                generation = page.generation
            }
            guard page.items.count <= Self.itemsPerPage else { throw CompanionBoundaryError("catalog_too_large", "The app catalog exceeded its bound.") }
            for app in page.items {
                guard packages.insert(app.packageName).inserted else {
                    throw CompanionBoundaryError("invalid_catalog", "The app catalog contains invalid or duplicate identities.")
                }
                try Self.validate(app)
            }
            apps.append(contentsOf: page.items)
            guard let next = page.nextCursor else {
                return Self.snapshot(generation: page.generation, apps: apps, selection: selection)
            }
            guard !next.isEmpty, cursors.insert(next).inserted else {
                throw CompanionBoundaryError("invalid_catalog", "The app catalog returned an invalid or repeated page cursor.")
            }
            cursor = next
            if pageIndex + 1 < Self.pageLimit, entries[origin]?.snapshot == nil {
                let recipients = demands.filter { $0.origin == origin && $0.receivesPartialCatalog && isVisible($0) }
                if !recipients.isEmpty {
                    let partial = Self.snapshot(generation: page.generation, apps: apps, selection: selection)
                    for demand in recipients { progress(demand, partial) }
                }
            }
        }
        throw CompanionBoundaryError("catalog_too_large", "The app catalog exceeded its bound.")
    }
    private static func decode<T: Decodable>(_ type: T.Type, _ data: [String: CompanionJSON]) throws -> T {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: JSONEncoder().encode(data))
    }
    private static func validate(_ app: CompanionApp) throws {
        try app.validateMetadata()
    }
    private static func validateGeneration(_ generation: String) throws {
        guard !generation.isEmpty, generation.utf8.count <= 256 else {
            throw CompanionBoundaryError("invalid_catalog", "The app catalog generation is invalid.")
        }
    }
    /// Inputs have already been validated when admitted from a page or delta.
    private static func snapshot(generation: String, apps: [CompanionApp], selection: [String: Bool]) -> Snapshot {
        return Snapshot(generation: generation, apps: apps.sorted { $0.packageName < $1.packageName }, selection: selection)
    }
    func shutdown() { stopped = true; for entry in entries.values { entry.task?.cancel() }; entries.removeAll(); demands.removeAll() }
}
