package com.sloopworks.droidally

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.MatrixCursor
import android.graphics.ImageDecoder
import android.net.Uri
import android.os.Binder
import android.os.Bundle
import android.os.ParcelFileDescriptor
import android.os.PersistableBundle
import android.os.SystemClock
import android.provider.OpenableColumns
import java.io.File
import java.io.FileNotFoundException
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

private const val PNG = "image/png"
private val clipToken = Regex("[0-9a-f]{32}")
private val clipDigest = Regex("[0-9a-f]{64}")

/** ADB is the only writer. The provider never reads the phone's clipboard. */
class ClipboardImageCommandProvider : ClipboardOnlyProvider() {
    private fun enforceShell() {
        if (Binder.getCallingUid() != 2000) throw SecurityException("ADB shell required")
    }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        enforceShell()
        val parts = uri.pathSegments
        if (mode != "w" || uri.authority != "${context!!.packageName}.clipboard-command" ||
            uri.query != null || uri.fragment != null || parts.size != 2 || parts[0] != "stage" || !clipToken.matches(parts[1])) {
            throw FileNotFoundException("Invalid image staging request")
        }
        return ClipboardImages.get(context!!).stage(parts[1])
    }

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle {
        enforceShell()
        val store = ClipboardImages.get(context!!)
        val result = when (method) {
            "status" -> if (arg == null) "ready" else "invalid_request"
            "publish" -> {
                val fields = arg?.split(':', limit = 4)
                val bytes = fields?.getOrNull(1)?.toLongOrNull()
                if (fields == null || fields.size != 3 || !clipToken.matches(fields[0]) ||
                    bytes == null || bytes !in 1..ClipboardImages.MAX_BYTES || bytes.toString() != fields[1] ||
                    !clipDigest.matches(fields[2])) "invalid_request"
                else store.publish(fields[0], bytes, fields[2])
            }
            "discard" -> if (arg != null && clipToken.matches(arg)) store.discard(arg) else "invalid_request"
            else -> "invalid_request"
        }
        return Bundle().apply { putString("droidally_clipboard", result) }
    }
}

/** Android grants the focused recipient temporary read access to this one clipboard URI. */
class ClipboardImageProvider : ClipboardOnlyProvider() {
    private fun token(uri: Uri): String {
        val part = uri.pathSegments.singleOrNull()
        if (uri.authority != "${context!!.packageName}.clipboard-image" || uri.query != null ||
            uri.fragment != null || part == null || !clipToken.matches(part)) throw FileNotFoundException("Invalid clipboard image")
        return part
    }

    override fun getType(uri: Uri): String { token(uri); return PNG }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (mode != "r") throw FileNotFoundException("Clipboard images are read-only")
        return ClipboardImages.get(context!!).open(token(uri))
    }

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?, selectionArgs: Array<out String>?, sortOrder: String?): Cursor {
        val bytes = ClipboardImages.get(context!!).size(token(uri))
        val columns = projection ?: arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        return MatrixCursor(columns).apply {
            addRow(columns.map { column -> when (column) {
                OpenableColumns.DISPLAY_NAME -> "DroidAlly Clipboard.png"
                OpenableColumns.SIZE -> bytes
                else -> null
            } })
        }
    }
}

abstract class ClipboardOnlyProvider : ContentProvider() {
    final override fun onCreate() = true
    override fun getType(uri: Uri): String? = null
    override fun query(uri: Uri, projection: Array<out String>?, selection: String?, selectionArgs: Array<out String>?, sortOrder: String?): Cursor? = null
    final override fun insert(uri: Uri, values: ContentValues?): Uri? = throw UnsupportedOperationException()
    final override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = throw UnsupportedOperationException()
    final override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = throw UnsupportedOperationException()
}

private class ClipboardImages(private val context: Context) {
    private enum class Phase { STAGING, READY, INVALID, PUBLISHED, RESTORED }
    private class Asset(val token: String, var file: File, var phase: Phase, var reader: ParcelFileDescriptor? = null) {
        var bytes = 0L
        var digest = ""
        var expiresAt = 0L
        var deadline: ScheduledFuture<*>? = null
    }

