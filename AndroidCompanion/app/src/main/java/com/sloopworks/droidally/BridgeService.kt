package com.sloopworks.droidally

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.res.Configuration
import android.os.IBinder
import android.os.SystemClock
import android.service.quicksettings.TileService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.ReentrantLock

internal const val CONNECTION_NOTIFICATION_CHANNEL = "connection"

private class PreviousConnectionStopping : IllegalStateException()

internal fun connectionStartupMessage(failure: Throwable): String = when (failure) {
    is CompanionSocketBindException -> "DroidAlly couldn’t open its local connection port. If DroidBridge is still running on this phone, open it and tap Stop connection service. Then tap Start connection service in DroidAlly."
    is PreviousConnectionStopping -> "The previous connection service is still stopping. Wait a moment, then tap Start connection service to retry."
    else -> "Connection service could not start. Tap Start connection service to retry."
}

class BridgeService : Service() {
    private data class RunningConnection(val store: BridgeStore, val server: BridgeHttpServer)

    private val startedAtMs = SystemClock.elapsedRealtime()
    private val closing = java.util.concurrent.atomic.AtomicBoolean(false)
    private var connection: RunningConnection? = null
    private val work = Executors.newSingleThreadScheduledExecutor()
    @Volatile private var notificationFingerprint: String? = null
    private val changes = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (closing.get() || intent.action == Intent.ACTION_PACKAGE_REMOVED &&
                intent.getBooleanExtra(Intent.EXTRA_REPLACING, false)) return
            BridgeStore.get(context).requestCatalogRefresh(intent.data?.schemeSpecificPart)
        }
    }
    override fun onCreate() {
        super.onCreate()
        synchronized(ownerLock) { owner = this }
        try {
            getSystemService(NotificationManager::class.java).createNotificationChannel(NotificationChannel(CONNECTION_NOTIFICATION_CHANNEL, "Mac connection", NotificationManager.IMPORTANCE_LOW))
            // Foreground admission happens immediately; state remains Waiting until authenticated heartbeat.
            startForeground(1, notification("Starting", "Preparing local companion connection", 0, 0))
            registerReceiver(changes, IntentFilter().apply {
                addAction(Intent.ACTION_PACKAGE_ADDED); addAction(Intent.ACTION_PACKAGE_REMOVED); addAction(Intent.ACTION_PACKAGE_CHANGED); addDataScheme("package")
            })
        } catch (failure: Exception) {
            failStart(failure)
            return
        }
        work.execute(::startConnection)
        work.scheduleWithFixedDelay({ if (!closing.get()) runCatching { refreshPresentation() } }, 2, 2, TimeUnit.SECONDS)
    }
    private fun isCurrentOwner() = synchronized(ownerLock) { owner === this && !closing.get() }

    private fun startConnection() {
        var store: BridgeStore? = null
        try {
            // A stopped instance can still be inside TLS/bind. Keep its worker
            // responsible for closing an unpublished listener before a retry.
            if (!startupLock.tryLock(5, TimeUnit.SECONDS)) throw PreviousConnectionStopping()
            try {
                if (!isCurrentOwner()) return
                val state = BridgeStore.get(this)
                store = state
                if (!isCurrentOwner()) return
                val created = BridgeHttpServer(state)
                var adopted = false
                try {
                    if (!isCurrentOwner()) return
                    created.start()
                    adopted = synchronized(ownerLock) {
                        if (owner !== this || closing.get()) false
                        else {
                            connection = RunningConnection(state, created)
                            state.running = true
                            state.lastError = null
                            startupFailure = null
                            true
                        }
                    }
                } finally {
                    if (!adopted) runCatching { created.close() }
                }
                if (!adopted) return
            } finally {
                startupLock.unlock()
            }
            if (isCurrentOwner()) {
                store.requestCatalogRefresh()
                refreshPresentation()
            }
        } catch (failure: Exception) {
            failStart(failure, store)
        }
    }

    private fun failStart(failure: Throwable, store: BridgeStore? = null) {
        if (!isCurrentOwner()) return
        val message = connectionStartupMessage(failure)
        val state = store ?: runCatching { BridgeStore.get(this) }.getOrNull()
        synchronized(ownerLock) {
            if (owner !== this || closing.get()) return
            closing.set(true)
            startupFailure = ConnectionStartupFailure(startedAtMs, message)
            state?.running = false
            state?.lastError = message
        }
        mainExecutor.execute {
            if (synchronized(ownerLock) { owner === this }) stopSelf()
        }
    }
    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        if (!closing.get()) BridgeStore.get(this).requestCatalogRefresh()
    }
    private fun notification(title: String, detail: String, progress: Int, total: Int): Notification {
        val connection = QuickAccess.intent(this).setAction(QuickAccess.CONNECTION)
        return Notification.Builder(this, CONNECTION_NOTIFICATION_CHANNEL).setSmallIcon(R.drawable.ic_bridge_status)
            .setContentTitle("DroidAlly · $title").setContentText(detail).setStyle(Notification.BigTextStyle().bigText(detail))
            .setContentIntent(QuickAccess.pending(this, QuickAccess.mainIntent(this, "Home"), 300))
            .setVisibility(Notification.VISIBILITY_PRIVATE).setOnlyAlertOnce(true).setOngoing(true)
            .addAction(Notification.Action.Builder(null, "Quick actions", QuickAccess.pending(this, QuickAccess.intent(this), 301)).build())
            .addAction(Notification.Action.Builder(null, "Transfers", QuickAccess.pending(this, QuickAccess.mainIntent(this, "Sharing"), 302)).build())
            .addAction(Notification.Action.Builder(null, "Disconnect…", QuickAccess.pending(this, connection, 303)).build())
            .apply { if (total > 0) setProgress(total, progress, false) else if (total < 0) setProgress(0, 0, true) }.build()
    }
    private fun refreshPresentation() {
        if (!isCurrentOwner()) return
        val store = BridgeStore.get(this); val peer = store.peerStatus()
        val connected = peer.optBoolean("connected")
        val title = QuickAccessState.label(store.running, connected)
        val detail = QuickAccessState.detail(store.running, connected, peer.optString("mac_name", "Mac"), peer.optJSONArray("sessions")?.length() ?: 0)
        val transfers = store.transfers.listLocal()
        val active = (0 until transfers.length()).map { transfers.getJSONObject(it) }.filter { it.optString("status") in listOf("staging", "receiving", "ready", "sending", "transferring") }
        val totalBytes = active.sumOf { it.optLong("size").coerceAtLeast(0) }
        val acceptedBytes = active.sumOf { it.optLong("accepted_bytes").coerceAtLeast(0) }
        val progress = if (totalBytes > 0) ((acceptedBytes.toDouble() / totalBytes).coerceIn(0.0, 1.0) * 1000).toInt() else 0
        val preparing = active.any { it.optString("status") == "staging" }
        val text = if (active.isEmpty()) detail else if (preparing) "$detail · Preparing ${active.size} file(s)" else "$detail · ${active.size} transfer(s), ${acceptedBytes / 1024} / ${totalBytes / 1024} KiB"
        val fingerprint = "$title:$text:$progress"
        if (fingerprint == notificationFingerprint || !isCurrentOwner()) return
        val update = notification(title, text, progress, if (preparing) -1 else if (totalBytes > 0) 1000 else 0)
        // Android dispatches service creation and destruction on this same
        // thread, so an earlier instance cannot replace the successor's ID 1.
        mainExecutor.execute {
            if (!isCurrentOwner() || fingerprint == notificationFingerprint) return@execute
            runCatching {
                getSystemService(NotificationManager::class.java).notify(1, update)
                notificationFingerprint = fingerprint
                TileService.requestListeningState(this, ComponentName(this, ConnectionTileService::class.java))
                work.execute { if (isCurrentOwner()) runCatching { BridgeWidget.refresh(this) } }
            }
        }
    }
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int) = START_NOT_STICKY
    override fun onDestroy() {
        val retired = synchronized(ownerLock) {
            closing.set(true)
            val previous = connection
            connection = null
            if (owner === this) {
                owner = null
                previous?.store?.running = false
            }
            previous
        }
        runCatching { unregisterReceiver(changes) }
        // An adopted listener is closed before another main-thread lifecycle
        // callback can submit a new bind. Unpublished listeners stay on the worker.
        runCatching { retired?.server?.close() }
        work.shutdownNow()
        TileService.requestListeningState(this, ComponentName(this, ConnectionTileService::class.java))
        // Widget refresh does not restart the service or dispatch commands.
        Thread { BridgeWidget.refresh(applicationContext) }.start()
        super.onDestroy()
    }
    override fun onBind(intent: Intent?): IBinder? = null
    companion object {
        private val startupLock = ReentrantLock()
        private val ownerLock = Any()
        private var owner: BridgeService? = null
        @Volatile internal var startupFailure: ConnectionStartupFailure? = null
            private set
    }
}
