package com.sloopworks.droidally

import android.app.NotificationManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import android.os.PowerManager
import android.provider.Settings
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.LinkedHashMap

internal const val MAX_EVENT_WAIT_MS = 25_000L

class BridgeStore private constructor(val context: Context) {
    private val tlsContext = BridgeTlsIdentity.configure(context.applicationContext)
    private val prefs = context.getSharedPreferences("bridge", Context.MODE_PRIVATE)
    private val credentials = SecurePreferences(context)
    private val phoneJournal = SecureJournal(context, "phone-commands", 262144)
    private val outcomes = LinkedHashMap<String, JSONObject>()
    private val peerStates = java.util.concurrent.ConcurrentHashMap<String, JSONObject>()
    private var phoneJournalHealthy = true
    private val receivedJournal = SecureJournal(context, "received-text", 524288)
    private val received = LinkedHashMap<String, JSONObject>()
    private var receivedHealthy = true
    private val eventLock = java.lang.Object()
    private val events = ArrayDeque<JSONObject>()
    private var sequence = 0L
    private val epoch = java.util.UUID.randomUUID().toString()
    private val startedUptime = android.os.SystemClock.elapsedRealtime()
    private val bootCount = runCatching { Settings.Global.getInt(context.contentResolver, Settings.Global.BOOT_COUNT, -1) }.getOrDefault(-1)
    private var pairingSecret: String? = null
    private var pairingDeadline = 0L
    private var pendingPair: JSONObject? = null
    private var pairWindowStart = 0L
    private var pairAttempts = 0
    private val receiptsFile = File(context.filesDir, "command-receipts.json")
    private data class CatalogView(
        val generation: String,
        val source: BridgePackageCatalog.Snapshot,
        val selection: Long,
        val excluded: Set<String>
    ) {
        fun json(entry: BridgePackageCatalog.Entry) = entry.json(entry.packageName !in excluded)
    }
    private val catalogViews = LinkedHashMap<String, ArrayDeque<CatalogView>>()
    private val commandReceipts = LinkedHashMap<String, String>()
    private var eventBytes = 0
    private var receiptsHealthy = true
    init {
        runCatching {
            receivedJournal.read()?.let { val array = JSONArray(it); require(array.length() <= 8); for (i in 0 until array.length()) { val item = array.getJSONObject(i); received[item.getString("event_id")] = item } }
        }.onFailure { receivedHealthy = false }
        runCatching {
            phoneJournal.read()?.let { encoded ->
                val stored = JSONArray(encoded); require(stored.length() <= 32)
                for (i in 0 until stored.length()) {
                    val value = stored.getJSONObject(i); val id = value.getString("request_id")
                    require(runCatching { java.util.UUID.fromString(id) }.isSuccess)
                    if (value.getString("status") in listOf("queued", "accepted", "admitted")) {
                        // A new process epoch invalidates old monotonic anchors. Accepted
                        // work may already have acted remotely; never silently replay it.
                        value.put("status", if (value.getString("status") in listOf("accepted", "admitted")) "unknown" else "expired")
                            .put("error_code", "clock_epoch_changed").put("locally_retired", true)
                    }
                    outcomes[id] = value
                }
                phoneJournal.write(JSONArray(outcomes.values.toList()).toString())
            }
        }.onFailure { phoneJournalHealthy = false }
        runCatching {
            if (!receiptsFile.exists()) return@runCatching
            require(receiptsFile.length() <= 262_144)
            val saved = JSONObject(receiptsFile.readText())
            require(saved.length() <= 512)
            saved.keys().asSequence().take(512).forEach { commandId -> commandReceipts[commandId] = saved.getString(commandId) }
        }.onFailure { receiptsHealthy = false }
    }


    private data class NotificationExposure(val packageName: String, val actionId: String, val recipients: MutableSet<String>, val delivered: MutableSet<String>)
    private val notificationExposure = LinkedHashMap<String, NotificationExposure>()

    val transfers by lazy { BridgeTransfers(context, this) }
    private val library by lazy { CompanionLibrary(context) }
    fun snippets() = library.snippets()
    fun libraryRevision() = library.revision()
    fun saveSnippet(text: String, sourceTrustId: String? = null) = library.saveSnippet(text, sourceTrustId)
    fun pinSnippet(id: String, pinned: Boolean) = library.pinSnippet(id, pinned)
    fun deleteSnippet(id: String) = library.deleteSnippet(id)
    fun presets() = library.presets()
    fun savePreset(name: String, packages: List<String>, trustId: String, audioRoute: String, profile: String, screenOff: Boolean): JSONObject {
        require(trusted().has(trustId)) { "Choose a trusted Mac" }
        return library.savePreset(name, packages, trustId, audioRoute, profile, screenOff)
    }
    fun deletePreset(id: String) = library.deletePreset(id)
    fun runPreset(id: String): JSONArray {
        val preset = library.preset(id)
        val trust = preset.getString("trust_id")
        require(running && peerStatus(trust).getBoolean("connected")) { "Connect the preset's trusted Mac first" }
        return JSONArray().put(phoneCommand("run_preset", preset, trust))
    }
    @Volatile var running = false
    @Volatile var lastError: String? = null
    val state: JSONObject get() = peerStatus()
    private val packageCatalog = BridgePackageCatalog(context) { revision ->
        event("catalog_changed", JSONObject().put("revision", revision))
    }
    val deviceId: String = prefs.getString("device_id", null) ?: java.util.UUID.randomUUID().toString().also { prefs.edit().putString("device_id", it).apply() }
    fun setting(name: String, default: Boolean = false) = prefs.getBoolean(name, default)
    @Synchronized fun setting(name: String, value: Boolean, unused: Unit = Unit) {
        prefs.edit().putBoolean(name, value).apply()
        if (name == "notifications_enabled") reconcileNotifications()
    }
    @Synchronized fun startPairing(): String {
        pendingPair = null; pairingSecret = ProtocolRules.token(); pairingDeadline = android.os.SystemClock.elapsedRealtime() + 120_000
        return pairingSecret!!
    }
    fun serverPin(): String = BridgeTlsIdentity.serverPin()
    @Synchronized fun pairingUri(): String {
        val secret = pairing() ?: throw IllegalStateException("Open a pairing window first")
        val expires = System.currentTimeMillis() / 1000 + ((pairingDeadline - android.os.SystemClock.elapsedRealtime()) / 1000)
        return "droidally://pair?secret=$secret&expires=$expires&device_id=$deviceId&server_pin=${serverPin()}"
    }
    @Synchronized fun pairing(): String? = pairingSecret?.takeIf { android.os.SystemClock.elapsedRealtime() < pairingDeadline }
    @Synchronized private fun issueCredential(secret: String, macId: String, name: String): JSONObject {
        require(ProtocolRules.identifier(macId) && name.length in 1..80) { "Invalid Mac identity" }
        val active = pairing() ?: throw SecurityException("Enable pairing on phone")
        if (!ProtocolRules.secureEqual(active, secret)) throw SecurityException("Pairing denied")
        val trusted = JSONObject(credentials.read())
        require(trusted.length() < 8) { "Trusted Mac capacity reached" }
        require(trusted.keys().asSequence().none { trusted.getJSONObject(it).optString("mac_id") == macId }) { "Mac identity already paired; forget before replacing" }
        val trustId = java.util.UUID.randomUUID().toString()
        val credential = ProtocolRules.token()
        trusted.put(trustId, JSONObject().put("name", name).put("mac_id", macId).put("credential", credential).put("notifications", false))
        credentials.write(trusted.toString())
        return JSONObject().put("credential", credential).put("trust_id", trustId).put("device_id", deviceId).put("protocol", 1).put("capabilities", hello().getJSONArray("capabilities"))
    }