    private val directory = File(context.cacheDir, "clipboard-images-v1").apply { mkdirs() }
    private val assets = linkedMapOf<String, Asset>()
    private val readers = ThreadPoolExecutor(0, CAPACITY, 30, TimeUnit.SECONDS, SynchronousQueue())
    private val expiry = ScheduledThreadPoolExecutor(1).apply { removeOnCancelPolicy = true }
    private var latest: String? = null

    init { restoreCachedAssets() }

    @Synchronized private fun restoreCachedAssets() {
        val now = System.currentTimeMillis()
        for (file in directory.listFiles().orEmpty().sortedBy(File::lastModified)) {
            val token = file.name.removeSuffix(".png")
            val age = now - file.lastModified()
            if (!file.name.endsWith(".png") || !clipToken.matches(token) || !file.isFile ||
                age !in 0 until PUBLISHED_MS || file.length() !in 1..MAX_BYTES || assets.size >= CAPACITY) {
                file.delete()
                continue
            }
            // Keep existing URI reads usable after process death. Publication is
            // deliberately not replayed because the prior side effect is uncertain.
            val asset = Asset(token, file, Phase.RESTORED)
            assets[token] = asset
            latest = token
            expireAfter(asset, PUBLISHED_MS - age)
        }
    }

    @Synchronized fun stage(token: String): ParcelFileDescriptor {
        pruneExpired()
        if (assets.containsKey(token)) throw FileNotFoundException("Image token already used")
        if (assets.size >= CAPACITY) {
            val obsolete = assets.values.firstOrNull { it.token != latest && (it.phase == Phase.PUBLISHED || it.phase == Phase.RESTORED) }
            if (obsolete != null) remove(obsolete)
        }
        if (assets.size >= CAPACITY) throw FileNotFoundException("Clipboard image staging is busy")
        val temporary = File.createTempFile("incoming-", ".stage", directory)
        val (reader, writer) = try { ParcelFileDescriptor.createReliablePipe() }
        catch (failure: Exception) { temporary.delete(); throw failure }
        val asset = Asset(token, temporary, Phase.STAGING, reader)
        assets[token] = asset
        expireAfter(asset, STAGED_MS)
        try {
            readers.execute { receive(asset, reader) }
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            remove(asset)
            writer.close()
            throw FileNotFoundException("Clipboard image staging is busy")
        }
        return writer
    }

    private fun receive(asset: Asset, reader: ParcelFileDescriptor) {
        var count = 0L
        val digest = MessageDigest.getInstance("SHA-256")
        val valid = runCatching {
            ParcelFileDescriptor.AutoCloseInputStream(reader).use { input ->
                asset.file.outputStream().use { output ->
                    val buffer = ByteArray(64 * 1024)
                    while (true) {
                        val size = input.read(buffer)
                        if (size < 0) break
                        count += size
                        require(count <= MAX_BYTES)
                        digest.update(buffer, 0, size)
                        output.write(buffer, 0, size)
                    }
                }
                reader.checkError()
            }
            validatePng(asset.file)
        }.isSuccess
        synchronized(this) {
            if (assets[asset.token] !== asset) {
                asset.file.delete()
                return
            }
            asset.reader = null
            if (!valid) {
                asset.file.delete()
                asset.phase = Phase.INVALID
            } else {
                asset.bytes = count
                asset.digest = digest.digest().joinToString("") { "%02x".format(it) }
                asset.phase = Phase.READY
            }
        }
    }

    private fun validatePng(file: File) {
        RandomAccessFile(file, "r").use { data ->
            require(data.length() >= 45)
            val header = ByteArray(8).also(data::readFully)
            require(header.contentEquals(byteArrayOf(0x89.toByte(), 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a)))
            data.seek(data.length() - 12)
            val end = ByteArray(12).also(data::readFully)
            require(end.contentEquals(byteArrayOf(0, 0, 0, 0, 0x49, 0x45, 0x4e, 0x44, 0xae.toByte(), 0x42, 0x60, 0x82.toByte())))
        }
        ImageDecoder.decodeBitmap(ImageDecoder.createSource(file)) { decoder, info, _ ->
            require(info.mimeType == PNG && info.size.width in 1..2560 && info.size.height in 1..2560)
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            decoder.setTargetSize(1, 1)
            decoder.setOnPartialImageListener { false }
        }.recycle()
    }

