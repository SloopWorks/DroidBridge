package com.sloopworks.droidally

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class HomeConnectionFeedbackTest {
    private val off = HomeConnectionSnapshot(false, null, "Mac", false, emptySet(), null)
    private val on = off.copy(running = true)
    private val connected = on.copy(selectedTrust = "expected", selectedMac = "Expected Mac", connected = true,
        trustedMacs = setOf("expected"))

    @Test
    fun startWaitsForServiceAndIgnoresOlderStartupFailure() {
        val start = HomeConnectionAction.Start(1_000)
        val oldFailure = off.copy(startupFailure = ConnectionStartupFailure(999, "Previous startup error"))
        assertNull(settleHomeConnection(start, oldFailure, 1_010))
        val running = settleHomeConnection(start, on, 1_020)!!
        assertEquals("Service is on. Pair a Mac or choose a trusted Mac to begin.", running.message)
        assertTrue(running.followsConnection)
    }

    @Test
    fun startShowsCurrentServiceFailureWithRecoveryInstructions() {
        val start = HomeConnectionAction.Start(1_000)
        val message = "DroidAlly couldn’t open its local connection port. Stop the legacy service and retry."
        val failure = off.copy(startupFailure = ConnectionStartupFailure(1_002, message))
        val resolved = settleHomeConnection(start, failure, 1_010)!!
        assertEquals(message, resolved.message)
        assertFalse(resolved.followsConnection)
    }

    @Test
    fun serviceProgressIsBoundedWhenTheExpectedStateCannotBeConfirmed() {
        val start = HomeConnectionAction.Start(10)
        val stop = HomeConnectionAction.Stop(10)
        assertNull(settleHomeConnection(start, off, start.deadlineMs - 1))
        assertTrue(settleHomeConnection(start, null, start.deadlineMs)!!.message.contains("didn’t confirm the service started"))
        assertNull(settleHomeConnection(stop, connected, stop.deadlineMs - 1))
        assertTrue(settleHomeConnection(stop, connected, stop.deadlineMs)!!.message.contains("try Stop connection service again"))
        val stopped = settleHomeConnection(stop, connected.copy(running = false, connected = false), 20)!!
        assertEquals("Connection service stopped. Your paired Macs are saved.", stopped.message)
        assertTrue(stopped.followsConnection)
    }

    @Test
    fun pairingRequiresAnAuthenticatedHeartbeatFromTheExactApprovedTrust() {
        val pair = HomeConnectionAction.Pair("expected", "Expected Mac", 2_000)
        val waiting = connected.copy(connected = false)
        assertNull(settleHomeConnection(pair, waiting, 1_999))
        val different = connected.copy(selectedTrust = "other", selectedMac = "Other Mac",
            trustedMacs = setOf("other", "expected"))
        val approved = settleHomeConnection(pair, different, 1_500)!!
        assertTrue(approved.message.contains("Choose Expected Mac"))
        assertFalse(approved.followsConnection)
        val finished = settleHomeConnection(pair, connected, 1_500)!!
        assertEquals("Connected to Expected Mac.", finished.message)
        assertTrue(finished.followsConnection)
    }

    @Test
    fun pairingSettlesOnExpiryOrLostPrerequisites() {
        val pair = HomeConnectionAction.Pair("expected", "Expected Mac", 2_000)
        val expired = settleHomeConnection(pair, connected.copy(connected = false), 2_000)!!
        assertTrue(expired.message.contains("Connect Companion"))
        val removed = settleHomeConnection(pair, on, 1_500)!!
        assertTrue(removed.message.contains("no longer trusted"))
        val stopped = settleHomeConnection(pair, connected.copy(running = false), 1_500)!!
        assertTrue(stopped.message.contains("Start it again"))
    }

    @Test
    fun explicitRefreshAndPendingApprovalDoNotLeaveEndlessProgress() {
        val refresh = HomeConnectionAction.Refresh(10)
        assertNull(settleHomeConnection(refresh, null, refresh.deadlineMs - 1))
        assertTrue(settleHomeConnection(refresh, null, refresh.deadlineMs)!!.message.contains("Retry from Home"))
        assertEquals("Ready for actions on Expected Mac.", settleHomeConnection(refresh, connected, 20)!!.message)
        val approve = HomeConnectionAction.Approve(10)
        assertNull(settleHomeConnection(approve, connected, approve.deadlineMs - 1))
        assertTrue(settleHomeConnection(approve, connected, approve.deadlineMs)!!.message.contains("check", ignoreCase = true))
    }
}