    @Synchronized fun requestPair(request: JSONObject): JSONObject {
        val now = android.os.SystemClock.elapsedRealtime()
        if (now - pairWindowStart >= 60_000) { pairWindowStart = now; pairAttempts = 0 }
        require(pairAttempts++ < 5) { "Pairing rate limit" }
        val secret = request.getString("pairing_secret")
        if (pairing() == null || !ProtocolRules.secureEqual(pairing()!!, secret)) {
            if (pairAttempts >= 5) { pairingSecret = null; pendingPair = null }
            throw SecurityException("Pairing denied")
        }
        val macId = request.getString("mac_id"); val name = request.getString("mac_name")
        require(runCatching { java.util.UUID.fromString(macId) }.isSuccess && name.length in 1..80)
        val existing = pendingPair
        if (existing != null) {
            require(existing.getString("mac_id") == macId && existing.getString("request_id") == request.getString("request_id")) { "Pairing in progress" }
            return JSONObject().put("pairing_id", existing.getString("pairing_id")).put("status", "pending").put("expires_at", existing.getString("expires_at")).put("clock_epoch", epoch).put("expires_uptime_ms", pairingDeadline)
        }
        val id = java.util.UUID.randomUUID().toString()
        val expiry = java.time.Instant.now().plusMillis(pairingDeadline - now).toString()
        val comparison = ProtocolRules.hash((secret + ":" + macId).toByteArray()).take(8).uppercase()
        pendingPair = JSONObject().put("pairing_id", id).put("request_id", request.getString("request_id")).put("mac_id", macId).put("mac_name", name).put("expires_at", expiry).put("status", "pending").put("comparison_code", comparison)
        return JSONObject().put("pairing_id", id).put("status", "pending").put("expires_at", expiry).put("comparison_code", comparison).put("clock_epoch", epoch).put("expires_uptime_ms", pairingDeadline)
    }
    @Synchronized fun pendingPair(): JSONObject? = pendingPair?.takeIf { pairing() != null && it.optString("status") == "pending" }
    data class PairApproval(val pairingId: String, val trustId: String, val macName: String, val expiresAtMs: Long)
    @Synchronized fun approvePair(expectedPairingId: String): PairApproval {
        val pending = pendingPair ?: throw BridgeFailure(409, "pairing_unavailable")
        if (pending.getString("pairing_id") != expectedPairingId) throw BridgeFailure(409, "pairing_changed")
        val secret = pairing() ?: throw BridgeFailure(410, "pairing_expired")
        if (pending.getString("status") == "pending") {
            val credential = issueCredential(secret, pending.getString("mac_id"), pending.getString("mac_name"))
            pending.put("status", "approved").put("response", credential)
        }
        require(pending.getString("status") == "approved")
        return PairApproval(expectedPairingId, pending.getJSONObject("response").getString("trust_id"), pending.getString("mac_name"), pairingDeadline)
    }
    @Synchronized fun denyPair() { pendingPair = null; pairingSecret = null }
    @Synchronized fun pollPair(id: String, secret: String): JSONObject {
        val current = pairing() ?: throw SecurityException("Pairing expired")
        if (!ProtocolRules.secureEqual(current, secret)) throw SecurityException("Pairing denied")
        val pending = pendingPair ?: throw SecurityException("Pairing unavailable")
        require(pending.getString("pairing_id") == id)
        return (if (pending.getString("status") == "approved") JSONObject(pending.getJSONObject("response").toString()).put("status", "approved") else JSONObject().put("status", "pending"))
            .put("pairing_id", pending.getString("pairing_id")).put("clock_epoch", epoch).put("expires_uptime_ms", pairingDeadline)
    }
    @Synchronized fun trustPublic(requestingTrust: String? = null): JSONObject {
        val records = trusted()
        return JSONObject().put("items", JSONArray(records.keys().asSequence().filter { requestingTrust == null || it == requestingTrust }.map { JSONObject().put("trust_id", it).put("mac_name", records.getJSONObject(it).getString("name")) }.toList()))
    }
    @Synchronized fun authenticate(token: String): String? {
        if (token.length != 43) return null
        val trusted = JSONObject(credentials.read())
        return trusted.keys().asSequence().firstOrNull { ProtocolRules.secureEqual(trusted.getJSONObject(it).getString("credential"), token) }
    }
    fun trusted(): JSONObject = JSONObject(credentials.read())
    @Synchronized fun revoke(macId: String) {
        val value = trusted(); value.remove(macId); credentials.write(value.toString())
        peerStates.remove(macId); catalogViews.remove(macId)
        notificationExposure.values.forEach { it.recipients.remove(macId); it.delivered.remove(macId) }
        notificationExposure.filterValues { it.recipients.isEmpty() }.keys.toList().forEach { key -> notificationExposure.remove(key); BridgeNotifications.forgetAction(key) }
        received.entries.removeAll { it.value.getString("trust_id") == macId }; runCatching { receivedJournal.write(JSONArray(received.values.toList()).toString()) }
        outcomes.values.filter { it.getString("trust_id") == macId && it.getString("status") in listOf("queued", "accepted", "admitted") }.forEach {
            val admitted = it.getString("status") == "admitted"
            it.put("status", if (admitted) "unknown" else "rejected").put("error_code", if (admitted) "trust_revoked_after_admission" else "trust_revoked")
        }
        runCatching { savePhoneCommands(); transfers.revoke(macId) }.onFailure { lastError = "Revoked trust; staged cleanup requires retry." }
        synchronized(eventLock) { val retained = events.filter { it.optString("target_trust_id") != macId }; events.clear(); events.addAll(retained); eventBytes = events.sumOf { it.toString().toByteArray().size }; eventLock.notifyAll() }
    }

