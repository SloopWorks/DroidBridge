package com.sloopworks.droidally

internal fun pairingSecondsRemaining(deadlineMs: Long, nowMs: Long, currentAttempt: Boolean): Long {
    if (!currentAttempt || nowMs >= deadlineMs) return 0
    return 1 + (deadlineMs - nowMs - 1) / 1_000
}

internal fun canChangeConnectionProfile(displayedTrust: String?, selectedTrust: String?, running: Boolean, connected: Boolean): Boolean =
    displayedTrust != null && displayedTrust == selectedTrust && running && connected
