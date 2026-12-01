package com.sloopworks.droidally

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.InputStream
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

/** Fixed-size transfer. Local staging and confirmed remote delivery are separate facts. */
class BridgeTransfers(private val context: Context, private val store: BridgeStore) {
    private data class Transfer(val id: String, val owner: String, var name: String, var mime: String,
        val size: Long, val sha: String, val file: File, val direction: String,
        var localBytes: Long = 0, val next: Int = 0, val committed: Boolean = false,
        val status: String = "receiving", val remoteBytes: Long = 0,
        val created: Long = System.currentTimeMillis(), val chunks: Map<Int, String> = emptyMap(),
        val cancelled: AtomicBoolean = AtomicBoolean(false), val batchId: String? = null)
    private val root = File(context.filesDir, "transfers").apply { mkdirs() }
    private val records = LinkedHashMap<String, Transfer>()
    private val journal = SecureJournal(context, "transfers", JOURNAL_LIMIT)
    private val retiredFiles = mutableSetOf<File>()
    private var cleanupAfterPersist = false
    private class StageRead(val transfer: Transfer, val deadline: Long) {
        val signal = android.os.CancellationSignal()
        val stream = java.util.concurrent.atomic.AtomicReference<InputStream?>()
        // 0=reading, 1=cancelled, 2=published. A timeout cannot revoke a completed stage.
        val state = java.util.concurrent.atomic.AtomicInteger(0)
        val timedOut = AtomicBoolean(false)
    }
    private val stagingReads = mutableMapOf<String, StageRead>()
    private companion object {
        const val STORAGE_LIMIT = 100L * 1024 * 1024
        const val LIFETIME_MS = 30 * 60_000L
        const val JOURNAL_LIMIT = 262_144
        const val MAX_CHUNKS = 800
        const val MAX_CHUNK_JOURNAL_BYTES = 74
        val removedStatuses = setOf("cancelled", "failed")
        val daemonThreads = java.util.concurrent.ThreadFactory { task -> Thread(task, "DroidAllyTransferCancellation").apply { isDaemon = true } }
        val deadlines = java.util.concurrent.ScheduledThreadPoolExecutor(1, daemonThreads).apply { removeOnCancelPolicy = true }
        val closeWork = java.util.concurrent.ThreadPoolExecutor(2, 2, 0, java.util.concurrent.TimeUnit.MILLISECONDS,
            java.util.concurrent.ArrayBlockingQueue<Runnable>(2), daemonThreads, java.util.concurrent.ThreadPoolExecutor.AbortPolicy())
    }
    private fun cancelRead(read: StageRead, timeout: Boolean = false) {
        if (!read.state.compareAndSet(0, 1)) return
        if (timeout) read.timedOut.set(true)
        read.transfer.cancelled.set(true)
        // Neither a timer nor the UI waits on provider Binder or stream-close work.
        // Admission retains this read until stage() finally exits, even if a provider ignores cancellation.
        try { closeWork.execute {
            runCatching { read.stream.get()?.close() }
            runCatching { read.signal.cancel() }
        } } catch (_: java.util.concurrent.RejectedExecutionException) {
            // Fail publication closed; do not create another thread or unbounded queue.
        }
    }
    private fun checkRead(read: StageRead) {
        check(read.state.get() == 0 && !read.transfer.cancelled.get() && !Thread.currentThread().isInterrupted &&
            android.os.SystemClock.elapsedRealtime() < read.deadline) { "File preparation cancelled or timed out" }
    }
    private var healthy = true
    init {
        var changed = false
        runCatching {
            val encoded = journal.read() ?: return@runCatching
            val saved = JSONArray(encoded); require(saved.length() <= 32)
            // The credential roster is durable before revocation cleanup.
            // If it cannot be read, do not expose or reclaim any saved copy.
            val trusted = store.trusted()
            val now = System.currentTimeMillis()
            val paths = mutableSetOf<String>()
            for (i in 0 until saved.length()) {
                val value = saved.getJSONObject(i); val path = value.getString("file")
                require(runCatching { UUID.fromString(path) }.isSuccess && paths.add(path))
                val created = value.getLong("created")
                if (now - created !in 0..LIFETIME_MS) { changed = true; continue }
                val file = File(root, path); val size = value.getLong("size"); val owner = value.getString("owner")
                var local = value.getLong("local_bytes"); var status = value.getString("status")
                // Older journals may have saved progress while the provider was still staging.
                val localLimit = if (status == "staging") ProtocolRules.MAX_FILE else size
                require(size in 0..ProtocolRules.MAX_FILE && local in 0..localLimit && file.canonicalFile.parentFile == root.canonicalFile)
                if (status !in removedStatuses && !trusted.has(owner)) { changed = true; status = "cancelled" }
                if (status == "staging") { changed = true; status = "failed" }
                if (status !in removedStatuses && (!file.isFile || file.length() < local)) {
                    // A prior version could unlink one file before the journal
                    // recorded its removal. Keep the other valid transfers.
                    status = "failed"
                    changed = true
                }
                val hashes = value.getJSONObject("chunks")
                val chunks = mutableMapOf<Int, String>()
                if (status in removedStatuses) {
                    if (local != 0L || hashes.length() > 0 || value.getBoolean("committed")) changed = true
                    local = 0
                } else {
                    require(hashes.length() <= MAX_CHUNKS)
                    hashes.keys().forEach { chunks[it.toInt()] = hashes.getString(it) }
                    if (file.length() != local) RandomAccessFile(file, "rw").use { it.setLength(local); it.fd.sync() }
                }
                val id = value.getString("transfer_id")
                records[id] = Transfer(id, owner, value.getString("display_name"), value.getString("mime_type"), size,
                    value.getString("sha256"), file, value.getString("direction"), local, value.getInt("next_index"),
                    status !in removedStatuses && value.getBoolean("committed"), status, value.optLong("remote_bytes", 0),
                    created, chunks, batchId = value.optString("batch_id").takeIf { it.isNotEmpty() && it != "null" })
            }
            // Legacy journals could admit more in-flight bytes than the phone had room for.
            // Keep verified files and honor older reservations first. Retire excess partial
            // uploads without hiding the inbox or deleting any previously verified file.
            var remaining = STORAGE_LIMIT - records.values.filter { it.status != "receiving" }.sumOf { it.localBytes }
            for (transfer in records.values.filter { it.status == "receiving" }) {
                if (transfer.size <= remaining) remaining -= transfer.size
                else {
                    records[transfer.id] = retired(transfer, "failed")
                    changed = true
                }
            }
        }.onFailure { healthy = false; records.clear() }
        if (healthy) {
            if (changed) {
                cleanupAfterPersist = true
                // Temporary write failure must not hide the other verified
                // files. Retry the repaired snapshot before reclaiming files.
                runCatching { persist(records.values) }
            } else {
                pruneUnowned(records.values)
            }
        }
    }
    private fun persist(rows: Collection<Transfer>, reserveProgress: Boolean = false) {
        val array = JSONArray(rows.map { t -> info(t).put("owner", t.owner).put("file", t.file.name).put("created", t.created)
            .put("local_bytes", if (t.status == "staging") 0 else t.localBytes)
            .put("remote_bytes", t.remoteBytes).put("chunks", JSONObject(t.chunks.mapKeys { it.key.toString() })) })
        val encoded = array.toString()
        val remaining = if (reserveProgress) rows.sumOf {
            when (it.status) {
                // Allow the admitted upload to finish without another history
                // slot check partway through its chunks.
                "receiving" -> maxOf(0L, minOf(MAX_CHUNKS.toLong(), it.size) - it.next) * MAX_CHUNK_JOURNAL_BYTES + 48
                "staging" -> 2_048L
                else -> 0L
            }
        } else 0L
        if (encoded.toByteArray(Charsets.UTF_8).size + remaining > JOURNAL_LIMIT) {
            throw BridgeFailure(429, "transfer_history_capacity")
        }
        journal.write(encoded)
        if (cleanupAfterPersist) {
            cleanupAfterPersist = false
            pruneUnowned(rows)
        }
    }
    private fun reclaim(file: File) {
        if (!file.exists() || file.delete()) retiredFiles.remove(file)
        else retiredFiles.add(file)
    }
    private fun pruneUnowned(rows: Collection<Transfer>) {
        val owned = rows.filter { it.status !in removedStatuses }.map { it.file }.toSet()
        root.listFiles()?.filter { it !in owned }?.forEach(::reclaim)
    }
    private fun retired(t: Transfer, status: String) =
        t.copy(localBytes = 0, committed = false, status = status, chunks = emptyMap())

