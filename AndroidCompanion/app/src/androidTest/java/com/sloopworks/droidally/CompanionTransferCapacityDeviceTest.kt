package com.sloopworks.droidally

import android.content.Context
import android.content.ContextWrapper
import androidx.test.platform.app.InstrumentationRegistry
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.File
import java.util.UUID

/** Runs the real transfer store and encrypted journal in a private fixture on Android. */
class CompanionTransferCapacityDeviceTest {
    private class Fixture : AutoCloseable {
        private val target = InstrumentationRegistry.getInstrumentation().targetContext
        private val namespace = "transfer-reservation-${UUID.randomUUID()}"
        val directory = File(target.cacheDir, namespace).apply { mkdirs() }
        private val context = object : ContextWrapper(target) {
            override fun getFilesDir() = directory
            override fun getSharedPreferences(name: String, mode: Int) = target.getSharedPreferences(namespace + name, mode)
        }
        private val store = BridgeStore::class.java.getDeclaredConstructor(Context::class.java).apply { isAccessible = true }.newInstance(context)
        val journal = SecureJournal(context, "transfers", 262144)
        val owner: String
        var transfers = BridgeTransfers(context, store)
            private set

        init {
            val secret = store.startPairing()
            val pending = store.requestPair(JSONObject().put("request_id", UUID.randomUUID().toString())
                .put("mac_id", UUID.randomUUID().toString()).put("mac_name", "Transfer capacity fixture").put("pairing_secret", secret))
            owner = store.approvePair(pending.getString("pairing_id")).trustId
        }

        fun restart() { transfers = BridgeTransfers(context, store) }

        fun begin(size: Long, sha: String = "0".repeat(64)): String {
            val id = UUID.randomUUID().toString()
            transfers.begin(owner, JSONObject().put("transfer_id", id).put("direction", "mac_to_phone")
                .put("size", size).put("sha256", sha).put("display_name", "fixture.bin").put("mime_type", "application/octet-stream"))
            return id
        }

        fun receive(bytes: ByteArray): String {
            val sha = ProtocolRules.hash(bytes)
            val id = begin(bytes.size.toLong(), sha)
            transfers.put(id, owner, 0, sha, bytes)
            assertEquals("received", transfers.commit(id, owner).getString("status"))
            return id
        }

        override fun close() {
            for (name in listOf("bridge", "trusted_macs")) target.deleteSharedPreferences(namespace + name)
            directory.deleteRecursively()
        }
    }

    @Test fun declaredReservationsSurviveRestartAndCancellationFreesCapacity() = Fixture().use { fixture ->
        val saved = "Previously received file".toByteArray()
        val committed = fixture.receive(saved)
        val first = fixture.begin(ProtocolRules.MAX_FILE)
        val chunk = ByteArray(65536) { (it % 251).toByte() }
        fixture.transfers.put(first, fixture.owner, 0, ProtocolRules.hash(chunk), chunk)
        fixture.restart()
        assertEquals(chunk.size.toLong(), fixture.transfers.info(first, fixture.owner).getLong("accepted_bytes"))
        val refusal = assertThrows(BridgeFailure::class.java) { fixture.begin(ProtocolRules.MAX_FILE) }
        assertEquals(429, refusal.status)
        assertEquals("transfer_byte_capacity", refusal.code)

        val exact = fixture.begin(ProtocolRules.MAX_FILE - saved.size.toLong())
        fixture.transfers.cancelLocal(exact)
        fixture.transfers.cancelLocal(first)
        fixture.restart()
        assertEquals("cancelled", fixture.transfers.info(first, fixture.owner).getString("status"))
        assertEquals("receiving", fixture.transfers.info(fixture.begin(ProtocolRules.MAX_FILE), fixture.owner).getString("status"))
        assertArrayEquals(saved, fixture.transfers.sharedFile(committed).readBytes())
    }

    @Test fun upgradesPreserveVerifiedFilesAndRetireOnlyOversubscribedOrInterruptedWork() = Fixture().use { fixture ->
        val saved = "Keep this inbox item".toByteArray()
        val committed = fixture.receive(saved)
        val older = fixture.begin(ProtocolRules.MAX_FILE)
        val newer = fixture.begin(ProtocolRules.MAX_FILE - saved.size.toLong())
        val legacy = JSONArray(fixture.journal.read()!!)
        val second = (0 until legacy.length()).map(legacy::getJSONObject).single { it.getString("transfer_id") == newer }
        second.put("size", ProtocolRules.MAX_FILE)
        val stagedId = UUID.randomUUID().toString()
        val stagedPath = UUID.randomUUID().toString()
        val stagedFile = File(fixture.directory, "transfers/$stagedPath")
        stagedFile.writeText("Partial provider data")
        legacy.put(JSONObject(second.toString()).put("transfer_id", stagedId).put("file", stagedPath)
            .put("status", "staging").put("size", 0).put("local_bytes", stagedFile.length()).put("direction", "phone_to_mac"))
        fixture.journal.write(legacy.toString())

        repeat(2) {
            fixture.restart()
            assertEquals("receiving", fixture.transfers.info(older, fixture.owner).getString("status"))
            assertEquals("failed", fixture.transfers.info(newer, fixture.owner).getString("status"))
            assertEquals("failed", fixture.transfers.info(stagedId, fixture.owner).getString("status"))
            assertFalse(stagedFile.exists())
            assertArrayEquals(saved, fixture.transfers.sharedFile(committed).readBytes())
            assertEquals(1, fixture.transfers.received().length())
        }
    }
}
