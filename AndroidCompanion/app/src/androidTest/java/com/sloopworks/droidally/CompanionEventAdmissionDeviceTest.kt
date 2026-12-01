package com.sloopworks.droidally

import android.content.Context
import android.content.ContextWrapper
import android.os.SystemClock
import androidx.test.platform.app.InstrumentationRegistry
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit

class CompanionEventAdmissionDeviceTest {
    private data class Trust(val id: String, val credential: String)

    private data class Reply(val status: Int, val envelope: JSONObject) {
        fun data(): JSONObject {
            assertEquals(envelope.optJSONObject("error")?.optString("code"), 200, status)
            return envelope.getJSONObject("data")
        }
    }

    private class Peer : AutoCloseable {
        private val target = InstrumentationRegistry.getInstrumentation().targetContext
        private val namespace = "event-admission-${UUID.randomUUID()}-"
        private val directory = File(target.cacheDir, namespace).apply { check(mkdir()) }
        private val context = object : ContextWrapper(target) {
            override fun getFilesDir() = directory
            override fun getSharedPreferences(name: String, mode: Int) =
                target.getSharedPreferences(namespace + name, mode)
        }
        val store = BridgeStore::class.java.getDeclaredConstructor(Context::class.java)
            .apply { isAccessible = true }.newInstance(context)
        private val server = BridgeHttpServer(store, port = 0).apply { start() }
        // Observe the production semaphore without changing it. Both names let
        // the exact same fixture reproduce the failure on the previous build.
        private val waitingSlot = BridgeHttpServer::class.java.declaredFields
            .single { it.name == "eventSlots" || it.name == "eventWaitSlot" }
            .apply { isAccessible = true }.get(server) as Semaphore
        val waiting: Boolean get() = waitingSlot.availablePermits() == 0

        fun request(path: String, authorization: String? = null, body: JSONObject? = null, timeout: Int = 4_000): Reply {
            val connection = PinnedTestClient.open(path, port = server.localPort)
            try {
                connection.connectTimeout = 3_000
                connection.readTimeout = timeout
                authorization?.let { connection.setRequestProperty("Authorization", it) }
                if (body != null) {
                    connection.requestMethod = "POST"
                    connection.doOutput = true
                    connection.outputStream.use { it.write(body.toString().toByteArray(Charsets.UTF_8)) }
                }
                val status = connection.responseCode
                val stream = if (status < 400) connection.inputStream else connection.errorStream
                return Reply(status, JSONObject(stream.bufferedReader().use { it.readText() }))
            } finally {
                connection.disconnect()
            }
        }

        fun pair(name: String): Trust {
            val secret = store.startPairing()
            try {
                val pending = request("/v1/pair", body = JSONObject()
                    .put("request_id", UUID.randomUUID().toString())
                    .put("pairing_secret", secret)
                    .put("mac_id", UUID.randomUUID().toString())
                    .put("mac_name", name))
                assertEquals(202, pending.status)
                val id = pending.envelope.getJSONObject("data").getString("pairing_id")
                val approval = store.approvePair(id)
                val paired = request("/v1/pair/$id", "Pairing $secret").data()
                assertEquals("approved", paired.getString("status"))
                return Trust(approval.trustId, paired.getString("credential"))
            } finally {
                store.denyPair()
            }
        }

        fun eventPage(trust: Trust, after: Long, waitMs: Int, epoch: String, limit: Int = 64, timeout: Int = 4_000): Reply =
            request("/v1/events?after=$after&wait_ms=$waitMs&epoch=$epoch&limit=$limit", "Bearer ${trust.credential}", timeout = timeout)

        override fun close() {
            server.close()
            for (name in listOf("bridge", "trusted_macs")) target.deleteSharedPreferences(namespace + name)
            directory.deleteRecursively()
        }
    }

