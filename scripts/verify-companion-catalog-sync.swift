import Foundation
import DroidAllyCore

/// Shipping catalog engine with deterministic bounded peer responses. No AppKit
/// window, ADB, user state, credential, notification permission or network use.
@MainActor private final class CatalogPeer {
    let id = UUID().uuidString.lowercased()
    var trust = UUID().uuidString.lowercased(), token = UUID().uuidString.lowercased(), generation = "g1"
    var apps: [[String: CompanionJSON]]
    var operations: [String] = [], deltaItems: [[String: CompanionJSON]] = [], deleted: [String] = []
    var stale = false, duplicate = false, pause = false
    var repeatEmptyCursor = false, changeGenerationOnSecondPage = false
    var pauseAtCursor: String?
    var gate: CheckedContinuation<Void, Never>?
    init(count: Int = 1000) {
        apps = (0..<count).map { ["package_name": .string("com.sloopworks.droidally.fixture.app\($0)"), "label": .string("App \($0)"), "icon_sha256": .string(String(repeating: "a", count: 64))] }
    }
    func phone() -> CompanionDesktopDevice {
        CompanionDesktopDevice(.object(["device_id": .string(id), "serial": .string("qa-catalog"), "aliases": .array([.string("qa-catalog")]), "paired": .bool(true), "connected": .bool(true), "trust_id": .string(trust), "catalog_change_token": .string(token)]))!
    }
    func demand(_ consumer: String = "companion", receivesPartials: Bool? = nil) -> CompanionCatalogSync.Demand {
        #if CATALOG_SCALE_BASELINE
        .init(phone: phone(), serial: "qa-catalog", consumer: consumer)
        #else
        .init(phone: phone(), serial: "qa-catalog", consumer: consumer, receivesPartialCatalog: receivesPartials ?? (consumer == "companion"))
        #endif
    }
    func request(_ op: String, _ payload: [String: CompanionJSON]) async throws -> [String: CompanionJSON] {
        operations.append(op)
        guard payload["device_id"]?.string == id, payload["expected_trust_id"]?.string == trust else { throw CompanionBoundaryError("wrong_trust", "Every catalog read must pin its exact original trust") }
        if op == "export_selection_get" { return ["selection": .object(["com.sloopworks.droidally.fixture.app0": .bool(false)])] }
        let response: [String: CompanionJSON]
        if op == "catalog_changes" {
            if stale { throw CompanionBoundaryError("stale_cursor", "Generation no longer retained") }
            response = ["generation": .string(generation), "items": .array(deltaItems.map(CompanionJSON.object)), "deleted": .array(deleted.map(CompanionJSON.string))]
        } else if repeatEmptyCursor {
            response = ["generation": .string(generation), "items": .array([]), "next_cursor": .string("64")]
        } else {
            let start = Int(payload["cursor"]?.string ?? "0") ?? 0, end = min(start + 64, apps.count)
            var page = Array(apps[start..<end]); if duplicate, start > 0 { page[0] = apps[0] }
            let returnedGeneration = changeGenerationOnSecondPage && start > 0 ? "different-generation" : generation
            response = ["generation": .string(returnedGeneration), "items": .array(page.map(CompanionJSON.object)), "next_cursor": end < apps.count ? .string(String(end)) : .null]
        }
        if pause || (pauseAtCursor != nil && pauseAtCursor == payload["cursor"]?.string) {
            pause = false; pauseAtCursor = nil
            await withCheckedContinuation { gate = $0 }
        }
        return response
    }
    func releasePage() { let held = gate; gate = nil; held?.resume() }
    func count(_ op: String) -> Int { operations.filter { $0 == op }.count }
}