    fun hello(): JSONObject = JSONObject().put("protocol_min", 1).put("protocol_max", 1).put("device_id", deviceId)
        .put("device_name", "${android.os.Build.MANUFACTURER} ${android.os.Build.MODEL}")
        .put("capabilities", JSONArray(listOf("catalog", "icons", "events", "commands", "sessions", "share", "files", "clipboard", "notifications", "notification_replies", "profiles", "diagnostics", "delivery", "state_heartbeat", "clock_anchor_v1", "notification_scope_v2", "notification_policy_v1")))
        .put("server_time", java.time.Instant.now().epochSecond).put("server_uptime_ms", android.os.SystemClock.elapsedRealtime()).put("clock_epoch", epoch)
        .put("catalog_revision", packageCatalog.snapshot.revision).put("pairing_available", pairing() != null).put("permissions", JSONObject().put("notifications", setting("notifications_enabled").toString()).put("clipboard", setting("clipboard_enabled").toString()))
    fun event(kind: String, payload: JSONObject, recipient: String? = null): Long = appendEvent(kind, payload, recipient, false)
    private fun appendEvent(kind: String, payload: JSONObject, recipient: String?, notificationCleanup: Boolean): Long = synchronized(eventLock) {
        require(payload.toString().toByteArray().size <= 70_000)
        val seq = ++sequence
        val item = JSONObject().put("sequence", seq).put("event_id", java.util.UUID.randomUUID().toString()).put("kind", kind).put("payload", payload).put("created_at", java.time.Instant.now().toString()).put("target_trust_id", recipient ?: JSONObject.NULL)
        if (notificationCleanup) item.put("notification_cleanup", true)
        events.addLast(item); eventBytes += item.toString().toByteArray().size
        while (events.size > 512 || eventBytes > 1_048_576) eventBytes -= events.removeFirst().toString().toByteArray().size
        eventLock.notifyAll()
        seq
    }
    fun events(after: Long, limit: Int, waitMs: Long = 0, requestedEpoch: String? = null, trustId: String? = null): JSONObject {
        require(after >= 0 && limit in 1..64 && waitMs in 0..MAX_EVENT_WAIT_MS)
        // Never hold the Store monitor while waiting. Publication and bounded
        // page filtering consistently acquire Store before eventLock.
        synchronized(eventLock) {
            if (sequence == after && waitMs > 0 && (requestedEpoch == null || requestedEpoch == epoch)) eventLock.wait(waitMs)
        }
        return eventPage(after, limit, requestedEpoch, trustId)
    }
    @Synchronized private fun eventPage(after: Long, limit: Int, requestedEpoch: String?, trustId: String?): JSONObject = synchronized(eventLock) {
        val rewind = (requestedEpoch != null && requestedEpoch != epoch) || after > sequence
        val gap = rewind || (events.firstOrNull()?.let { after < it.getLong("sequence") - 1 } == true)
        val cursor = if (rewind) 0L else after
        val selected = JSONArray()
        var bytes = 0
        var next = cursor
        var truncated = false
        val notificationRecord by lazy(LazyThreadSafetyMode.NONE) { trustId?.let { trusted().optJSONObject(it) } }
        for (event in events) {
            val eventSequence = event.getLong("sequence")
            if (eventSequence <= cursor) continue
            // JSONObject.NULL.optString is the literal "null", not the fallback.
            // Only absent/JSON-null means broadcast; malformed/string targets do not.
            val rawTarget = event.opt("target_trust_id")
            if (rawTarget != null && rawTarget !== JSONObject.NULL && rawTarget !is String) { next = eventSequence; continue }
            val target = rawTarget as? String
            if (trustId != null && target != null && target != trustId) { next = eventSequence; continue }
            val kind = event.getString("kind")
            if (trustId != null && kind.startsWith("notification_")) {
                val cleanup = kind == "notification_removed" && target == trustId && event.optBoolean("notification_cleanup")
                val payload = event.getJSONObject("payload")
                val exposed = notificationExposure[payload.optString("notification_key")]
                val contentAllowed = target == trustId && kind == "notification_posted" && exposed?.recipients?.contains(trustId) == true &&
                    exposed.actionId == payload.optString("action_id") && allowsNotifications(notificationRecord, exposed.packageName)
                if (!cleanup && !contentAllowed) { next = eventSequence; continue }
            }
            val publicEvent = JSONObject(event.toString()).apply { remove("notification_cleanup") }
            val length = publicEvent.toString().toByteArray().size
            if (selected.length() >= limit || bytes + length > 240_000) {
                truncated = true
                break
            }
            if (trustId != null && kind == "notification_posted") notificationExposure[event.getJSONObject("payload").optString("notification_key")]?.delivered?.add(trustId)
            selected.put(publicEvent); bytes += length; next = eventSequence
        }
        // A fully scanned journal can skip trailing sequence numbers that were
        // pruned by trust revocation. A truncated page still has unread events.
        if (!truncated) next = sequence
        JSONObject().put("events", selected).put("epoch", epoch).put("next_sequence", next).put("reset_required", gap)
    }
    fun selectedTrust(): String? = prefs.getString("selected_trust", null)?.takeIf { trusted().has(it) } ?: trusted().keys().asSequence().singleOrNull()
    fun selectTrust(id: String) { require(trusted().has(id)); prefs.edit().putString("selected_trust", id).apply() }
    private fun allowsNotifications(record: JSONObject?, packageName: String? = null): Boolean {
        if (record == null || !setting("notifications_enabled") || !record.optBoolean("notifications", false)) return false
        val selected = record.optJSONArray("notification_packages") ?: return true
        return packageName == null || selected.length() == 0 || (0 until selected.length()).any { selected.getString(it) == packageName }
    }
    fun notificationsAllowed(id: String, packageName: String? = null): Boolean = allowsNotifications(trusted().optJSONObject(id), packageName)
    @Synchronized fun allowNotifications(id: String, allowed: Boolean) {
        val value = trusted(); value.getJSONObject(id).put("notifications", allowed); credentials.write(value.toString()); reconcileNotifications()
    }
    private data class NotificationPreference(val enabled: Boolean, val packages: List<String>) {
        // Package names cannot contain line breaks. Bind the comparison to this trust.
        fun revision(trustId: String) = ProtocolRules.hash(
            (listOf(trustId, enabled.toString()) + packages).joinToString("\n").toByteArray(Charsets.UTF_8)
        )
    }
    private fun notificationPackages(value: JSONArray): List<String> {
        require(value.length() <= 256)
        return (0 until value.length()).map { index ->
            val name = value.get(index)
            require(name is String && ProtocolRules.packageName(name))
            name
        }.distinct().sorted()
    }
    private fun notificationPreference(record: JSONObject): NotificationPreference {
        val enabled = record.opt("notifications") ?: false
        val packages = record.opt("notification_packages") ?: JSONArray()
        if (enabled !is Boolean || packages !is JSONArray) throw BridgeFailure(503, "notification_policy_unavailable")
        val saved = runCatching { notificationPackages(packages) }
            .getOrElse { throw BridgeFailure(503, "notification_policy_unavailable") }
        return NotificationPreference(enabled, saved)
    }
    @Synchronized fun notificationPolicy(trustId: String): JSONObject {
        val record = trusted().optJSONObject(trustId) ?: throw SecurityException("Trust revoked")
        return notificationPolicy(trustId, notificationPreference(record))
    }
    private fun notificationPolicy(trustId: String, preference: NotificationPreference): JSONObject {
        val listener = ComponentName(context, BridgeNotifications::class.java)
        val access = context.getSystemService(NotificationManager::class.java).isNotificationListenerAccessGranted(listener)
        return JSONObject().put("device_id", deviceId).put("trust_id", trustId)
            .put("enabled", preference.enabled).put("packages", JSONArray(preference.packages))
            .put("revision", preference.revision(trustId))
            .put("phone_sharing_enabled", setting("notifications_enabled"))
            .put("android_access_granted", access)
    }
    private fun removeExposure(key: String, exposure: NotificationExposure, recipients: Set<String>, liveTrusts: Set<String>) {
        for (trust in recipients) {
            if (trust in exposure.delivered && trust in liveTrusts) appendEvent("notification_removed", JSONObject().put("notification_key", key), trust, true)
            exposure.recipients.remove(trust); exposure.delivered.remove(trust)
        }
    }
    @Synchronized internal fun publishNotification(key: String, packageName: String, prepare: () -> JSONObject): Boolean {
        require(key.matches(Regex("[a-f0-9]{64}")))
        require(ProtocolRules.packageName(packageName))
        val previous = notificationExposure[key]
        if (!setting("notifications_enabled") && previous == null) return false
        val records = trusted(); val liveTrusts = records.keys().asSequence().toSet()
        val recipients = liveTrusts.filter { allowsNotifications(records.optJSONObject(it), packageName) }.toSet()
        if (previous != null) removeExposure(key, previous, previous.recipients.toSet() - recipients, liveTrusts)
        if (recipients.isEmpty()) { notificationExposure.remove(key); BridgeNotifications.forgetAction(key); return false }
        // Keep audience, action generation and content admission under the Store monitor.
        val payload = prepare()
        require(payload.getString("notification_key") == key && payload.getString("package_name") == packageName)
        val actionId = payload.getString("action_id"); require(ProtocolRules.identifier(actionId))
        if (previous == null && notificationExposure.size >= BridgeNotifications.MAX_EXPOSURES) {
            val oldest = notificationExposure.entries.first()
            removeExposure(oldest.key, oldest.value, oldest.value.recipients.toSet(), liveTrusts); notificationExposure.remove(oldest.key); BridgeNotifications.forgetAction(oldest.key)
        }
        notificationExposure[key] = NotificationExposure(packageName, actionId, recipients.toMutableSet(), previous?.delivered?.intersect(recipients)?.toMutableSet() ?: mutableSetOf())
        recipients.forEach { event("notification_posted", payload, it) }
        return true
    }
    @Synchronized fun removeNotification(key: String) {
        val previous = notificationExposure.remove(key) ?: return
        removeExposure(key, previous, previous.recipients.toSet(), trusted().keys().asSequence().toSet())
        BridgeNotifications.forgetAction(key)
    }
    @Synchronized fun clearNotificationExposure() {
        if (notificationExposure.isEmpty()) return
        val previous = notificationExposure.toMap(); notificationExposure.clear()
        val liveTrusts = trusted().keys().asSequence().toSet()
        previous.forEach { (key, value) -> removeExposure(key, value, value.recipients.toSet(), liveTrusts); BridgeNotifications.forgetAction(key) }
    }
    @Synchronized private fun reconcileNotifications() {
        if (notificationExposure.isEmpty()) return
        val records = trusted(); val liveTrusts = records.keys().asSequence().toSet()
        for ((key, exposure) in notificationExposure.toMap()) {
            val removed = exposure.recipients.filter { !allowsNotifications(records.optJSONObject(it), exposure.packageName) }.toSet()
            removeExposure(key, exposure, removed, liveTrusts)
            if (exposure.recipients.isEmpty()) { notificationExposure.remove(key); BridgeNotifications.forgetAction(key) }
        }
    }
    // null permits any eligible package. An empty set skips the Android snapshot.
    // Each publication still verifies current trust and policy before reading content.
    @Synchronized internal fun notificationReplayPackages(): Set<String>? {
        if (!setting("notifications_enabled")) return emptySet()
        val records = trusted()
        val packages = mutableSetOf<String>()
        for (id in records.keys()) {
            val record = records.optJSONObject(id) ?: continue
            if (!allowsNotifications(record)) continue
            val selected = record.optJSONArray("notification_packages") ?: return null
            if (selected.length() == 0) return null
            for (index in 0 until selected.length()) packages.add(selected.getString(index))
        }
        return packages
    }
    private fun notificationActionAllowed(trust: String, key: String, actionId: String): Boolean {
        val exposure = notificationExposure[key] ?: return false
        return trust in exposure.recipients && exposure.actionId == actionId && notificationsAllowed(trust, exposure.packageName)
    }
    fun requestCatalogRefresh(packageName: String? = null) = packageCatalog.requestRefresh(packageName)
    fun refreshCatalog() = packageCatalog.refresh()
    private fun repairExportIntents(trustId: String) {
        var current = prefs.getLong("selection_revision_$trustId", 0)
        val excluded = (prefs.getStringSet("excluded_$trustId", emptySet()) ?: emptySet()).toMutableSet()
        var changed = false
        for (outcome in outcomes.values.filter { it.getString("trust_id") == trustId && it.getString("kind") == "set_export" }) {
            val payload = outcome.getJSONObject("command").getJSONObject("payload")
            val revision = payload.optLong("selection_revision", 0)
            if (revision > current) { val pkg = payload.getString("package_name"); if (payload.getBoolean("selected")) excluded.remove(pkg) else excluded.add(pkg); current = revision; changed = true }
        }
        if (changed) check(prefs.edit().putStringSet("excluded_$trustId", excluded).putLong("selection_revision_$trustId", current).commit())
    }
    @Synchronized private fun catalogView(trustId: String?): CatalogView {
        if (trustId != null) repairExportIntents(trustId)
        val key = trustId ?: "unpaired"
        val selection = if (trustId == null) 0 else prefs.getLong("selection_revision_$trustId", 0)
        val history = catalogViews.getOrPut(key) { ArrayDeque() }
        val source = packageCatalog.snapshot
        history.lastOrNull()?.takeIf { it.source === source && it.selection == selection }?.let { return it }
        val excluded = if (trustId == null) emptySet() else prefs.getStringSet("excluded_$trustId", emptySet())?.toSet().orEmpty()
        val generation = ProtocolRules.hash((source.revision + ":" + key + ":" + selection).toByteArray())
        val view = CatalogView(generation, source, selection, excluded); history.addLast(view)
        while (history.size > 2) history.removeFirst()
        while (catalogViews.size > 9) catalogViews.remove(catalogViews.keys.first())
        return view
    }
    fun catalog(cursor: String, limit: Int, trustId: String? = selectedTrust()): JSONObject {
        val snapshot = catalogView(trustId); val parts = cursor.split(':')
        if (cursor.isNotEmpty() && (parts.size != 2 || parts[0] != snapshot.generation)) throw BridgeFailure(409, "stale_cursor")
        val offset = if (cursor.isEmpty()) 0 else parts[1].toInt()
        val entries = snapshot.source.entries
        require(offset >= 0 && offset <= entries.size && limit in 1..64)
        val values = JSONArray()
        for (i in offset until minOf(offset + limit, entries.size)) values.put(snapshot.json(entries[i]))
        return JSONObject().put("generation", snapshot.generation).put("items", values).put("next_cursor", if (offset + limit < entries.size) "${snapshot.generation}:${offset + limit}" else JSONObject.NULL)
    }
    fun catalogChanges(after: String, trustId: String? = selectedTrust()): JSONObject {
        val (currentView, oldView) = synchronized(this) {
            catalogView(trustId) to catalogViews[trustId ?: "unpaired"]?.firstOrNull { it.generation == after }
        }
        if (after == currentView.generation) return JSONObject().put("generation", currentView.generation).put("items", JSONArray()).put("deleted", JSONArray())
        oldView ?: throw BridgeFailure(409, "stale_cursor")
        val old = oldView.source.byPackage
        val current = currentView.source.byPackage
        val deleted = old.keys - current.keys
        if (deleted.size > 64) throw BridgeFailure(409, "stale_cursor")
        val changed = JSONArray()
        for ((pkg, entry) in current) {
            val before = old[pkg]
            if (before == entry && (pkg in oldView.excluded) == (pkg in currentView.excluded)) continue
            // Activity names outside the bounded wire representation still define
            // local icon lookup, but don't cause a redundant network delta.
            val row = currentView.json(entry)
            if (before == null || row.toString() != oldView.json(before).toString()) {
                if (changed.length() + deleted.size >= 64) throw BridgeFailure(409, "stale_cursor")
                changed.put(row)
            }
        }
        return JSONObject().put("generation", currentView.generation).put("items", changed).put("deleted", JSONArray(deleted.toList()))
    }
    private fun savePhoneCommands() { phoneJournal.write(JSONArray(outcomes.values.toList()).toString()) }
    @Synchronized fun phoneCommand(kind: String, payload: JSONObject, recipientTrustId: String? = null): String {
        if (!phoneJournalHealthy) throw BridgeFailure(503, "phone_command_journal_unavailable")
        val trust = recipientTrustId ?: selectedTrust() ?: throw IllegalArgumentException("Choose a trusted Mac first")
        require(trusted().has(trust))
        require(kind in listOf("open_app", "stop_session", "set_audio_route", "set_profile", "clipboard_text", "share_text", "share_url", "set_screen_power", "set_export", "retry_audio", "run_preset"))
        require(payload.toString().toByteArray().size <= 65536)
        if (kind in listOf("clipboard_text", "share_text", "share_url")) {
            require(setting("clipboard_enabled")) { "Explicit text sharing is disabled" }
            val action = payload.optString("action", "send")
            require(action in listOf("send", "copy", "open") && (action != "open" || kind == "share_url"))
        }
        when (kind) {
            "open_app" -> require(ProtocolRules.packageName(payload.getString("package_name")))
            "stop_session" -> require(runCatching { java.util.UUID.fromString(payload.getString("session_id")) }.isSuccess)
            "set_audio_route" -> require(payload.getString("route") in listOf("mac", "phone", "mac_and_phone"))
            "set_profile" -> require(payload.getString("profile") in listOf("balanced", "responsive", "battery"))
            "set_screen_power" -> require(payload.get("off") is Boolean)
            "set_export" -> { require(ProtocolRules.packageName(payload.getString("package_name"))); require(payload.get("selected") is Boolean) }
            "clipboard_text", "share_text" -> require(payload.getString("text").toByteArray().size <= 65536)
            "share_url" -> { val url = payload.optString("url", payload.optString("text")); require(url.length <= 8192 && android.net.Uri.parse(url).scheme in listOf("http", "https")) }
            "run_preset" -> {
                require(payload.getString("trust_id") == trust)
                val packages = payload.getJSONArray("packages")
                require(packages.length() in 1..8)
                val names = (0 until packages.length()).map { packages.getString(it) }
                require(names.distinct().size == names.size && names.all(ProtocolRules::packageName))
                require(payload.getString("audio_route") in listOf("mac", "phone", "mac_and_phone"))
                require(payload.getString("profile") in listOf("balanced", "responsive", "battery") && payload.get("screen_off") is Boolean)
            }
        }
        repairExportIntents(trust)
        expireOutcomes()
        if (outcomes.size >= 32) {
            val removable = outcomes.entries.firstOrNull { it.value.getString("status") !in listOf("queued", "accepted", "admitted") }?.key
                ?: throw BridgeFailure(429, "phone_command_capacity")
            outcomes.remove(removable)
        }
        val id = java.util.UUID.randomUUID().toString(); val now = java.time.Instant.now()
        val issued = android.os.SystemClock.elapsedRealtime()
        val wirePayload = JSONObject(payload.toString())
        if (kind == "share_url" && !wirePayload.has("text")) wirePayload.put("text", wirePayload.getString("url"))
        val command = JSONObject().put("request_id", id).put("kind", kind).put("payload", wirePayload).put("expires_at", now.plusSeconds(30).toString())
            .put("clock_epoch", epoch).put("issued_uptime_ms", issued).put("expires_uptime_ms", issued + 30_000)
        val value = JSONObject().put("request_id", id).put("kind", kind).put("trust_id", trust).put("status", "queued")
            .put("created_at", now.toString()).put("expires_at", now.plusSeconds(30).toString()).put("command", command)
            .put("timing", JSONObject().put("queued_uptime_ms", issued))
        outcomes[id] = value
        try { savePhoneCommands() } catch (failure: Exception) { outcomes.remove(id); throw BridgeFailure(429, "phone_command_byte_capacity") }
        event("command", command, trust)
        CompanionDiagnostics.record(diagnosticOperation(kind), "requested", 0)
        return id
    }
    private fun diagnosticOperation(kind: String) = when (kind) {
        "open_app" -> "launch"; "stop_session" -> "stop"; "set_audio_route", "retry_audio" -> "audio"
        "set_screen_power" -> "screen"; "clipboard_text" -> "clipboard"; "share_text", "share_url" -> "share"
        "run_preset" -> "preset"; else -> "connection"
    }
    private fun expireOutcomes() {
        val now = android.os.SystemClock.elapsedRealtime()
        val previous = linkedMapOf<String, JSONObject>()
        for ((id, value) in outcomes) {
            val status = value.getString("status")
            val command = value.getJSONObject("command")
            val unadmittedExpired = status in listOf("queued", "accepted") &&
                (command.optString("clock_epoch") != epoch || command.optLong("expires_uptime_ms", -1) <= now)
            val admittedLost = status == "admitted" && (value.optString("admission_epoch") != epoch ||
                value.optLong("admitted_uptime_ms", -1).let { it < 0 || now < it || now - it >= 120_000 })
            if (!unadmittedExpired && !admittedLost) continue
            previous[id] = JSONObject(value.toString())
            value.put("status", if (admittedLost) "unknown" else "expired").put("locally_retired", true)
                .put("error_code", if (admittedLost) "admission_outcome_unknown" else "phone_command_expired")
        }
        if (previous.isNotEmpty()) {
            try { savePhoneCommands() }
            catch (failure: Exception) {
                previous.forEach { (id, value) -> outcomes[id] = value }
                throw BridgeFailure(503, "receipt_persistence_failed")
            }
        }
    }
    private fun monotonicInteger(request: JSONObject, key: String): Long {
        val value = request.get(key)
        require(value is Int || value is Long) { "Clock timestamps must be integers" }
        return (value as Number).toLong().also { require(it >= 0) }
    }
    private fun validateCommandClock(request: JSONObject) {
        if (request.optString("clock_epoch") != epoch) throw BridgeFailure(409, "clock_epoch_mismatch")
        val issued = monotonicInteger(request, "issued_uptime_ms")
        val expires = monotonicInteger(request, "expires_uptime_ms")
        val now = android.os.SystemClock.elapsedRealtime()
        require(issued <= now && expires > issued && expires - issued <= 30_000)
        if (expires <= now || expires - now > 30_000) throw BridgeFailure(409, "command_expired")
    }
    private fun receiptIsStale(receipt: JSONObject, now: Long): Boolean {
        val created = receipt.optLong("created_uptime_ms", -1)
        val boot = receipt.optInt("boot_count", -1)
        val day = 86_400_000L
        if (bootCount >= 0 && boot == bootCount && created >= 0) return now >= created && now - created >= day
        if (bootCount >= 0 && boot >= 0 && bootCount > boot) return now >= day
        // Legacy/unknown boot metadata cannot be aged from a mutable wall clock.
        return now >= startedUptime && now - startedUptime >= day
    }
    @Synchronized fun commandOutcomes(): JSONArray {
        expireOutcomes()
        return JSONArray(outcomes.values.map { value -> JSONObject(value.toString()).apply { remove("command"); remove("receipt_hash") } })
    }
    @Synchronized fun commandReceipt(id: String, request: JSONObject, trustId: String): JSONObject {
        if (!trusted().has(trustId)) throw SecurityException("Trust revoked")
        val original = outcomes[id] ?: throw BridgeFailure(409, "unknown_phone_command")
        if (original.getString("trust_id") != trustId) throw SecurityException("Wrong command recipient")
        expireOutcomes()
        val value = outcomes[id] ?: throw BridgeFailure(409, "unknown_phone_command")
        if (value.getString("status") == "expired") throw BridgeFailure(409, "phone_command_expired")
        if (value.optBoolean("locally_retired")) throw BridgeFailure(409, "command_outcome_retired")
        require(request.getString("request_id") == id)
        require(request.getString("status") in listOf("accepted", "admitted", "applied", "rejected", "unknown"))
        val hash = ProtocolRules.hash(canonical(request).toByteArray())
        if (value.has("receipt_hash") && value.getString("status") !in listOf("accepted", "admitted")) {
            if (value.getString("receipt_hash") != hash) throw BridgeFailure(409, "receipt_conflict")
            return JSONObject().put("accepted", true).put("command_id", id).put("status", value.getString("status"))
        }
        val status = request.getString("status")
        val current = value.getString("status")
        if (current == "admitted" && status == "accepted") throw BridgeFailure(409, "receipt_regression")
        if (status == current && value.has("receipt_hash") && value.getString("receipt_hash") != hash) throw BridgeFailure(409, "receipt_conflict")
        val previous = JSONObject(value.toString())
        val timing = JSONObject(value.optJSONObject("timing")?.toString() ?: "{}")
        val elapsed = android.os.SystemClock.elapsedRealtime() - value.getJSONObject("command").getLong("issued_uptime_ms")
        if (value.getJSONObject("command").optString("clock_epoch") == epoch && elapsed >= 0) {
            if (status in listOf("accepted", "admitted") && !timing.has("acknowledged_ms")) timing.put("acknowledged_ms", elapsed)
            if (status in listOf("applied", "rejected", "unknown") && !timing.has("completed_ms")) timing.put("completed_ms", elapsed)
        }
        val summary = JSONObject()
        val result = request.optJSONObject("result") ?: JSONObject()
        for (key in listOf("intent_committed", "materialization_pending", "wrapper_created", "retryable", "output_confirmed")) {
            if (result.has(key)) { require(result.get(key) is Boolean); summary.put(key, result.getBoolean(key)) }
        }
        if (result.has("phase")) { val phase = result.get("phase"); require(phase is String && phase.length <= 80); summary.put("phase", phase) }
        if (result.has("completed_steps")) { val steps = result.getInt("completed_steps"); require(steps in 0..11); summary.put("completed_steps", steps) }
        for (key in listOf("failed_step", "message")) if (result.has(key)) {
            val text = result.get(key); require(text is String && text.length <= 350); summary.put(key, text)
        }
        value.put("timing", timing)
        if (status == "admitted" && current != "admitted") {
            value.put("admission_epoch", epoch).put("admitted_uptime_ms", android.os.SystemClock.elapsedRealtime())
        }
        value.put("receipt_hash", hash).put("status", status).put("result", summary)
            .put("error_code", request.optString("error_code", result.optString("code", "")).take(80))
        try { savePhoneCommands() } catch (failure: Exception) { outcomes[id] = previous; throw BridgeFailure(503, "receipt_persistence_failed") }
        CompanionDiagnostics.record(diagnosticOperation(value.getString("kind")), when {
            result.optString("phase") == "preset_partial" -> "failed"
            status == "rejected" -> "failed"
            status == "admitted" -> "accepted"
            else -> status
        }, elapsed.coerceIn(0, 300000))
        // Receipt publication follows durable original outcome.
        return JSONObject().put("accepted", true).put("command_id", id).put("status", status)
    }
    @Synchronized fun retrySpotlight(requestId: String, expectedTrustId: String): String {
        val outcome = outcomes[requestId] ?: throw BridgeFailure(409, "unknown_phone_command")
        require(outcome.getString("trust_id") == expectedTrustId && trusted().has(expectedTrustId))
        require(outcome.getString("kind") == "set_export" && outcome.getString("status") == "applied")
        val result = outcome.optJSONObject("result") ?: throw BridgeFailure(409, "not_retryable")
        require(result.optBoolean("materialization_pending") && result.optBoolean("retryable"))
        val payload = outcome.getJSONObject("command").getJSONObject("payload")
        // Explicitly admitted successor UUID/revision; never rewrite/replay the old receipt.
        return chooseExport(payload.getString("package_name"), payload.getBoolean("selected"), expectedTrustId)
    }
    @Synchronized fun updatePeerState(trustId: String, request: JSONObject): JSONObject {
        // Serialize with revoke(): an earlier HTTP authentication must not
        // publish a new dashboard snapshot after its trust was removed.
        if (!trusted().has(trustId)) throw SecurityException("Trust revoked")
        if (request.has("unchanged")) {
            require(request.get("unchanged") is Boolean && request.getBoolean("unchanged"))
            require(request.keys().asSequence().all { it in setOf("request_id", "protocol", "unchanged") })
            val previous = peerStates[trustId] ?: throw BridgeFailure(409, "snapshot_required")
            val refreshed = JSONObject(previous.toString()).put("last_seen_elapsed", android.os.SystemClock.elapsedRealtime()).put("last_seen_at", java.time.Instant.now().toString())
            peerStates[trustId] = refreshed
            return JSONObject().put("accepted", true).put("unchanged", true)
        }
        val sessions = request.optJSONArray("sessions") ?: JSONArray(); require(sessions.length() <= 32)
        for (i in 0 until sessions.length()) {
            val session = sessions.getJSONObject(i)
            require(runCatching { java.util.UUID.fromString(session.getString("session_id")) }.isSuccess)
            require(ProtocolRules.packageName(session.getString("package_name")))
        }
        val value = JSONObject(request.toString()).put("last_seen_elapsed", android.os.SystemClock.elapsedRealtime()).put("last_seen_at", java.time.Instant.now().toString())
        peerStates[trustId] = value
        return JSONObject().put("accepted", true)
    }
    fun peerStatus(trust: String? = selectedTrust()): JSONObject {
        val record = trust?.let { trusted().optJSONObject(it) }
        val snapshot = trust?.let { peerStates[it] }
        val fresh = snapshot != null && android.os.SystemClock.elapsedRealtime() - snapshot.getLong("last_seen_elapsed") in 0..15000
        val result = JSONObject().put("trust_id", trust ?: JSONObject.NULL).put("mac_name", record?.optString("name") ?: JSONObject.NULL)
            .put("connected", running && fresh && snapshot?.optString("connection_state", "connected") == "connected")
            .put("sessions", if (fresh) snapshot?.optJSONArray("sessions") ?: JSONArray() else JSONArray())
        if (snapshot != null) { result.put("last_seen_at", snapshot.getString("last_seen_at")); listOf("audio_route", "audio_status", "profile").forEach { key -> if (snapshot.has(key)) result.put(key, snapshot.get(key)) } }
        return result
    }
    fun catalogLocal(): JSONArray = catalogView(selectedTrust()).let { JSONArray(it.source.entries.map(it::json)) }
    fun catalogLocal(since: String): Pair<String, JSONArray?> {
        val view = catalogView(selectedTrust())
        return view.generation to if (view.generation == since) null else JSONArray(view.source.entries.map(view::json))
    }
    @Synchronized fun chooseExport(pkg: String, enabled: Boolean, trustId: String = selectedTrust() ?: throw IllegalArgumentException("Choose a trusted Mac")): String {
        require(ProtocolRules.packageName(pkg) && trusted().has(trustId))
        val revision = prefs.getLong("selection_revision_$trustId", 0) + 1
        val payload = JSONObject().put("package_name", pkg).put("selected", enabled).put("selection_revision", revision)
        val request = phoneCommand("set_export", payload, trustId)
        applyExportLocal(pkg, enabled, trustId, request, revision)
        return request
    }
    private fun applyExportLocal(pkg: String, enabled: Boolean, trustId: String, requestId: String, requestedRevision: Long? = null): JSONObject {
        val current = prefs.getLong("selection_revision_$trustId", 0)
        val revision = requestedRevision ?: (current + 1)
        if (revision < current) throw BridgeFailure(409, "stale_selection")
        val excluded = (prefs.getStringSet("excluded_$trustId", emptySet()) ?: emptySet()).toMutableSet()
        if (enabled) excluded.remove(pkg) else excluded.add(pkg)
        check(prefs.edit().putStringSet("excluded_$trustId", excluded).putLong("selection_revision_$trustId", revision).commit())
        val result = JSONObject().put("package_name", pkg).put("selected", enabled).put("generation", catalogView(trustId).generation).put("request_id", requestId).put("selection_revision", revision)
        event("catalog_preferences", result, trustId)
        return result
    }
    fun icon(hash: String): ByteArray? = packageCatalog.icon(hash)
    private fun expireReceived() {
        val now = java.time.Instant.now()
        received.entries.removeAll { (_, item) -> runCatching { java.time.Instant.parse(item.getString("created_at")).isBefore(now.minusSeconds(1800)) }.getOrDefault(true) }
    }
    @Synchronized private fun receiveText(trustId: String, text: String) {
        if (!receivedHealthy) throw BridgeFailure(503, "received_text_journal_unavailable")
        expireReceived()
        val id = java.util.UUID.randomUUID().toString()
        val item = JSONObject().put("event_id", id).put("trust_id", trustId).put("created_at", java.time.Instant.now().toString()).put("text", text)
        received[id] = item
        while (received.size > 8 || JSONArray(received.values.toList()).toString().toByteArray().size > 524288) received.remove(received.keys.first())
        receivedJournal.write(JSONArray(received.values.toList()).toString())
        event("clipboard_received", JSONObject().put("event_id", id), trustId)
    }
    @Synchronized fun receivedTexts(): JSONArray {
        expireReceived(); val trust = selectedTrust()
        return JSONArray(received.values.filter { it.getString("trust_id") == trust }.map { JSONObject(it.toString()) })
    }
    @Synchronized fun clearReceivedText(eventId: String) {
        require(runCatching { java.util.UUID.fromString(eventId) }.isSuccess)
        received.remove(eventId); receivedJournal.write(JSONArray(received.values.toList()).toString())
    }
    private fun canonical(value: Any?): String = when (value) {
        is JSONObject -> value.keys().asSequence().sorted().joinToString(prefix = "{", postfix = "}") { JSONObject.quote(it) + ":" + canonical(value.get(it)) }
        is JSONArray -> (0 until value.length()).joinToString(prefix = "[", postfix = "]") { canonical(value.get(it)) }
        is String -> JSONObject.quote(value)
        else -> value.toString()
    }
    private fun persistReceipts() {
        val saved = JSONObject(); commandReceipts.forEach { (key, value) -> saved.put(key, value) }
        val temporary = File(context.filesDir, "command-receipts.tmp")
        java.io.FileOutputStream(temporary).use { it.write(saved.toString().toByteArray()); it.fd.sync() }
        check(temporary.renameTo(receiptsFile))
    }
    @Synchronized fun command(request: JSONObject, trustId: String): JSONObject {
        if (!trusted().has(trustId)) throw SecurityException("Trust revoked")
        if (!receiptsHealthy) throw BridgeFailure(503, "receipt_store_unavailable")
        val id = request.getString("request_id"); require(runCatching { java.util.UUID.fromString(id) }.isSuccess)
        val kind = request.getString("kind"); val payload = request.optJSONObject("payload") ?: JSONObject()
        if (kind in listOf("notification_preferences", "notification_reply", "dismiss_notification")) {
            val expected = payload.opt("expected_trust_id")
            if (expected !is String || runCatching { java.util.UUID.fromString(expected).toString() != expected }.getOrDefault(true) || expected != trustId) throw BridgeFailure(409, "trust_changed")
        }
        val hash = ProtocolRules.hash((trustId + ":" + canonical(request)).toByteArray())
        commandReceipts[id]?.let {
            val receipt = JSONObject(it); if (receipt.getString("hash") != hash) throw BridgeFailure(409, "request_conflict")
            return JSONObject().put("accepted", true).put("request_id", id).put("status", receipt.optString("status", "unknown")).put("result", receipt.optJSONObject("result") ?: JSONObject())
        }
        validateCommandClock(request)
        val now = java.time.Instant.now()
        val nowUptime = android.os.SystemClock.elapsedRealtime()
        require(kind in listOf("clipboard_text", "share_text", "share_url", "notification_reply", "dismiss_notification", "set_profile", "set_export", "notification_preferences", "ping"))
        var notificationChange: NotificationPreference? = null
        when (kind) {
            "set_profile" -> require(payload.getString("profile") in listOf("balanced", "responsive", "battery"))
            "notification_reply" -> { val text = payload.get("text"); require(text is String && text.length <= 4096 && text.toByteArray(Charsets.UTF_8).size in 1..4096) }
            "set_export" -> { require(ProtocolRules.packageName(payload.getString("package_name"))); require(payload.get("selected") is Boolean) }
            "notification_preferences" -> {
                val enabled = payload.get("enabled")
                require(enabled is Boolean)
                notificationChange = NotificationPreference(enabled, notificationPackages(payload.getJSONArray("packages")))
                if (payload.has("expected_revision")) {
                    val expected = payload.get("expected_revision")
                    require(expected is String && expected.matches(Regex("[a-f0-9]{64}")))
                    val record = trusted().optJSONObject(trustId) ?: throw SecurityException("Trust revoked")
                    if (expected != notificationPreference(record).revision(trustId)) {
                        throw BridgeFailure(409, "notification_policy_changed")
                    }
                }
                if (enabled && !setting("notifications_enabled")) {
                    if (payload.has("expected_revision")) throw BridgeFailure(409, "notification_sharing_off")
                    throw IllegalArgumentException("Enable notification sharing on phone")
                }
            }
        }
        val stale = commandReceipts.filterValues { runCatching { receiptIsStale(JSONObject(it), nowUptime) }.getOrDefault(false) }.keys
        stale.forEach { commandReceipts.remove(it) }
        if (commandReceipts.size >= 512) throw BridgeFailure(429, "receipt_capacity")
        val receipt = JSONObject().put("hash", hash).put("status", "unknown").put("created_at", now.toString())
            .put("clock_epoch", epoch).put("created_uptime_ms", nowUptime).put("boot_count", bootCount)
        commandReceipts[id] = receipt.toString()
        persistReceipts() // Durable intent precedes effects; uncertain retries never replay an effect.
        var effectResult = JSONObject()
        when (kind) {
            "clipboard_text", "share_text", "share_url" -> {
                require(setting("clipboard_enabled")) { "Enable explicit sharing on phone" }
                val text = payload.optString("text", payload.optString("url")); require(text.toByteArray().size <= 65_536)
                if (kind == "share_url") require(android.net.Uri.parse(text).scheme in listOf("http", "https") && text.length <= 8192)
                receiveText(trustId, text)
            }
            "notification_reply" -> { require(notificationActionAllowed(trustId, payload.getString("notification_key"), payload.getString("action_id"))); BridgeNotifications.reply(context, payload.getString("notification_key"), payload.getString("action_id"), payload.getString("text")) }
            "dismiss_notification" -> { require(notificationActionAllowed(trustId, payload.getString("notification_key"), payload.getString("action_id"))); BridgeNotifications.dismiss(payload.getString("notification_key"), payload.getString("action_id")) }
            "set_profile" -> profile(payload.getString("profile"))
            "notification_preferences" -> {
                val change = checkNotNull(notificationChange)
                val value = trusted()
                value.getJSONObject(trustId).put("notifications", change.enabled)
                    .put("notification_packages", JSONArray(change.packages))
                credentials.write(value.toString())
                reconcileNotifications()
                if (payload.has("expected_revision")) effectResult.put("revision", change.revision(trustId))
            }
            "set_export" -> { effectResult = applyExportLocal(payload.getString("package_name"), payload.getBoolean("selected"), trustId, id) }
        }
        receipt.put("status", "applied").put("result", effectResult); commandReceipts[id] = receipt.toString(); persistReceipts()
        return JSONObject().put("accepted", true).put("request_id", id).put("status", "applied").put("result", effectResult)
    }
    fun status(): JSONObject {
        val battery = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = battery?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = battery?.getIntExtra(BatteryManager.EXTRA_SCALE, -1) ?: -1
        val power = context.getSystemService(PowerManager::class.java)
        return JSONObject().put("battery_percent", if (level >= 0 && scale > 0) level * 100 / scale else JSONObject.NULL)
            .put("charging", if (battery?.hasExtra(BatteryManager.EXTRA_PLUGGED) == true) battery.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) != 0 else JSONObject.NULL)
            .put("thermal_status", power.currentThermalStatus).put("power_save", power.isPowerSaveMode)
            .put("profile", prefs.getString("profile", "balanced")).put("sdk", android.os.Build.VERSION.SDK_INT)
            .put("observed_at", java.time.Instant.now().toString()).put("network_class", networkClass())
            .put("phone_command_journal", if (phoneJournalHealthy) "available" else "unavailable")
            .put("received_text_journal", if (receivedHealthy) "available" else "unavailable")
    }
    private fun networkClass(): Any = runCatching {
        val manager = context.getSystemService(android.net.ConnectivityManager::class.java)
        val capabilities = manager.getNetworkCapabilities(manager.activeNetwork) ?: return@runCatching "none"
        when {
            capabilities.hasTransport(android.net.NetworkCapabilities.TRANSPORT_VPN) -> "vpn"
            capabilities.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            capabilities.hasTransport(android.net.NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
            capabilities.hasTransport(android.net.NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
            else -> "other"
        }
    }.getOrDefault(JSONObject.NULL)
    fun profile(value: String) { require(value in listOf("balanced", "responsive", "battery")); prefs.edit().putString("profile", value).apply(); event("profile_changed", JSONObject().put("profile", value)) }
    companion object {
        @Volatile private var instance: BridgeStore? = null
        fun get(context: Context): BridgeStore = instance ?: synchronized(this) { instance ?: BridgeStore(context.applicationContext).also { instance = it } }
    }
}