    @Test fun contendingTrustedPeerReadsEventsWithoutTakingTheWaitingSlot() = Peer().use { peer ->
        val holder = peer.pair("Waiting QA Mac")
        val contender = peer.pair("Reading QA Mac")
        val initial = peer.request("/v1/events?after=0&wait_ms=0", "Bearer ${contender.credential}").data()
        val epoch = initial.getString("epoch")
        val cursor = initial.getLong("next_sequence")
        fun record(text: String, recipient: Trust? = null) =
            peer.store.event("clipboard_received", JSONObject().put("text", text), recipient?.id)
        record("holder-private", holder)
        val visible = record("contender-private", contender)
        val broadcast = record("both")
        val head = record("holder-private-tail", holder)

        val executor = Executors.newSingleThreadExecutor { task -> Thread(task, "DroidAlly-test-event-wait").apply { isDaemon = true } }
        try {
            val longPoll = executor.submit<Reply> { peer.eventPage(holder, head, 25_000, epoch, timeout = 30_000) }
            val waitUntil = SystemClock.elapsedRealtime() + 5_000
            while (!peer.waiting && !longPoll.isDone && SystemClock.elapsedRealtime() < waitUntil) Thread.sleep(10)
            assertTrue("The real TLS poll must hold the only waiting slot", peer.waiting && !longPoll.isDone)

            val first = peer.eventPage(contender, cursor, 25_000, epoch, limit = 1).data()
            assertFalse(first.getBoolean("reset_required"))
            assertEquals(visible, first.getLong("next_sequence"))
            assertEvents(first, "contender-private")

            val second = peer.eventPage(contender, visible, 0, epoch, limit = 1).data()
            assertEquals(head, second.getLong("next_sequence"))
            assertEvents(second, "both")

            val hiddenOnly = peer.eventPage(contender, broadcast, 25_000, epoch).data()
            assertEquals(head, hiddenOnly.getLong("next_sequence"))
            assertEvents(hiddenOnly)
            val reset = peer.eventPage(contender, head, 25_000, UUID.randomUUID().toString()).data()
            assertTrue(reset.getBoolean("reset_required"))
            assertEquals(epoch, reset.getString("epoch"))
            assertEquals(head, reset.getLong("next_sequence"))
            assertEvents(reset, "contender-private", "both")

            val future = peer.eventPage(contender, head + 1_000, 25_000, epoch, limit = 1).data()
            assertTrue(future.getBoolean("reset_required"))
            assertEquals(epoch, future.getString("epoch"))
            assertEquals(visible, future.getLong("next_sequence"))
            assertEvents(future, "contender-private")

            val shortEmpty = peer.eventPage(contender, head, 0, epoch).data()
            assertEquals(head, shortEmpty.getLong("next_sequence"))
            assertEvents(shortEmpty)
            val saturated = peer.eventPage(contender, head, 25_000, epoch)
            assertEquals(429, saturated.status)
            assertEquals("poll_capacity", saturated.envelope.getJSONObject("error").getString("code"))

            val diagnostics = peer.request("/v1/diagnostics", "Bearer ${contender.credential}").data()
            assertEquals(1, diagnostics.getInt("protocol"))
            assertTrue(diagnostics.getString("observed_at").isNotEmpty())
            val unauthorized = peer.request("/v1/events?after=$head&wait_ms=0")
            assertEquals(401, unauthorized.status)
            assertEquals("unauthorized", unauthorized.envelope.getJSONObject("error").getString("code"))
            assertEquals(400, peer.eventPage(contender, head, -1, epoch).status)
            assertEquals(400, peer.eventPage(contender, head, 25_001, epoch).status)
            assertEquals(400, peer.eventPage(contender, -1, 0, epoch).status)
            assertEquals(400, peer.eventPage(contender, head, 0, epoch, limit = 65).status)

            assertTrue("Further peers must finish while the first TLS poll still waits", peer.waiting && !longPoll.isDone)
            val release = record("release-holder", holder)
            val waited = longPoll.get(5, TimeUnit.SECONDS).data()
            assertEquals(release, waited.getLong("next_sequence"))
            assertEvents(waited, "release-holder")
            assertFalse(peer.waiting)
            assertEvents(peer.eventPage(contender, head, 0, epoch).data())
        } finally {
            executor.shutdownNow()
        }
    }

    @Test fun prunedTargetedHistoryAdvancesRemainingPeerWithoutRevealingContent() = Peer().use { peer ->
        val removed = peer.pair("Revoked QA Mac")
        val remaining = peer.pair("Remaining QA Mac")
        val initial = peer.request("/v1/events?after=0&wait_ms=0", "Bearer ${remaining.credential}").data()
        val cursor = initial.getLong("next_sequence")
        val epoch = initial.getString("epoch")
        val pruned = peer.store.event("clipboard_received", JSONObject().put("text", "revoked-private"), removed.id)
        peer.store.revoke(removed.id)

        val page = peer.eventPage(remaining, cursor, 0, epoch).data()
        assertFalse(page.getBoolean("reset_required"))
        assertEquals(pruned, page.getLong("next_sequence"))
        assertEvents(page)
        assertEquals(401, peer.eventPage(removed, cursor, 0, epoch).status)
    }

    private fun assertEvents(page: JSONObject, vararg expected: String) {
        val events = page.getJSONArray("events")
        val actual = (0 until events.length()).map { events.getJSONObject(it).getJSONObject("payload").getString("text") }
        assertEquals(expected.toList(), actual)
    }
}
