import AppKit
import DroidAllyCore

extension LauncherController {
    var sharedPreferenceBlocker: String? {
        if quitting { return "DroidAlly is closing." }
        if let preferenceSaveMessage { return preferenceSaveMessage }
        if let preferenceReadIssue { return preferenceReadIssue }
        return savedSharedPreferences == nil ? "Reading DroidAlly settings…" : nil
    }

    var sharedPreferenceFeedback: String? { sharedPreferenceBlocker ?? preferenceSaveIssue }

    func updateSharedPreferenceControls() {
        bulkPreference.state = sharedPreferences.bulkWrapperOnboardingEnabled ? .on : .off
        decorationsPreference.state = sharedPreferences.showAndroidSystemDecorations ? .on : .off
        let blocker = sharedPreferenceBlocker
        bulkPreference.isEnabled = blocker == nil
        decorationsPreference.isEnabled = blocker == nil
        bulkPreference.setAccessibilityHelp(blocker ?? preferenceSaveIssue)
        decorationsPreference.setAccessibilityHelp(blocker ?? preferenceSaveIssue)
    }

    func refreshSharedPreferences() {
        guard !quitting, preferenceReadTask == nil, preferenceSaveTask == nil else { return }
        let revision = preferenceRevision
        preferenceReadTask = Task { [weak self] in
            let settings = try? await DroidAllyPreferences.loadOffMain()
            guard let self else { return }
            self.preferenceReadTask = nil
            // A read started before a click must not overwrite the accepted save.
            guard !self.quitting, !Task.isCancelled, revision == self.preferenceRevision else { return }
            let issue = settings == nil ? "Couldn’t read DroidAlly settings. Choose Refresh Devices to try again." : nil
            guard settings != self.savedSharedPreferences || issue != self.preferenceReadIssue else { return }
            self.preferenceReadIssue = issue
            self.acceptSharedPreferences(settings)
            self.updateLauncherPresentation()
        }
    }

    func saveSharedPreference(message: String, failure: String,
                              operation: @escaping @MainActor () async throws -> DroidAllyPreferences,
                              committed: (@MainActor () -> Void)? = nil) {
        if let blocker = sharedPreferenceBlocker {
            status.stringValue = blocker
            updateLauncherPresentation()
            return
        }
        preferenceRevision = UUID()
        preferenceSaveIssue = nil
        preferenceSaveMessage = message
        preferenceSaveTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.preferenceSaveTask = nil
                self.preferenceSaveMessage = nil
                if !self.quitting { self.updateLauncherPresentation() }
            }
            do {
                let saved = try await operation()
                guard !self.quitting else { return }
                self.acceptSharedPreferences(saved)
                committed?()
            } catch {
                guard !self.quitting else { return }
                self.preferenceSaveIssue = "\(failure) \(error.localizedDescription)"
                self.status.stringValue = self.preferenceSaveIssue ?? failure
            }
        }
        updateLauncherPresentation()
    }

    private func acceptSharedPreferences(_ settings: DroidAllyPreferences?) {
        savedSharedPreferences = settings
        if settings?.bulkWrapperOnboardingEnabled != true {
            if onboardingPending || onboarding.isRunning { cancelOnboarding() }
        }
    }
}