    @Synchronized fun publish(token: String, bytes: Long, digest: String): String {
        pruneExpired()
        val asset = assets[token] ?: return "not_found"
        when (asset.phase) {
            Phase.STAGING -> return "pending"
            Phase.INVALID -> return "invalid_image"
            Phase.RESTORED -> return "unavailable"
            Phase.READY, Phase.PUBLISHED -> if (asset.bytes != bytes || asset.digest != digest) return "mismatch"
        }
        if (asset.phase == Phase.PUBLISHED) return "published"
        val published = File(directory, "$token.png")
        if (!asset.file.renameTo(published)) return "unavailable"
        asset.file = published
        asset.phase = Phase.PUBLISHED
        if (!published.setLastModified(System.currentTimeMillis())) {
            remove(asset)
            return "unavailable"
        }
        val clip = ClipData("DroidAlly image", arrayOf(PNG), ClipData.Item("", null, null, uri(token)))
        clip.description.extras = PersistableBundle().apply { putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true) }
        val identity = Binder.clearCallingIdentity()
        try {
            context.getSystemService(ClipboardManager::class.java).setPrimaryClip(clip)
        } catch (_: RuntimeException) {
            remove(asset)
            return "unavailable"
        } finally {
            Binder.restoreCallingIdentity(identity)
        }
        latest = token
        expireAfter(asset, PUBLISHED_MS)
        return "published"
    }

    @Synchronized fun discard(token: String): String {
        pruneExpired()
        val asset = assets[token] ?: return "discarded"
        if (asset.phase == Phase.PUBLISHED || asset.phase == Phase.RESTORED) return "already_published"
        remove(asset)
        return "discarded"
    }

    private fun published(token: String): File {
        pruneExpired()
        val asset = assets[token] ?: throw FileNotFoundException("Clipboard image expired")
        if (asset.phase != Phase.PUBLISHED && asset.phase != Phase.RESTORED) throw FileNotFoundException("Clipboard image unavailable")
        if (!asset.file.isFile) throw FileNotFoundException("Clipboard image unavailable")
        return asset.file
    }

    @Synchronized fun open(token: String): ParcelFileDescriptor = ParcelFileDescriptor.open(published(token), ParcelFileDescriptor.MODE_READ_ONLY)
    @Synchronized fun size(token: String): Long = published(token).length()

    private fun uri(token: String): Uri = Uri.Builder().scheme("content").authority("${context.packageName}.clipboard-image").appendPath(token).build()

    private fun expireAfter(asset: Asset, delay: Long) {
        asset.deadline?.cancel(false)
        val deadline = SystemClock.elapsedRealtime() + delay
        asset.expiresAt = deadline
        asset.deadline = expiry.schedule({ synchronized(this) {
            if (assets[asset.token] === asset && asset.expiresAt == deadline && SystemClock.elapsedRealtime() >= deadline) {
                remove(asset)
            }
        } }, delay, TimeUnit.MILLISECONDS)
    }

    private fun pruneExpired() {
        val now = SystemClock.elapsedRealtime()
        assets.values.filter { it.expiresAt <= now }.forEach(::remove)
    }

    private fun remove(asset: Asset) {
        asset.deadline?.cancel(false)
        runCatching { asset.reader?.close() }
        asset.file.delete()
        assets.remove(asset.token)
        if (latest == asset.token) latest = null
    }

    companion object {
        const val MAX_BYTES = 12L * 1024 * 1024
        private const val CAPACITY = 4
        private const val STAGED_MS = 90_000L
        private const val PUBLISHED_MS = 10 * 60_000L
        @Volatile private var instance: ClipboardImages? = null
        fun get(context: Context): ClipboardImages = instance ?: synchronized(this) {
            instance ?: ClipboardImages(context.applicationContext).also { instance = it }
        }
    }
}
