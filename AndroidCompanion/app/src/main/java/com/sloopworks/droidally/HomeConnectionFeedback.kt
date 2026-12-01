package com.sloopworks.droidally

internal data class ConnectionStartupFailure(val serviceStartedAtMs: Long, val message: String)

internal data class HomeConnectionSnapshot(
    val running: Boolean,
    val selectedTrust: String?,
    val selectedMac: String,
    val connected: Boolean,
    val trustedMacs: Set<String>,
    val startupFailure: ConnectionStartupFailure?
) {
    fun summary(): String = when {
        !running && trustedMacs.isNotEmpty() -> "Connection is off. Your paired Macs are saved."
        !running -> "Start the connection service, then pair your Mac."
        selectedTrust == null -> "Service is on. Pair a Mac or choose a trusted Mac to begin."
        connected -> "Ready for actions on $selectedMac."
        else -> "Waiting for $selectedMac. Check Connection setup if needed."
    }
}

internal sealed class HomeConnectionAction(val deadlineMs: Long, val progress: String) {
    class Start(val requestedAtMs: Long) : HomeConnectionAction(requestedAtMs + 12_000, "Starting connection service…")
    class Stop(requestedAtMs: Long) : HomeConnectionAction(requestedAtMs + 12_000, "Stopping service…")
    class Approve(requestedAtMs: Long) : HomeConnectionAction(requestedAtMs + 12_000, "Approving Mac…")
    class Pair(val trustId: String, val macName: String, expiresAtMs: Long) :
        HomeConnectionAction(expiresAtMs, "Mac approved. Waiting for pairing to finish.")
    class Refresh(requestedAtMs: Long) : HomeConnectionAction(requestedAtMs + 5_000, "Refreshing connection status…")

    val changesService: Boolean get() = this is Start || this is Stop
}

internal data class HomeFeedbackResult(val message: String, val followsConnection: Boolean = false)

internal fun settleHomeConnection(
    action: HomeConnectionAction,
    snapshot: HomeConnectionSnapshot?,
    nowMs: Long
): HomeFeedbackResult? {
    val expired = nowMs >= action.deadlineMs
    return when (action) {
        is HomeConnectionAction.Start -> {
            val failure = snapshot?.startupFailure?.takeIf { it.serviceStartedAtMs >= action.requestedAtMs }
            when {
                snapshot?.running == true -> HomeFeedbackResult(snapshot.summary(), followsConnection = true)
                failure != null -> HomeFeedbackResult(failure.message)
                expired -> HomeFeedbackResult("DroidAlly didn’t confirm the service started. Check Diagnostics or tap Start connection service to retry.")
                else -> null
            }
        }
        is HomeConnectionAction.Stop -> when {
            snapshot?.running == false -> HomeFeedbackResult(
                if (snapshot.trustedMacs.isEmpty()) "Connection service stopped." else "Connection service stopped. Your paired Macs are saved.",
                followsConnection = true
            )
            expired -> HomeFeedbackResult("DroidAlly didn’t confirm the service stopped. Check its status on Home and try Stop connection service again if it is still running.")
            else -> null
        }
        is HomeConnectionAction.Approve -> if (expired)
            HomeFeedbackResult("DroidAlly didn’t confirm approval. Check Trusted Macs and the Mac before starting a new pairing.")
        else null
        is HomeConnectionAction.Pair -> when {
            snapshot != null && action.trustId !in snapshot.trustedMacs ->
                HomeFeedbackResult("This Mac is no longer trusted. Start a new pairing to reconnect.")
            snapshot?.running == true && snapshot.connected && snapshot.selectedTrust == action.trustId ->
                HomeFeedbackResult("Connected to ${action.macName}.", followsConnection = true)
            snapshot?.running == false ->
                HomeFeedbackResult("Connection service stopped. Start it again, then use the saved pairing on the Mac if available.")
            snapshot != null && snapshot.selectedTrust != action.trustId ->
                HomeFeedbackResult("Mac approved. Choose ${action.macName} from the trusted Mac menu when you’re ready to use it.")
            expired -> HomeFeedbackResult("The Mac did not confirm pairing in time. On the Mac, choose Connect Companion if the pairing was saved. Otherwise, forget this Mac under Trusted Macs and start a new pairing.")
            else -> null
        }
        is HomeConnectionAction.Refresh -> when {
            snapshot != null -> HomeFeedbackResult(snapshot.summary(), followsConnection = true)
            expired -> HomeFeedbackResult("Connection status could not refresh. Existing Mac app windows are independent. Retry from Home.")
            else -> null
        }
    }
}