@main @MainActor struct VerifyCatalogSync {
    private static func require(_ value: Bool, _ text: String) throws {
        if !value { throw CompanionBoundaryError("fixture_failed", text) }
    }
    private static func wait(_ value: () -> Bool) async throws {
        for _ in 0..<600 { if value() { return }; try await Task.sleep(nanoseconds: 5_000_000) }
        throw CompanionBoundaryError("fixture_timeout", "Catalog engine did not settle")
    }
    static func main() async throws {
        let peer = CatalogPeer(); var delivered: [(String, CompanionCatalogSync.Snapshot)] = [], progress: [Int] = [], errors: [String] = [], tick = 0.0
        let cjkLabel = String(repeating: "界", count: 86), emojiLabel = String(repeating: "😀", count: 256)
        peer.apps[0]["label"] = .string(cjkLabel); peer.apps[1]["label"] = .string(emojiLabel)
        let sync = CompanionCatalogSync(request: peer.request, deliver: { demand, snapshot in delivered.append((demand.phone.trustID!, snapshot)) }, report: { _, text in errors.append(text) }, progress: { _, snapshot in progress.append(snapshot.apps.count) }, now: { tick })
        sync.reconcile([peer.demand(), peer.demand("launcher")]); try await wait { delivered.count == 2 }
        try require(peer.count("catalog") == 16 && progress.first == 64 && progress.last == 960 && delivered.last?.1.apps.count == 1000, "First-page progress or shared bounded full load failed")
        try require(delivered.last?.1.apps.first(where: { $0.packageName == "com.sloopworks.droidally.fixture.app0" })?.label == cjkLabel && delivered.last?.1.apps.first(where: { $0.packageName == "com.sloopworks.droidally.fixture.app1" })?.label == emojiLabel, "A valid non-ASCII label rejected or changed the shared full catalog")
        let idle = peer.operations.count; for _ in 0..<100 { sync.reconcile([peer.demand(), peer.demand("launcher")]) }
        try require(peer.operations.count == idle && delivered.count == 2, "Unchanged local token caused catalog traffic or UI churn")
        peer.generation = "g2"; peer.token = UUID().uuidString.lowercased(); peer.deltaItems = [["package_name": .string("com.sloopworks.droidally.fixture.app0"), "label": .string("Renamed App"), "icon_sha256": .string(String(repeating: "b", count: 64))], ["package_name": .string("com.sloopworks.droidally.fixture.newapp"), "label": .string(emojiLabel)]]; peer.deleted = ["com.sloopworks.droidally.fixture.app1"]
        sync.reconcile([peer.demand(), peer.demand("launcher")]); try await wait { delivered.count == 4 }
        let changed = delivered.last!.1
        try require(peer.count("catalog_changes") == 1 && peer.count("catalog") == 16 && changed.apps.count == 1000 && changed.apps.contains { $0.label == "Renamed App" } && !changed.apps.contains { $0.packageName == "com.sloopworks.droidally.fixture.app1" }, "Atomic rename/add/delete delta failed")
        try require(changed.apps.first(where: { $0.packageName == "com.sloopworks.droidally.fixture.newapp" })?.label == emojiLabel, "A valid supplementary label rejected or changed the shared catalog delta")
        try require(changed.apps.first(where: { $0.packageName == "com.sloopworks.droidally.fixture.app2" })?.iconSha256 == String(repeating: "a", count: 64), "Unchanged icon identity was discarded")
        peer.stale = true; peer.generation = "g3"; peer.token = UUID().uuidString.lowercased()
        sync.reconcile([peer.demand()]); try await wait { delivered.last?.1.generation == "g3" }
        try require(peer.count("catalog") == 32 && peer.count("catalog_changes") == 2, "Stale delta did not use exactly one bounded full fallback")
        peer.stale = false; peer.pause = true; peer.generation = "hidden"; peer.token = UUID().uuidString.lowercased()
        sync.reconcile([peer.demand()]); try await wait { peer.gate != nil }; let beforeHidden = delivered.count
        sync.reconcile([]); peer.gate?.resume(); peer.gate = nil; try await Task.sleep(nanoseconds: 30_000_000)
        let hiddenOps = peer.operations.count; for _ in 0..<100 { sync.reconcile([]) }
        try require(delivered.count == beforeHidden && peer.operations.count == hiddenOps, "A hidden UI published late data or started phone traffic")
        peer.pause = true; peer.generation = "old-trust"; peer.token = UUID().uuidString.lowercased(); sync.reconcile([peer.demand()]); try await wait { peer.gate != nil }
        let oldTrust = peer.trust, oldGate = peer.gate; peer.gate = nil; peer.trust = UUID().uuidString.lowercased(); peer.generation = "new-trust"; peer.token = UUID().uuidString.lowercased()
        sync.reconcile([peer.demand()]); try await wait { delivered.last?.1.generation == "new-trust" }
        let beforeOld = delivered.count; oldGate?.resume(); try await Task.sleep(nanoseconds: 30_000_000)
        try require(delivered.count == beforeOld && delivered.last?.0 != oldTrust, "Late old-trust response crossed a re-pair")
        peer.duplicate = true; peer.token = UUID().uuidString.lowercased(); peer.stale = true
        let beforeBad = delivered.count, beforeBadFull = peer.count("catalog")
        sync.reconcile([peer.demand()]); try await wait { errors.last?.contains("Retrying") == true }
        for _ in 0..<3 { tick += 10_000; sync.reconcile([peer.demand()]); try await Task.sleep(nanoseconds: 30_000_000) }
        let capped = peer.operations.count; for _ in 0..<100 { tick += 10_000; peer.token = UUID().uuidString.lowercased(); sync.reconcile([peer.demand()]) }
        try require(delivered.count == beforeBad && peer.operations.count == capped && peer.count("catalog") - beforeBadFull == 6, "Duplicate pages committed or retry budget was unbounded")
        peer.duplicate = false; peer.generation = "recovered"; sync.refresh(deviceID: peer.id); try await wait { delivered.last?.1.generation == "recovered" }
        sync.shutdown(); let afterShutdown = peer.operations.count; sync.reconcile([peer.demand()]); try require(peer.operations.count == afterShutdown, "Stopped sync started work")
        let stormPeer = CatalogPeer(); stormPeer.apps = Array(stormPeer.apps.prefix(3)); stormPeer.pause = true
        var stormDeliveries: [String] = []
        let storm = CompanionCatalogSync(request: stormPeer.request, deliver: { _, snapshot in stormDeliveries.append(snapshot.generation) }, report: { _, _ in })
        storm.reconcile([stormPeer.demand()]); try await wait { stormPeer.gate != nil }
        for _ in 0..<100 { stormPeer.token = UUID().uuidString.lowercased(); storm.reconcile([stormPeer.demand()]) }
        try await Task.sleep(nanoseconds: 30_000_000)
        try require(stormPeer.count("catalog") == 1 && stormPeer.count("export_selection_get") == 1, "Catalog hints restarted or overlapped the blocked pass")
        stormPeer.generation = "storm-successor"; stormPeer.deltaItems = [["package_name": .string("com.sloopworks.droidally.fixture.app0"), "label": .string("Newest storm app")]]
        stormPeer.gate?.resume(); stormPeer.gate = nil
        try await wait { stormDeliveries.last == "storm-successor" }
        try require(stormDeliveries == ["g1", "storm-successor"] && stormPeer.count("catalog") == 1 && stormPeer.count("catalog_changes") == 1, "Token storm did not finish exactly one newest successor")
        storm.shutdown()
        let visiblePeer = CatalogPeer(); visiblePeer.apps = Array(visiblePeer.apps.prefix(3)); visiblePeer.pause = true
        var stillVisible = true, hiddenDeliveries = 0
        let dynamicVisibility = CompanionCatalogSync(request: visiblePeer.request, deliver: { _, _ in hiddenDeliveries += 1 }, report: { _, _ in }, isVisible: { _ in stillVisible })
        dynamicVisibility.reconcile([visiblePeer.demand()]); try await wait { visiblePeer.gate != nil }
        stillVisible = false; visiblePeer.gate?.resume(); visiblePeer.gate = nil
        try await Task.sleep(nanoseconds: 30_000_000); let noVisibleOps = visiblePeer.operations.count
        try await Task.sleep(nanoseconds: 30_000_000)
        try require(hiddenDeliveries == 0 && visiblePeer.operations.count == noVisibleOps, "Visibility loss without another poll caused a successor loop")
        dynamicVisibility.shutdown()

        let report: [String: Any] = ["passed": true, "scope": "Shipping catalog engine with deterministic peer; no installed/device acceptance", "full_1000_pages": 16, "shared_visible_consumers": 2, "initial_progress_first": progress.first!, "automatic_delta": true, "unicode_full_and_delta_labels_preserved": true, "blocked_pass_100_token_storm_one_successor": true, "unchanged_token_http_reads": 0, "stale_fallback": true, "hidden_and_repair_late_response_fenced": true, "duplicate_pages_rejected": true, "retry_attempts_max": 3, "explicit_retry_recovered": true, "operations": peer.operations, "scale": try await verifyScale()]
        let path = CommandLine.arguments.dropFirst().first ?? ".build/catalog-sync-fixture.json"
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: path)); print("PASS: shared bounded catalog synchronization and lifecycle fences")
    }

    private static func verifyScale() async throws -> [String: Any] {
        #if CATALOG_SCALE_BASELINE
        let launcherProgress = 63, overflowRequests = 65, repeatedCursorRequests = 65
        let expectedModeProgress = ["launcher:64", "companion:128", "launcher:192", "launcher:256"]
        #else
        let launcherProgress = 0, overflowRequests = 64, repeatedCursorRequests = 2
        let expectedModeProgress = ["companion:128"]
        #endif
        var samples: [String: [Double]] = [:]
        var normalAppsWorkspacePartials = [String: Int]()
        for mode in ["launcher", "companion", "apps_workspace"] {
            for _ in 0..<5 {
                let peer = CatalogPeer(count: 4096)
                let demands = mode == "apps_workspace"
                    ? [peer.demand("launcher"), peer.demand("companion", receivesPartials: false)]
                    : [peer.demand(mode)]
                var finished: UInt64 = 0
                var partialCounts: [String: [Int]] = [:], completed: [String: [CompanionApp]] = [:]
                let sync = CompanionCatalogSync(request: peer.request, deliver: { demand, snapshot in
                    finished = DispatchTime.now().uptimeNanoseconds
                    completed[demand.consumer] = snapshot.apps
                }, report: { _, _ in }, progress: { demand, snapshot in
                    partialCounts[demand.consumer, default: []].append(snapshot.apps.count)
                })
                let started = DispatchTime.now().uptimeNanoseconds
                sync.reconcile(demands)
                try await wait { completed.count == demands.count }
                try require(peer.count("catalog") == 64, "A 4096-app catalog did not fit in 64 requests")
                for demand in demands {
                    let identities = completed[demand.consumer]?.map(\.packageName) ?? []
                    try require(identities.count == 4096 && identities == identities.sorted() && Set(identities).count == identities.count, "The complete catalog lost ordering or unique identities")
                    let expectedPartials = mode == "companion" ? 63 : launcherProgress
                    let sizes = partialCounts[demand.consumer] ?? []
                    try require(sizes.count == expectedPartials, "Unexpected partial publication for \(demand.consumer) in \(mode)")
                    if expectedPartials > 0 {
                        try require(sizes == Array(stride(from: 64, through: 4032, by: 64)), "Progressive catalog did not preserve page order")
                    }
                    if mode == "apps_workspace" { normalAppsWorkspacePartials[demand.consumer] = sizes.count }
                }
                samples[mode, default: []].append(Double(finished - started) / 1_000_000)
                sync.shutdown()
            }
        }

        let switchingPeer = CatalogPeer(count: 320)
        switchingPeer.pauseAtCursor = "64"
        var progressByMode: [String] = [], completeModes: [String] = []
        let switching = CompanionCatalogSync(request: switchingPeer.request, deliver: { demand, _ in
            completeModes.append(demand.consumer)
        }, report: { _, _ in }, progress: { demand, snapshot in
            progressByMode.append("\(demand.consumer):\(snapshot.apps.count)")
        })
        switching.reconcile([switchingPeer.demand("launcher")])
        try await wait { switchingPeer.gate != nil }
        switching.reconcile([switchingPeer.demand()]); switchingPeer.pauseAtCursor = "128"; switchingPeer.releasePage()
        try await wait { switchingPeer.gate != nil }
        switching.reconcile([switchingPeer.demand("launcher")]); switchingPeer.releasePage()
        try await wait { !completeModes.isEmpty }
        try require(progressByMode == expectedModeProgress && completeModes == ["launcher"], "Changing visible mode restarted or misrouted incremental catalog work")
        try require(switchingPeer.count("catalog") == 5 && switchingPeer.count("export_selection_get") == 1, "Changing visible mode started a redundant read")
        switching.shutdown()

        let overflow = CatalogPeer(count: 4097)
        let cursorLoop = CatalogPeer(count: 0); cursorLoop.repeatEmptyCursor = true
        let mixedGeneration = CatalogPeer(count: 128); mixedGeneration.changeGenerationOnSecondPage = true
        let badRequests = try await [
            "overflow": verifyRejected(overflow, after: overflowRequests),
            "repeated_cursor": verifyRejected(cursorLoop, after: repeatedCursorRequests),
            "mixed_generation": verifyRejected(mixedGeneration, after: 2),
        ]
        return ["app_count": 4096, "pages": 64, "launcher_partial_deliveries": launcherProgress,
                "companion_partial_deliveries": 63, "normal_apps_workspace_partials": normalAppsWorkspacePartials, "samples_ms": samples,
                "median_ms": samples.mapValues { $0.sorted()[2] }, "switched_mode_progress": progressByMode,
                "rejected_catalog_request_counts": badRequests]
    }

    private static func verifyRejected(_ peer: CatalogPeer, after expectedRequests: Int) async throws -> Int {
        var failures = 0, completed = false
        let sync = CompanionCatalogSync(request: peer.request, deliver: { _, _ in completed = true }, report: { _, text in
            if text.contains("Retrying catalog update") { failures += 1 }
        }, now: { 0 })
        sync.reconcile([peer.demand("launcher")])
        try await wait { failures > 0 || completed }
        try require(!completed && failures == 1 && peer.count("catalog") == expectedRequests, "Invalid pagination was published or read past its expected bound")
        sync.shutdown()
        return peer.count("catalog")
    }
}