    private fun dispose(t: Transfer) {
        t.cancelled.set(true)
        stagingReads[t.id]?.let { cancelRead(it) }
        reclaim(t.file)
    }
    private fun replacePersisted(previous: Transfer, replacement: Transfer) {
        persist(records.values.map { if (it === previous) replacement else it })
        records[previous.id] = replacement
    }
    @Synchronized private fun expire() {
        val now = System.currentTimeMillis()
        val expired = records.values.filter { now - it.created !in 0..LIFETIME_MS }
        if (expired.isEmpty()) return
        val expiredIDs = expired.map { it.id }.toSet()
        persist(records.values.filter { it.id !in expiredIDs })
        expired.forEach { records.remove(it.id); dispose(it) }
    }
    private fun activeCount() = records.values.count { it.status in listOf("staging", "receiving", "ready") }
    private fun reservedBytes(): Long {
        val retained = records.values.map { it.file }.toSet() + stagingReads.values.map { it.transfer.file }
        val cleanup = if (cleanupAfterPersist) root.listFiles().orEmpty().asIterable() else retiredFiles
        return stagingReads.size * ProtocolRules.MAX_FILE + cleanup.filter { it !in retained }.sumOf(File::length) + records.values.sumOf {
            when {
                it.id in stagingReads -> 0L
                it.status == "receiving" -> it.size
                it.status in removedStatuses -> it.file.length()
                else -> it.localBytes
            }
        }
    }
    private fun admit(size: Long): Transfer? {
        if (!healthy) throw BridgeFailure(503, "transfer_journal_unavailable")
        expire()
        if (cleanupAfterPersist) persist(records.values)
        if (activeCount() >= 2) throw BridgeFailure(429, "transfer_capacity")
        retiredFiles.toList().forEach(::reclaim)
        if (reservedBytes() + size > STORAGE_LIMIT) throw BridgeFailure(429, "transfer_byte_capacity")
        if (records.size < 32) return null
        return records.values.firstOrNull { it.status in removedStatuses || it.status == "downloaded" }
            ?: throw BridgeFailure(429, "transfer_history_capacity")
    }
    private fun admitPersisted(t: Transfer, victim: Transfer?) {
        check(t.file.createNewFile())
        try { persist(records.values.filter { it !== victim } + t, reserveProgress = true) }
        catch (failure: Exception) {
            reclaim(t.file)
            throw failure
        }
        if (victim != null) { records.remove(victim.id); dispose(victim) }
        records[t.id] = t
    }
    @Synchronized fun begin(owner: String, json: JSONObject): JSONObject {
        if (!store.trusted().has(owner)) throw SecurityException("Trust revoked")
        val id = json.getString("transfer_id"); require(runCatching { UUID.fromString(id) }.isSuccess)
        val size = json.getLong("size"); require(size in 0..ProtocolRules.MAX_FILE)
        val hash = json.getString("sha256"); require(hash.matches(Regex("[a-f0-9]{64}")))
        require(json.getString("direction") == "mac_to_phone")
        val name = ProtocolRules.safeName(json.getString("display_name")); val mime = json.optString("mime_type", "application/octet-stream").take(128)
        records[id]?.let { if (it.owner != owner) throw SecurityException("Wrong transfer owner"); if (it.size != size || it.sha != hash || it.name != name || it.mime != mime) throw BridgeFailure(409, "transfer_conflict"); return info(it) }
        val victim = admit(size)
        val file = File(root, UUID.randomUUID().toString())
        val transfer = Transfer(id, owner, name, mime, size, hash, file, "mac_to_phone")
        admitPersisted(transfer, victim)
        return info(transfer)
    }
    @Synchronized private fun owned(id: String, owner: String): Transfer {
        if (!healthy) throw BridgeFailure(503, "transfer_journal_unavailable")
        expire(); val t = records[id] ?: throw BridgeFailure(404, "unknown_transfer")
        if (t.owner != owner) throw SecurityException("Wrong transfer owner")
        return t
    }
    @Synchronized fun info(id: String, owner: String) = info(owned(id, owner))
    private fun info(t: Transfer) = JSONObject().put("transfer_id", t.id).put("display_name", t.name).put("mime_type", t.mime).put("size", t.size).put("sha256", t.sha)
        .put("direction", t.direction).put("next_index", t.next).put("accepted_bytes", if (t.direction == "phone_to_mac") t.remoteBytes else t.localBytes)
        .put("staged_bytes", t.localBytes).put("committed", t.committed).put("chunk_size", 65536).put("status", t.status)
        .put("batch_id", t.batchId ?: JSONObject.NULL)
    @Synchronized fun put(id: String, owner: String, index: Int, hash: String, bytes: ByteArray): JSONObject {
        val t = owned(id, owner)
        require(t.direction == "mac_to_phone" && index in 0 until MAX_CHUNKS && bytes.size <= 65536 && hash.matches(Regex("[a-f0-9]{64}")))
        if (t.cancelled.get() || t.status in removedStatuses) throw BridgeFailure(409, "transfer_cancelled")
        require(ProtocolRules.hash(bytes) == hash) { "Chunk hash mismatch" }
        t.chunks[index]?.let { if (it != hash) throw BridgeFailure(409, "chunk_conflict"); return info(t) }
        require(!t.committed && index == t.next && t.localBytes + bytes.size <= t.size && bytes.isNotEmpty())
        require(t.file.isFile && t.file.length() >= t.localBytes)
        val advanced = t.copy(chunks = t.chunks + (index to hash), next = index + 1, localBytes = t.localBytes + bytes.size)
        RandomAccessFile(t.file, "rw").use { output ->
            try {
                // Discard any unjournaled tail from an interrupted append.
                output.setLength(t.localBytes)
                output.seek(t.localBytes)
                output.write(bytes)
                output.fd.sync()
                replacePersisted(t, advanced)
            } catch (failure: Exception) {
                runCatching { output.setLength(t.localBytes); output.fd.sync() }
                throw failure
            }
        }
        return info(advanced)
    }
    fun commit(id: String, owner: String): JSONObject {
        val t = synchronized(this) { owned(id, owner).also { require(it.localBytes == it.size && !it.cancelled.get()) } }
        val digest = digest(t.file.inputStream())
        synchronized(this) {
            val current = owned(id, owner)
            require(current.file == t.file && digest == current.sha && current.file.length() == current.size &&
                current.localBytes == current.size && !current.cancelled.get() && current.status !in removedStatuses)
            if (!store.trusted().has(owner)) throw SecurityException("Trust revoked")
            if (current.committed) return info(current)
            val received = current.copy(committed = true, status = "received")
            replacePersisted(current, received)
            return info(received).also { store.event("file_received", it, owner) }
        }
    }
    @Synchronized fun read(id: String, owner: String, index: Int): ByteArray {
        val t = owned(id, owner); require(t.direction == "phone_to_mac" && t.committed && index >= 0 && !t.cancelled.get())
        val offset = index.toLong() * 65536; require(offset <= t.size)
        return RandomAccessFile(t.file, "r").use { file -> file.seek(offset); ByteArray(minOf(65536L, t.size - offset).toInt()).also { file.readFully(it) } }
    }
    @Synchronized fun remoteReceipt(id: String, owner: String, request: JSONObject): JSONObject {
        val t = owned(id, owner); require(t.direction == "phone_to_mac" && !t.cancelled.get())
        val bytes = request.getLong("accepted_bytes"); require(bytes in t.remoteBytes..t.size)
        val complete = request.getString("status") == "downloaded"
        if (complete) require(bytes == t.size && request.getString("sha256") == t.sha)
        val receipt = t.copy(remoteBytes = bytes, status = if (complete) "downloaded" else t.status)
        replacePersisted(t, receipt)
        return info(receipt)
    }
    @Synchronized fun cancel(id: String, owner: String): JSONObject {
        val transfer = owned(id, owner)
        // A delayed Mac cancellation may arrive after the phone confirmed delivery.
        if (transfer.direction == "mac_to_phone" && transfer.committed && transfer.status == "received") {
            throw BridgeFailure(409, "transfer_already_committed")
        }
        return cancelLocal(id)
    }
    @Synchronized fun cancelLocal(id: String): JSONObject {
        val t = records[id] ?: throw BridgeFailure(404, "unknown_transfer")
        replacePersisted(t, retired(t, "cancelled"))
        dispose(t)
        return JSONObject().put("cancelled", true)
    }
    fun stage(uri: Uri, recipientTrustId: String = store.selectedTrust() ?: throw IllegalArgumentException("Choose a trusted Mac"), batchId: String? = null, onProgress: (Long) -> Unit = {}): JSONObject {
        require(uri.scheme == "content" && store.trusted().has(recipientTrustId))
        require(batchId == null || runCatching { UUID.fromString(batchId) }.isSuccess)
        val id = UUID.randomUUID().toString(); val file = File(root, UUID.randomUUID().toString())
        val t = Transfer(id, recipientTrustId, "Shared file", "application/octet-stream", 0, "", file, "phone_to_mac", status = "staging", batchId = batchId)
        val read = StageRead(t, android.os.SystemClock.elapsedRealtime() + 30_000)
        synchronized(this) {
            if (stagingReads.size >= 2) throw BridgeFailure(429, "staging_reader_capacity")
            admitPersisted(t, admit(ProtocolRules.MAX_FILE))
            stagingReads[id] = read
        }
        val timeout = deadlines.schedule({ cancelRead(read, timeout = true) },
            maxOf(0, read.deadline - android.os.SystemClock.elapsedRealtime()), java.util.concurrent.TimeUnit.MILLISECONDS)
        val ready = try {
            checkRead(read)
            context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null, read.signal)?.use {
                if (it.moveToFirst()) synchronized(this) { t.name = ProtocolRules.safeName(it.getString(0) ?: t.name) }
            }
            checkRead(read)
            val mime = context.contentResolver.getType(uri) ?: "application/octet-stream"
            checkRead(read)
            synchronized(this) { t.mime = mime.take(128) }
            val digest = MessageDigest.getInstance("SHA-256"); var total = 0L
            context.contentResolver.openAssetFileDescriptor(uri, "r", read.signal)!!.use { descriptor ->
                descriptor.createInputStream().use { input ->
                    read.stream.set(input); checkRead(read)
                    file.outputStream().use { output ->
                        val block = ByteArray(65536)
                        while (true) {
                            checkRead(read)
                            val count = input.read(block)
                            // close() may wake a blocked read with EOF: never publish that truncated result.
                            checkRead(read)
                            if (count < 0) break
                            total += count; require(total <= ProtocolRules.MAX_FILE); digest.update(block, 0, count); output.write(block, 0, count)
                            synchronized(this) { t.localBytes = total }; onProgress(total)
                        }
                        output.fd.sync()
                    }
                }
            }
            synchronized(this) {
                checkRead(read)
                if (!store.trusted().has(recipientTrustId)) throw SecurityException("Trust revoked")
                check(read.state.compareAndSet(0, 2)) { "File preparation cancelled or timed out" }
                require(records[id] === t)
                val complete = t.copy(size = total, sha = digest.digest().joinToString("") { "%02x".format(it) }, committed = true, status = "ready")
                replacePersisted(t, complete)
                complete
            }
        } catch (failure: Exception) {
            synchronized(this) {
                if (records[id] === t) {
                    val stopped = retired(t, if (read.timedOut.get() || !t.cancelled.get()) "failed" else "cancelled")
                    try {
                        replacePersisted(t, stopped)
                        dispose(t)
                    } catch (persistenceFailure: Exception) {
                        // Recovery can retire the old staging record. Keep its
                        // file until our next successful journal write.
                        records[id] = stopped
                        cleanupAfterPersist = true
                        failure.addSuppressed(persistenceFailure)
                    }
                }
            }
            throw failure
        } finally {
            timeout.cancel(false)
            read.stream.set(null)
            // Cancellation can unlink a file while the provider still holds an
            // open descriptor. Keep its reservation until the reader has exited.
            synchronized(this) { stagingReads.remove(id) }
        }
        return synchronized(this) {
            require(records[id] === ready && !ready.cancelled.get() && store.trusted().has(recipientTrustId))
            info(ready).also { store.event("file_shared", it, recipientTrustId) }
        }
    }
    @Synchronized fun listLocal(): JSONArray { expire(); return JSONArray(records.values.map { info(it).put("owner", it.owner).put("can_cancel", it.status !in listOf("cancelled", "failed")) }) }
    @Synchronized fun received() = JSONArray(records.values.filter { it.status == "received" && it.committed && !it.cancelled.get() }.map { info(it) })
    @Synchronized internal fun sharedFile(id: String): File {
        expire()
        val t = records[id] ?: throw BridgeFailure(404, "unknown_transfer")
        require(healthy && t.direction == "mac_to_phone" && t.committed && t.status == "received" && !t.cancelled.get()) { "Only a verified received file may be shared" }
        require(t.file.canonicalFile.parentFile == root.canonicalFile && t.file.isFile && t.file.length() == t.size)
        return t.file
    }
    @Synchronized internal fun sharedMetadata(id: String): JSONObject { sharedFile(id); return info(records.getValue(id)) }
    fun shareUri(id: String): Uri { sharedFile(id); return Uri.Builder().scheme("content").authority("${context.packageName}.transfers").appendPath(id).build() }
    fun thumbnail(id: String, maxEdge: Int = 256): android.graphics.Bitmap? = runCatching {
        require(maxEdge in 32..512)
        val metadata = sharedMetadata(id)
        require(metadata.getString("mime_type").startsWith("image/"))
        val file = sharedFile(id)
        val bounds = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
        android.graphics.BitmapFactory.decodeFile(file.path, bounds)
        require(bounds.outWidth in 1..32768 && bounds.outHeight in 1..32768)
        var sample = 1
        while (bounds.outWidth / sample > maxEdge || bounds.outHeight / sample > maxEdge) sample *= 2
        android.graphics.BitmapFactory.decodeFile(file.path, android.graphics.BitmapFactory.Options().apply { inSampleSize = sample })
    }.getOrNull()
    fun exportReceived(id: String, destination: Uri) {
        val input = synchronized(this) { sharedFile(id).inputStream() }
        input.use { source -> context.contentResolver.openOutputStream(destination)!!.use { source.copyTo(it, 65536) } }
    }
    @Synchronized fun revoke(owner: String) {
        val matches = records.values.filter { it.owner == owner }
        if (matches.isEmpty()) return
        // Trust has already been revoked. Stop readers even when filesystem
        // cleanup must wait for the journal to become writable again.
        matches.forEach { t ->
            t.cancelled.set(true)
            stagingReads[t.id]?.let { cancelRead(it) }
        }
        val cancelled = matches.associate { it.id to retired(it, "cancelled") }
        try {
            persist(records.values.map { cancelled[it.id] ?: it })
        } catch (failure: Exception) {
            records.putAll(cancelled)
            cleanupAfterPersist = true
            throw failure
        }
        records.putAll(cancelled)
        matches.forEach { reclaim(it.file) }
    }
    private fun digest(input: InputStream): String = input.use { val d = MessageDigest.getInstance("SHA-256"); val block = ByteArray(65536); while (true) { val n = it.read(block); if (n < 0) break; d.update(block, 0, n) }; d.digest().joinToString("") { byte -> "%02x".format(byte) } }
}
