import AppKit
import DroidAllyCore

extension LauncherController {
    @objc func showCompanion() { companion.show() }

    /// A current companion snapshot can improve the visible catalog without
    /// changing ADB readiness or delaying an immutable wrapper launch.
    func acceptCompanionCatalog(serial: String, origin: CompanionCatalogIdentity, apps: [CompanionApp]) {
        guard !isWrapper, !quitting, deviceDiscoveryIssue == nil, let device = selectedDevice,
              device.serial == serial, device.state == "device", readySerials.contains(serial),
              hasCheckedAndroidAPI(for: device), unsupportedAppAPI == nil, companion.catalogIdentity(for: serial) == origin,
              apps.count <= 4096,
              apps.allSatisfy({ (try? AndroidDiscovery.validatePackage($0.packageName)) != nil }) else { return }
        if companionAppCatalogOrigin != origin { clearCompanionAppCatalog() }
        let prefix = serial + ":", packages = Set(apps.map(\.packageName))
        companionIconHashes = companionIconHashes.filter { $0.key.hasPrefix(prefix) }
        for key in companionIconHashes.keys where key.hasPrefix(prefix) && !packages.contains(String(key.dropFirst(prefix.count))) {
            companionIconHashes.removeValue(forKey: key); icons.removeValue(forKey: key); iconData.removeValue(forKey: key); iconFailures.removeValue(forKey: key); iconTasks[key]?.cancel()
        }
        for app in apps {
            let key = prefix + app.packageName
            if companionIconHashes[key] != app.iconSha256 {
                icons.removeValue(forKey: key); iconData.removeValue(forKey: key); iconFailures.removeValue(forKey: key); iconTasks[key]?.cancel()
                iconQueue.removeAll { iconKey($0.0, $0.1) == key }
            }
            companionIconHashes[key] = app.iconSha256
        }
        applications = apps.filter { $0.launchable != false }.map { AndroidApplication(packageName: $0.packageName, name: $0.label) }
        companionAppCatalogOrigin = origin
        appsDeviceSerial = serial; appsError = nil; status.stringValue = "\(applications.count) apps ready. Double-click an app to open it."; filterApps()
    }

    func usesCompanionAppCatalog(for serial: String) -> Bool {
        guard appsDeviceSerial == serial, let origin = companionAppCatalogOrigin else { return false }
        return companion.catalogIdentity(for: serial) == origin
    }

    func reconcileCompanionAppCatalog(using adapter: CompanionDesktopAdapter) {
        guard let origin = companionAppCatalogOrigin else { return }
        if let serial = appsDeviceSerial, serial == selectedDevice?.serial,
           adapter.catalogIdentity(for: serial) == origin { return }
        clearCompanionAppCatalog()
        filterApps()
        if !quitting, deviceDiscoveryIssue == nil, window?.isVisible == true,
           window?.isMiniaturized != true, launcherUI?.currentSection == .apps { refreshDevices() }
    }

    func clearCompanionAppCatalog() {
        guard companionAppCatalogOrigin != nil else { return }
        companionAppCatalogOrigin = nil
        let keys = Set(companionIconHashes.keys)
        companionIconHashes.removeAll()
        for key in keys {
            icons.removeValue(forKey: key)
            iconData.removeValue(forKey: key)
            iconFailures.removeValue(forKey: key)
            iconTasks[key]?.cancel()
        }
        iconQueue.removeAll { keys.contains(iconKey($0.0, $0.1)) }
        iconRecency.removeAll { keys.contains($0) }
        applications = []
        appsDeviceSerial = nil
        appsError = nil
    }

    func reportCompanionCatalogStatus(_ message: String, serial: String, origin: CompanionCatalogIdentity) {
        guard companionAppCatalogOrigin == origin, usesCompanionAppCatalog(for: serial) else { return }
        let detail = message.replacingOccurrences(of: "Choose Refresh Catalog", with: "Choose Refresh Devices")
        status.stringValue = detail + " The current app list stays available."
    }

    /// The broker has already published accepted policy. This host only
    /// materializes the selected wrapper and reports its actual final result;
    /// it never writes a competing selection decision over a newer broker map.
    func applyCompanionExport(device: AndroidDevice, package: String, selected: Bool,
                              admissionCheck: () throws -> Void) async throws -> [String: CompanionJSON] {
        if let issue = companion.brokerUnavailableMessage { throw CompanionBoundaryError("local_broker_unavailable", issue, retryable: true) }
        guard let phone = companion.device(for: device.serial), phone.connected, !quitting else { throw CompanionBoundaryError("phone_unavailable", "Connect the paired phone before updating its Mac app.") }
        let reply = try await companion.broker.request(operation: "export_selection_get", payload: ["device_id": .string(phone.id)])
        func checkCurrentPhone() throws {
            try admissionCheck()
            guard let current = companion.device(for: device.serial), current.connected, current.paired,
                  current.id == phone.id, current.trustID == phone.trustID else {
                throw CompanionBoundaryError("phone_unavailable", "Connect the same paired phone before updating its Mac app.")
            }
        }
        try checkCurrentPhone()
        guard reply.data["selection"]?.object?[package]?.bool == selected else { throw CompanionBoundaryError("export_superseded", "A newer Spotlight choice superseded this request.") }
        try AndroidDiscovery.validatePackage(package)
        if selected {
            guard try await DroidAllyPreferences.loadOffMain().bulkWrapperOnboardingEnabled else {
                return ["phase": .string("saved_disabled"), "selected": .bool(true), "wrapper_created": .bool(false), "message": .string("Selection saved. Enable device apps in Spotlight in the Mac launcher to create the wrapper.")]
            }
            guard !onboarding.isRunning, !onboardingPending, managedNameRepair?.isRunning != true else { throw CompanionBoundaryError("wrapper_update_busy", "Another Mac app update is running. Retry this Spotlight choice after it finishes.", retryable: true) }
            try await DeviceOnboardingLease.withLease(root: managedCatalog.paths.privateRoot) {
                let known = appsDeviceSerial == device.serial ? applications.first(where: { $0.packageName == package }) : nil
                let app = known ?? AndroidApplication(packageName: package, name: package)
                let running = await DeviceOnboardingController.runningPaths()
                try checkCurrentPhone()
                let catalog = managedCatalog, chosenBackend = backend
                let reservation = try await Task.detached { try catalog.reserve(device: device, application: app, backend: chosenBackend, runningBundlePaths: running, adoptManualWrappers: true) }.value
                do {
                    try checkCurrentPhone()
                    let png = try await iconProvider.icon(device: device, application: app)
                    try checkCurrentPhone()
                    _ = try await MacAppWrapper.createManaged(application: reservation.application, device: device, backend: reservation.backend, iconPNG: png, reservation: reservation)
                    let nowRunning = await DeviceOnboardingController.runningPaths()
                    let latest = try await companion.broker.request(operation: "export_selection_get", payload: ["device_id": .string(phone.id)])
                    try checkCurrentPhone()
                    guard latest.data["selection"]?.object?[package]?.bool == true else { throw CompanionBoundaryError("export_superseded", "The app was deselected before its wrapper was published.") }
                    _ = try await Task.detached { try catalog.commit(reservation, runningBundlePaths: nowRunning) }.value
                } catch { try? await Task.detached { try catalog.abandon(reservation) }.value; throw error }
            }
        }
        _ = await availabilityMonitor.cycle()
        let catalog = managedCatalog
        let record = try await Task.detached { try catalog.records().first { $0.deviceSerial == device.serial && $0.packageName == package } }.value
        if selected {
            guard record?.availability == .active else { throw CompanionBoundaryError("wrapper_pending", "The Mac app was built but availability is not active yet. Check Onboarding Details and reconnect the phone.", retryable: true) }
            return ["phase": .string("active"), "selected": .bool(true), "wrapper_created": .bool(true)]
        }
        // Running wrappers may retain a visible location until they quit; the
        // accepted policy still denies fresh admission immediately.
        return ["phase": .string(record?.location == .active ? "hidden_when_closed" : "inactive"), "selected": .bool(false), "message": .string("New launches are disabled. Existing running windows are preserved.")]
    }
}
