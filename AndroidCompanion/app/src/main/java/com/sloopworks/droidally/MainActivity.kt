package com.sloopworks.droidally

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.app.NotificationManager
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.text.Editable
import android.text.TextWatcher
import android.util.LruCache
import android.view.View
import android.view.ViewGroup
import android.widget.*
import com.google.android.material.button.MaterialButton
import com.google.android.material.card.MaterialCardView
import com.google.android.material.bottomnavigation.BottomNavigationView
import com.google.android.material.navigation.NavigationBarView
import org.json.JSONArray
import org.json.JSONObject
import java.util.WeakHashMap
import java.util.concurrent.Executors
import java.util.concurrent.Future

private const val DIAGNOSTICS_EXPORT_REQUEST = 203
private const val DIAGNOSTICS_EXPORT_STATE = "diagnostic_export"
private const val DIAGNOSTICS_MAX_BYTES = 65_536
private val APP_ICON_HASH = Regex("[a-f0-9]{64}")

private enum class ConnectionNotificationState(val description: String) {
    ALLOWED("Android allows the Mac connection notification."),
    APP_BLOCKED("DroidAlly notifications are off in Android. Follow connection status and actions in this app."),
    CHANNEL_BLOCKED("The Mac connection notification is off in Android. Follow connection status and actions in this app.")
}

/** Phone controls acknowledge local work immediately and reserve success for peer receipts. */
class MainActivity : Activity() {
    private val work = Executors.newSingleThreadExecutor()
    private val imageWork = Executors.newFixedThreadPool(2)
    private val fileWork = Executors.newSingleThreadExecutor()
    private val releaseWork = Executors.newSingleThreadExecutor()
    private var releaseRequest: ReleaseDelivery? = null
    private var releaseMetadata: ReleaseDelivery.Metadata? = null
    internal var activeDialog: AlertDialog? = null
        private set
    private var releaseLoading = false
    private var releaseMessage = "Refresh stable installer details or open Official Releases to find technical prereleases."
    private var releaseActionMessage = ""
    private val pendingRequests = mutableMapOf<String, String>()
    private val handler = Handler(Looper.getMainLooper())
    private lateinit var store: BridgeStore
    private lateinit var host: LinearLayout
    private lateinit var content: LinearLayout
    private lateinit var receiver: Button
    private lateinit var feedback: TextView
    private var scroll: ScrollView? = null
    private var tab = "Home"
    private var alive = true
    private var polling = false
    private var pairDialogId: String? = null
    private var pairingDialog: AlertDialog? = null
    private var homeServiceButton: MaterialButton? = null
    private var connectionNotification = ConnectionNotificationState.APP_BLOCKED
    private var tileStatus = ""
    private var tileStatusView: TextView? = null
    private var homeConnectionAction: HomeConnectionAction? = null
    private var homeConnectionObservation: HomeConnectionSnapshot? = null
    private var followsHomeConnection = true
    private var feedbackRevision = 0L
    private val homeConnectionTimeout = Runnable {
        if (!alive) return@Runnable
        val action = homeConnectionAction ?: return@Runnable
        settleHomeConnection(action, homeConnectionObservation, SystemClock.elapsedRealtime())?.let(::finishHomeConnectionAction)
    }
    private var presentation = ""
    private var peer = JSONObject()
    private var trusts = JSONObject()
    private var outcomes = JSONArray()
    private var transfers = JSONArray()
    private var catalog = listOf<JSONObject>()
    @Volatile private var catalogVersion = ""
    private var receivedTexts = JSONArray()
    private var health = JSONObject()
    private var selected: String? = null
    private var query = ""
    private var draft = ""
    private var savingTransfer: String? = null
    private var diagnosticExport: ByteArray? = null
    private var preparation: Future<*>? = null
    private var preparing = false
    private var adapter: AppsAdapter? = null
    private var outcomeList: LinearLayout? = null
    private var sharingFeed: LinearLayout? = null
    private var navigation: BottomNavigationView? = null
    private val navigationIds = linkedMapOf<String, Int>()
    private var navigationUpdating = false
    private var updateFallbackNavigation: () -> Unit = {}
    private var pendingShare: Intent? = null
    private var snippets = JSONArray()
    private var presets = JSONArray()
    private var libraryUnavailable = false
    private var libraryRevision = ""
    private val preferences by lazy { getSharedPreferences("companion-ui", MODE_PRIVATE) }
    private val cache = object : LruCache<String, Bitmap>(4 * 1024 * 1024) { override fun sizeOf(key: String, value: Bitmap) = value.byteCount }
    private val loadingIcons = mutableSetOf<String>()
    private val appIconTargets = WeakHashMap<ImageView, String>()
    private val refresh = object : Runnable { override fun run() { snapshot(); handler.postDelayed(this, 1000) } }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.statusBarColor = getColor(R.color.bridge_background)
        window.navigationBarColor = getColor(R.color.bridge_background)
        window.decorView.systemUiVisibility = if (resources.getBoolean(R.bool.bridge_light_bars)) View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR or View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR else 0
        store = BridgeStore.get(this); tab = savedInstanceState?.getString("tab") ?: intent.getStringExtra("tab").takeIf { it in listOf("Home", "Apps", "Sharing", "Settings") } ?: "Home"; query = savedInstanceState?.getString("query") ?: ""
        diagnosticExport = savedInstanceState?.getByteArray(DIAGNOSTICS_EXPORT_STATE)?.takeIf { it.size in 1..DIAGNOSTICS_MAX_BYTES }
        connectionNotification = connectionNotificationState()
        shell(); showTab()
        if (intent.action == Intent.ACTION_SEND || intent.action == Intent.ACTION_SEND_MULTIPLE) pendingShare = intent
    }
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent); setIntent(intent)
        intent.getStringExtra("tab")?.takeIf { it in listOf("Home", "Apps", "Sharing", "Settings") }?.let { page ->
            navigation?.let { nav -> nav.selectedItemId = navigationIds.getValue(page) } ?: run { tab = page; showTab() }
        }
        if (intent.action in listOf(Intent.ACTION_SEND, Intent.ACTION_SEND_MULTIPLE)) pendingShare = intent
        snapshot()
    }
    override fun onResume() {
        super.onResume()
        val refreshedNotification = connectionNotificationState()
        if (refreshedNotification != connectionNotification) {
            connectionNotification = refreshedNotification
            if (tab == "Home" || tab == "Settings") updateVisible()
        }
        store.requestCatalogRefresh()
        handler.post(refresh)
        presentation = ""
    }
    override fun onPause() { handler.removeCallbacks(refresh); super.onPause() }
    override fun onDestroy() { alive = false; handler.removeCallbacks(homeConnectionTimeout); pairingDialog?.dismiss(); activeDialog?.dismiss(); activeDialog = null; releaseRequest?.cancel(); releaseWork.shutdownNow(); preparation?.cancel(true); work.shutdownNow(); imageWork.shutdownNow(); fileWork.shutdownNow(); super.onDestroy() }
    override fun onSaveInstanceState(outState: Bundle) {
        outState.putString("tab", tab)
        outState.putString("query", query)
        diagnosticExport?.let { outState.putByteArray(DIAGNOSTICS_EXPORT_STATE, it) }
        super.onSaveInstanceState(outState)
    }
    private fun dp(v: Int) = (v * resources.displayMetrics.density).toInt()
    private fun text(value: String, size: Float = 16f, bold: Boolean = false) = TextView(this).apply {
        text = value; textSize = size; setTextColor(getColor(R.color.bridge_on_surface)); setPadding(0, dp(4), 0, dp(8)); if (bold) setTypeface(typeface, android.graphics.Typeface.BOLD)
    }
    private fun button(value: String, primary: Boolean = false, tonal: Boolean = false, action: () -> Unit) = MaterialButton(this, null, if (primary || tonal) com.google.android.material.R.attr.materialButtonStyle else com.google.android.material.R.attr.materialButtonOutlinedStyle).apply {
        if (tonal) { backgroundTintList = android.content.res.ColorStateList.valueOf(getColor(R.color.bridge_primary_container)); setTextColor(getColor(R.color.bridge_on_primary_container)) }
        text = value; isAllCaps = false; minHeight = dp(48); cornerRadius = dp(16); insetTop = dp(4); insetBottom = dp(4)
        setPadding(dp(16), dp(8), dp(16), dp(8)); maxLines = 4; setOnClickListener { action() }
    }
    /** Keep platform dialog actions readable at the user's actual font scale. */
    private fun AlertDialog.Builder.showAccessible(): AlertDialog = create().also { it.showAccessible() }
    private fun AlertDialog.showAccessible() {
        activeDialog = this
        setOnShowListener {
            val actions = listOf(AlertDialog.BUTTON_POSITIVE, AlertDialog.BUTTON_NEGATIVE, AlertDialog.BUTTON_NEUTRAL)
                .mapNotNull { getButton(it) }.filter { it.visibility == View.VISIBLE }
            actions.forEach { button ->
                button.isSingleLine = false
                button.maxLines = Int.MAX_VALUE
                button.ellipsize = null
                button.minimumHeight = maxOf(dp(48), button.lineHeight + button.compoundPaddingTop + button.compoundPaddingBottom)
            }
            val panel = actions.firstOrNull()?.parent as? LinearLayout
            if (panel != null && actions.all { it.parent === panel }) {
                // Android's legacy button bar reserves only the first stacked action
                // plus a small peek, clipping the second action at large font sizes.
                // One intrinsic-height group preserves native buttons/listeners and
                // makes the stock dialog reserve every action before the message.
                val group = LinearLayout(this@MainActivity).apply {
                    orientation = LinearLayout.VERTICAL
                    minimumHeight = actions.sumOf { it.minimumHeight }
                }
                panel.removeAllViews()
                actions.forEach { group.addView(it, LinearLayout.LayoutParams(-1, -2)) }
                panel.addView(group, LinearLayout.LayoutParams(-1, -2))
                panel.minimumHeight = group.minimumHeight + panel.paddingTop + panel.paddingBottom
                panel.requestLayout()
            }
        }
        show()
    }
    private fun title(value: String) = text(value, 22f, true).apply { isAccessibilityHeading = true }
    private fun card(name: String, description: String = "", build: LinearLayout.() -> Unit = {}) {
        val body = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL; setPadding(dp(18), dp(16), dp(18), dp(16))
            addView(title(name)); if (description.isNotEmpty()) addView(text(description, 14f)); build()
        }
        content.addView(MaterialCardView(this).apply {
            radius = dp(24).toFloat(); cardElevation = 0f; strokeWidth = dp(1); strokeColor = getColor(R.color.bridge_outline)
            setCardBackgroundColor(getColor(R.color.bridge_surface)); addView(body)
        }, LinearLayout.LayoutParams(-1, -2).apply { bottomMargin = dp(14) })
    }
    private fun shell() {
        val outer = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setBackgroundColor(getColor(R.color.bridge_background)) }
        outer.addView(text("DroidAlly", 28f, true).apply { setPadding(dp(4), dp(12), 0, dp(8)); isAccessibilityHeading = true })
        receiver = button("Choose a trusted Mac", tonal = true) { chooseReceiver() }.apply { maxLines = 2; ellipsize = android.text.TextUtils.TruncateAt.END }; outer.addView(receiver, LinearLayout.LayoutParams(-1, -2))
        feedback = text("Start the connection service, then pair your Mac.", 14f).apply { maxLines = 3; ellipsize = android.text.TextUtils.TruncateAt.END; setOnClickListener { AlertDialog.Builder(this@MainActivity).setTitle("Action status").setMessage(text).setPositiveButton("Close", null).showAccessible() }; contentDescription = "Action status; tap to read full message"; setPadding(dp(12), dp(4), dp(12), dp(8)); accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE }; outer.addView(feedback)
        host = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }; outer.addView(host, LinearLayout.LayoutParams(-1, 0, 1f))
        val pages = listOf("Home" to R.drawable.ic_nav_home, "Apps" to R.drawable.ic_nav_apps, "Sharing" to R.drawable.ic_nav_sharing, "Settings" to R.drawable.ic_nav_settings)
        if (resources.configuration.fontScale < 1.4f) {
            val nav = BottomNavigationView(this).apply {
                labelVisibilityMode = NavigationBarView.LABEL_VISIBILITY_LABELED
                isItemHorizontalTranslationEnabled = false
                setBackgroundColor(getColor(R.color.bridge_background))
                val colors = android.content.res.ColorStateList(arrayOf(intArrayOf(android.R.attr.state_checked), intArrayOf()), intArrayOf(getColor(R.color.bridge_primary), getColor(R.color.bridge_secondary)))
                itemIconTintList = colors; itemTextColor = colors
                itemActiveIndicatorColor = android.content.res.ColorStateList.valueOf(getColor(R.color.bridge_primary_container))
                // The outer shell already accounts for system bars; avoid a second bottom inset.
                setOnApplyWindowInsetsListener { view, insets -> view.setPadding(view.paddingLeft, view.paddingTop, view.paddingRight, 0); insets }
                pages.forEach { (name, icon) ->
                    val id = View.generateViewId(); navigationIds[name] = id
                    menu.add(0, id, menu.size(), name).setIcon(icon).contentDescription = "$name${if (name == tab) ", selected" else ""}"
                }
                selectedItemId = navigationIds.getValue(tab)
                setOnItemSelectedListener { item ->
                    if (navigationUpdating) return@setOnItemSelectedListener true
                    navigationUpdating = true
                    tab = item.title.toString(); showTab()
                    navigationUpdating = false
                    for (i in 0 until menu.size()) menu.getItem(i).contentDescription = "${menu.getItem(i).title}${if (menu.getItem(i).itemId == item.itemId) ", selected" else ""}"
                    true
                }
            }
            navigation = nav; outer.addView(nav, LinearLayout.LayoutParams(-1, -2))
        } else {
            val nav = LinearLayout(this)
            fun updateNav() { for (i in 0 until nav.childCount) nav.getChildAt(i).apply { isSelected = tag == tab; (this as? Button)?.setTypeface(null, if (isSelected) android.graphics.Typeface.BOLD else android.graphics.Typeface.NORMAL)
                (this as? MaterialButton)?.let { button -> button.backgroundTintList = android.content.res.ColorStateList.valueOf(if (isSelected) getColor(R.color.bridge_primary_container) else Color.TRANSPARENT); button.strokeWidth = 0 }
                contentDescription = "$tag${if (isSelected) ", selected" else ""}" } }
            pages.forEach { (name, _) -> nav.addView(button(name, tonal = name == tab) { tab = name; showTab(); updateNav() }.apply { tag = name }, LinearLayout.LayoutParams(-2, -2)) }
            outer.addView(HorizontalScrollView(this).apply { isFillViewport = true; addView(nav) }, LinearLayout.LayoutParams(-1, -2)); updateFallbackNavigation = { updateNav() }; updateNav()
        }
        outer.setOnApplyWindowInsetsListener { view, insets -> val bars = insets.getInsets(android.view.WindowInsets.Type.systemBars() or android.view.WindowInsets.Type.ime()); view.setPadding(dp(12) + bars.left, bars.top, dp(12) + bars.right, bars.bottom); insets }
        setContentView(outer); outer.requestApplyInsets()
    }
    private fun showTab() {
        updateFallbackNavigation()
        navigation?.let { nav -> navigationIds[tab]?.takeIf { it != nav.selectedItemId && !navigationUpdating }?.let { id ->
            navigationUpdating = true; nav.selectedItemId = id; navigationUpdating = false
            for (i in 0 until nav.menu.size()) nav.menu.getItem(i).contentDescription = "${nav.menu.getItem(i).title}${if (nav.menu.getItem(i).itemId == id) ", selected" else ""}"
        } }
        host.removeAllViews(); adapter = null; scroll = null; outcomeList = null; sharingFeed = null; homeServiceButton = null; tileStatusView = null
        appIconTargets.clear()
        if (tab == "Apps") { content = host; apps(); return }
        content = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        scroll = ScrollView(this).apply { isFillViewport = true; addView(content) }; host.addView(scroll, LinearLayout.LayoutParams(-1, -1))
        when (tab) { "Home" -> home(); "Sharing" -> sharing(); else -> settings() }
    }
    private fun updateVisible() {
        // Polls never replace editors, list/search focus or a scrolled accessibility tree.
        if (tab == "Apps") { adapter?.notifyDataSetChanged(); return }
        if (currentFocus is EditText) { if (tab == "Sharing") refreshSharingFeed() else updateOutcomes(); return }
        val position = scroll?.scrollY ?: 0
        showTab(); scroll?.post { scroll?.scrollTo(0, position) }
    }
    private fun renderFeedback(value: String) {
        if (feedback.text.toString() != value) {
            feedback.text = value
            feedback.contentDescription = "$value. Tap to read the full action status."
        }
    }
    private fun announce(value: String) {
        clearHomeConnectionAction(followsConnection = false)
        renderFeedback(value)
    }
    private fun clearHomeConnectionAction(followsConnection: Boolean) {
        feedbackRevision++
        followsHomeConnection = followsConnection
        homeConnectionAction = null
        homeConnectionObservation = null
        handler.removeCallbacks(homeConnectionTimeout)
        homeServiceButton?.isEnabled = true
    }
    private fun beginHomeConnectionAction(action: HomeConnectionAction) {
        clearHomeConnectionAction(followsConnection = false)
        homeConnectionAction = action
        homeServiceButton?.isEnabled = !action.changesService
        renderFeedback(action.progress)
        handler.postDelayed(homeConnectionTimeout, (action.deadlineMs - SystemClock.elapsedRealtime()).coerceAtLeast(0))
    }
    private fun finishHomeConnectionAction(result: HomeFeedbackResult) {
        clearHomeConnectionAction(result.followsConnection)
        renderFeedback(result.message)
    }
    private fun updateHomeConnectionFeedback(revision: Long) {
        if (revision != feedbackRevision) return
        val action = homeConnectionAction
        if (action == null && !followsHomeConnection) return
        val observation = HomeConnectionSnapshot(store.running, selected, name(), peer.optBoolean("connected"),
            trusts.keys().asSequence().toSet(), BridgeService.startupFailure)
        if (action == null) renderFeedback(observation.summary())
        else {
            homeConnectionObservation = observation
            settleHomeConnection(action, observation, SystemClock.elapsedRealtime())?.let(::finishHomeConnectionAction)
        }
    }
    private fun name() = selected?.let { trusts.optJSONObject(it)?.optString("name") }?.takeIf { it.isNotBlank() } ?: "a trusted Mac"
    private fun chooseReceiver() {
        val ids = trusts.keys().asSequence().toList()
        if (ids.isEmpty()) { announce("No trusted Mac yet. Start the service and choose Pair a new Mac on Home."); return }
        val labels = ids.map { id -> val n = trusts.getJSONObject(id).optString("name", "Mac"); n + if (ids.count { trusts.getJSONObject(it).optString("name") == n } > 1) " · ${id.take(6)}" else "" }.toTypedArray()
        AlertDialog.Builder(this).setTitle("Use this Mac for new actions").setSingleChoiceItems(labels, ids.indexOf(selected)) { dialog, i ->
            work.execute { store.selectTrust(ids[i]); handler.post { announce("Using ${labels[i]} for new actions"); snapshot() } }; dialog.dismiss()
        }.setNegativeButton("Cancel", null).showAccessible()
    }
    private fun snapshot() {
        if (!alive || polling) return; polling = true
        val revisionAtRequest = feedbackRevision
        work.execute {
            val result = runCatching {
                val (revision, changedCatalog) = store.catalogLocal(since = catalogVersion)
                // Read the revision before rows: a concurrent save must trigger the next refresh,
                // rather than tagging older rows with a successor revision.
                val savedRevision = runCatching { store.libraryRevision() }.getOrDefault("unavailable")
                val library = runCatching { store.snippets() to store.presets() }
                listOf(store.trusted(), store.peerStatus(), store.commandOutcomes(), store.transfers.listLocal(), changedCatalog, store.pendingPair(), store.receivedTexts(), store.status(), revision, library.getOrNull()?.first ?: JSONArray(), library.getOrNull()?.second ?: JSONArray(), library.isFailure, savedRevision)
            }
            handler.post {
                polling = false; if (!alive) return@post
                result.onSuccess { v ->
                    val previousOutcomes = (0 until outcomes.length()).associate { outcomes.getJSONObject(it).optString("request_id") to outcomes.getJSONObject(it).optString("status") }
                    trusts = v[0] as JSONObject; peer = v[1] as JSONObject; outcomes = v[2] as JSONArray; transfers = v[3] as JSONArray
                    val terminalIds = (0 until outcomes.length()).map { outcomes.getJSONObject(it) }.filter { it.optString("status") in listOf("applied", "rejected", "expired") }.map { it.optString("request_id") }.toSet()
                    pendingRequests.entries.removeAll { it.value in terminalIds }
                    (v[4] as? JSONArray)?.let { apps -> catalog = (0 until apps.length()).map { apps.getJSONObject(it) } }
                    snippets = v[9] as JSONArray; presets = v[10] as JSONArray; libraryUnavailable = v[11] as Boolean; libraryRevision = v[12] as String
                    catalogVersion = v[8] as String; receivedTexts = v[6] as JSONArray; health = v[7] as JSONObject
                    selected = peer.optString("trust_id").takeIf { it.isNotBlank() && it != "null" }
                    updateHomeConnectionFeedback(revisionAtRequest)
                    receiver.text = if (selected == null) "Choose a trusted Mac" else "Using: ${name()} · ${if (peer.optBoolean("connected")) "Connected" else "Not connected"}"
                    val stablePeer = JSONObject(peer.toString()).apply { remove("last_seen_at"); remove("last_seen_elapsed") }
                    val publicTrust = trusts.keys().asSequence().map { it + trusts.getJSONObject(it).optString("name") + trusts.getJSONObject(it).optBoolean("notifications") }.toList()
                    val receivedIDs = (0 until receivedTexts.length()).map { receivedTexts.getJSONObject(it).optString("event_id") }
                    val stableHealth = JSONObject(health.toString()).apply { remove("observed_at") }
                    val next = "${store.running}:${store.lastError}:$stablePeer:$outcomes:$transfers:$catalogVersion:$publicTrust:$receivedIDs:$stableHealth:$libraryRevision:$libraryUnavailable"
                    if (next != presentation) { presentation = next; updateVisible() }
                    (0 until outcomes.length()).map { outcomes.getJSONObject(it) }.lastOrNull { it.optString("trust_id") == selected && previousOutcomes[it.optString("request_id")] != it.optString("status") }?.let { changed ->
                        when (changed.optString("status")) {
                            "applied" -> if (changed.optJSONObject("result")?.optString("phase") == "preset_partial")
                                announce("Preset needs attention on ${name()}: ${changed.optJSONObject("result")?.optString("failed_step", "step unavailable")}. Check Recent actions before repeating.")
                            else if (changed.optJSONObject("result")?.optBoolean("materialization_pending") == true)
                                announce("Spotlight choice saved on ${name()}; its Mac app is pending. Use Retry Spotlight in Recent actions.")
                            else if (audioOutputUnconfirmed(changed)) announce("Audio preference saved on ${name()}; output unconfirmed. Check audio status or use Retry Mac audio.")
                            else announce("Completed on ${name()}: ${changed.optString("kind").replace('_', ' ')}")
                            "rejected" -> announce("Rejected by ${name()}: ${changed.optString("error_code", "check Diagnostics")}")
                            "unknown" -> announce("Outcome not confirmed on ${name()}. Check the Mac before repeating; the action may already have happened.")
                            "expired" -> announce("Action expired without confirmed completion. Check the Mac outcome before retrying; the action may already have happened.")
                        }
                    }
                    (v[5] as? JSONObject)?.let { approveDialog(it) }
                    pendingShare?.let { pendingShare = null; reviewShare(it) }
                }.onFailure {
                    if (revisionAtRequest == feedbackRevision && followsHomeConnection)
                        renderFeedback("Connection status could not refresh. Existing Mac app windows are independent. Retry from Home.")
                }
            }
        }
    }
    private fun approveDialog(pair: JSONObject) {
        if (pairDialogId == pair.getString("pairing_id")) return; pairDialogId = pair.getString("pairing_id")
        AlertDialog.Builder(this).setTitle("Trust ${pair.getString("mac_name")}?")
            .setMessage("This Mac can read your app catalog and control its DroidAlly sessions. Sharing permissions remain separate.\n\nComparison code: ${pair.optString("comparison_code", "Unavailable — do not approve")}. Check the same code on the Mac.")
            .setPositiveButton("Trust Mac") { _, _ -> approveMac(pair.getString("pairing_id")) }
            .setNegativeButton("Deny") { _, _ -> store.denyPair(); announce("Pairing denied") }.setOnCancelListener { store.denyPair() }.showAccessible()
    }
    private fun approveMac(pairingId: String) {
        val action = HomeConnectionAction.Approve(SystemClock.elapsedRealtime())
        beginHomeConnectionAction(action)
        work.execute {
            val result = runCatching {
                check(SystemClock.elapsedRealtime() < action.deadlineMs)
                store.approvePair(pairingId)
            }
            handler.post {
                if (!alive || homeConnectionAction !== action) return@post
                result.onSuccess { approval ->
                    pairingDialog?.dismiss()
                    beginHomeConnectionAction(HomeConnectionAction.Pair(approval.trustId, approval.macName, approval.expiresAtMs))
                }.onFailure { announce("Pairing expired or failed. Start a new attempt.") }
                snapshot()
            }
        }
    }
    private fun send(kind: String, payload: JSONObject, description: String, recipient: String? = selected) {
        if (kind in listOf("clipboard_text", "share_text", "share_url") && !store.setting("clipboard_enabled")) { announce("Explicit text sharing is off. Enable it in Settings → Sharing permissions before sending."); return }
        val target = recipient
        if (target == null || !store.running) { announce("Start the service, pair, and choose the receiving Mac first."); return }
        val key = "$target:$kind:$payload"
        pendingRequests[key]?.let { id ->
            val outcome = (0 until outcomes.length()).map { outcomes.getJSONObject(it) }.firstOrNull { it.optString("request_id") == id }
            if (outcome?.optString("status") == "unknown") { announce("This action's outcome is unknown. Check the Mac before repeating; no duplicate was sent."); return }
            if (id == "admitting" || outcome == null || outcome.optString("status") in listOf("queued", "accepted", "admitted")) { announce("This action is already pending. Check Recent actions; no duplicate was sent."); return }
            pendingRequests.remove(key)
        }
        if (pendingRequests.size >= 32) { announce("Too many unresolved actions. Check Mac outcomes and Recent actions before retrying."); return }
        pendingRequests[key] = "admitting"
        val receiverName = trusts.optJSONObject(target)?.optString("name", "Mac") ?: "Mac"; announce("Waiting for $receiverName · $description")
        work.execute { val r = runCatching {
            require(store.trusted().has(target)) { "Mac is no longer trusted" }
            require(kind != "set_profile" || store.peerStatus(target).optBoolean("connected")) { "Reconnect this Mac before changing its profile" }
            store.phoneCommand(kind, payload, target)
        }
            handler.post { r.onSuccess { id -> pendingRequests[key] = id; announce("Queued for $receiverName · $description. Completion not confirmed yet."); snapshot() }.onFailure { pendingRequests.remove(key); announce("Action submission not confirmed. Check Recent actions and the Mac before retrying: ${it.message?.take(180) ?: "check the selected Mac"}") } } }
    }
    private fun action(label: String, kind: String, payload: JSONObject, description: String = label) = button(label, primary = kind == "open_app") { send(kind, payload, description) }.apply { isEnabled = selected != null && store.running }
    private fun home() {
        val status = when { !store.running -> "Connection service off"; selected == null -> "Service on · Pair a Mac"; peer.optBoolean("connected") -> "Connected to ${name()}"; else -> "Waiting for ${name()}" }
        card(status, store.lastError ?: "Keep DroidAlly available to your trusted Mac. Android debugging authorization and companion pairing are separate.") {
            val serviceButton = button(if (store.running) "Stop connection service" else "Start connection service", primary = !store.running) {
                if (store.running) AlertDialog.Builder(this@MainActivity).setTitle("Stop companion connection?").setMessage("Companion commands and transfers stop. Existing app video has its own connection.").setPositiveButton("Stop service") { _, _ -> stopConnection() }.setNegativeButton("Cancel", null).showAccessible()
                else startConnection()
            }.apply { isEnabled = homeConnectionAction?.changesService != true }
            homeServiceButton = serviceButton
            addView(serviceButton)
            addConnectionNotificationControls(showAllowed = false)
            addView(button("Connection setup") { setup() }); addView(button("Pair a new Mac") { pair() }); addView(button("Refresh status") {
                if (homeConnectionAction == null) beginHomeConnectionAction(HomeConnectionAction.Refresh(SystemClock.elapsedRealtime()))
                snapshot()
            })
        }
        card("Quick actions", "Your selected Mac and saved favorites, one tap away.") {
            addView(button("Open quick actions", primary = true) { QuickAccess.open(this@MainActivity) })
            val favorites = preferences.getStringSet("favorites", emptySet()) ?: emptySet()
            catalog.filter { it.optString("package_name") in favorites }.take(6).forEach { app ->
                addView(action("Open ${app.optString("label")} on ${name()}", "open_app", JSONObject().put("package_name", app.getString("package_name"))))
            }
            if (favorites.isEmpty()) addView(text("Favorite apps in Apps to make them available here.", 14f))
        }
        desktopPresets()
        val sessions = peer.optJSONArray("sessions") ?: JSONArray()
        card("Mac sessions", if (!peer.optBoolean("connected")) "Last known state · ${peer.optString("last_seen_at", "No report received")}" else if (sessions.length() == 0) "No apps running on ${name()}" else "${sessions.length()} app windows on ${name()}") {
            for (i in 0 until sessions.length()) { val s = sessions.getJSONObject(i); val label = s.optString("label", s.optString("package_name")); addView(text("$label · ${s.optString("phase", "Unknown")}", bold = true)); addView(action("Stop $label", "stop_session", JSONObject().put("session_id", s.getString("session_id")))) }
            if (sessions.length() > 0) addView(button("Stop all on ${name()}") { AlertDialog.Builder(this@MainActivity).setTitle("Stop ${sessions.length()} windows?").setMessage("Only these DroidAlly sessions on ${name()} are targeted. Check Recent actions for partial failures.").setPositiveButton("Stop all") { _, _ -> for (i in 0 until sessions.length()) send("stop_session", JSONObject().put("session_id", sessions.getJSONObject(i).getString("session_id")), "Stop app window") }.setNegativeButton("Cancel", null).showAccessible() })
        }
        card("Audio destination", "Device-wide, including other Android apps. Capture restrictions may keep Mac output silent. Actual output: ${peer.optString("audio_status", "Not reported")}") {
            val group = RadioGroup(this@MainActivity)
            listOf("Mac" to "mac", "Phone" to "phone", "Mac + Phone" to "mac_and_phone").forEach { (label, value) -> group.addView(RadioButton(this@MainActivity).apply { text = label; minHeight = dp(48); isChecked = peer.optString("audio_route") == value; isEnabled = selected != null && store.running; setOnClickListener { send("set_audio_route", JSONObject().put("route", value), "Select $label audio") } }) }; addView(group)
            addView(action("Retry Mac audio", "retry_audio", JSONObject()).apply { isEnabled = selected != null && store.running && peer.optString("audio_route") in listOf("mac", "mac_and_phone") })
        }
        card("Phone display", "Display power does not lock or unlock the phone. Mac app windows can continue on supported devices.") { addView(action("Turn phone display off", "set_screen_power", JSONObject().put("off", true))); addView(action("Turn phone display on", "set_screen_power", JSONObject().put("off", false))) }
        operations()
    }
    private fun startConnection() {
        if (homeConnectionAction?.changesService == true) return
        beginHomeConnectionAction(HomeConnectionAction.Start(SystemClock.elapsedRealtime()))
        runCatching { startForegroundService(Intent(this, BridgeService::class.java)) }
            .onSuccess { snapshot() }
            .onFailure { announce("Connection service could not start. Check Diagnostics or tap Start connection service to retry.") }
    }
    private fun stopConnection() {
        if (homeConnectionAction?.changesService == true) return
        beginHomeConnectionAction(HomeConnectionAction.Stop(SystemClock.elapsedRealtime()))
        runCatching { stopService(Intent(this, BridgeService::class.java)) }
            .onSuccess { snapshot() }
            .onFailure { announce("Connection service could not stop. Check its status and try Stop connection service again.") }
    }
    private fun setup() {
        AlertDialog.Builder(this).setTitle("Connect phone and Mac")
            .setMessage("""
                On your Mac, open DroidAlly → Devices → Connect over Wi-Fi to show a QR code.

                On this phone, open Developer options below and turn on Wireless debugging. Allow the network if you trust it. In Wireless debugging, tap Pair device with QR code and scan the Mac’s QR.

                Already paired? Put both devices on the same Wi-Fi, turn on Wireless debugging, and reconnect from the Mac. If you’re using USB, leave the cable in until the Mac confirms Wi-Fi is connected.

                If Android has no QR option, use its pairing code with the Mac’s manual option. For USB only, connect a data cable, enable USB debugging, and approve your Mac on the phone.

                If Developer options are hidden, go to Android Settings → About phone and tap Build number seven times. Pair a new Mac in this app afterward if you want companion sharing. That pairing is separate from Android debugging.
            """.trimIndent())
            .setPositiveButton("Open Developer options") { _, _ -> openDeveloperOptions() }
            .setNegativeButton("Close", null)
            .showAccessible()
    }

    private fun openDeveloperOptions() {
        if (runCatching { startActivity(Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS)) }.isSuccess) return
        announce("Open Android Settings → About phone and tap Build number seven times if Developer options are hidden.")
        runCatching { startActivity(Intent(Settings.ACTION_DEVICE_INFO_SETTINGS)) }
            .recoverCatching { startActivity(Intent(Settings.ACTION_SETTINGS)) }
    }
    private fun pair() {
        if (!store.running) { announce("Start the connection service first"); return }
        clearHomeConnectionAction(followsConnection = true)
        val deadline = SystemClock.elapsedRealtime() + 120_000
        val attempt = store.startPairing()
        val uri = store.pairingUri()
        val box = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(16), dp(12), dp(16), dp(12)) }
        box.addView(text("On your Mac, open DroidAlly → Devices → Pair Companion. Scan this QR, import its image, or paste the pairing link. Approve the same Mac name and comparison code here. This QR is for companion sharing. For Wireless debugging, scan the Mac’s QR from Android Settings."))
        val matrix = com.google.zxing.qrcode.QRCodeWriter().encode(uri, com.google.zxing.BarcodeFormat.QR_CODE, 600, 600); val bitmap = Bitmap.createBitmap(600, 600, Bitmap.Config.ARGB_8888)
        for (y in 0 until 600) for (x in 0 until 600) bitmap.setPixel(x, y, if (matrix[x, y]) Color.BLACK else Color.WHITE)
        val image = ImageView(this).apply { setImageBitmap(bitmap); contentDescription = "Temporary pairing QR code"; adjustViewBounds = true }
        box.addView(image, LinearLayout.LayoutParams(-1, dp(240)))
        val countdown = text("Expires in 120 seconds"); box.addView(countdown)
        fun secondsRemaining() = pairingSecondsRemaining(deadline, SystemClock.elapsedRealtime(), store.pairing() == attempt)
        val restart = "Close this dialog and choose Pair a new Mac for a fresh code."
        val copy = button("Copy pairing link") {
            if (secondsRemaining() == 0L) { announce("Pairing link expired or was replaced. $restart"); return@button }
            getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("DroidAlly pairing", uri).apply {
                description.extras = android.os.PersistableBundle().apply { putBoolean("android.content.extra.IS_SENSITIVE", true) }
            })
            announce("Temporary pairing link copied")
        }
        box.addView(copy)
        val dialog = AlertDialog.Builder(this).setTitle("Pair a trusted Mac").setView(ScrollView(this).apply { addView(box) }).setNegativeButton("Cancel pairing") { _, _ -> store.denyPair() }.create()
        val timer = object : Runnable {
            override fun run() {
                val seconds = secondsRemaining()
                val current = seconds > 0
                countdown.text = if (current) "Expires in $seconds seconds" else "The pairing code is no longer active. $restart"
                copy.isEnabled = current
                image.visibility = if (current) View.VISIBLE else View.GONE
                if (current && dialog.isShowing) handler.postDelayed(this, (deadline - SystemClock.elapsedRealtime()).coerceIn(0L, 1_000L))
            }
        }
        dialog.setOnCancelListener { store.denyPair() }
        dialog.setOnDismissListener {
            if (pairingDialog === dialog) pairingDialog = null
            handler.removeCallbacks(timer)
        }
        pairingDialog = dialog
        dialog.showAccessible(); handler.post(timer)
    }
    private fun apps() {
        content.addView(title("Apps on your Mac"))
        if (resources.configuration.fontScale < 1.4f) content.addView(text("Spotlight choices apply to the selected Mac. Publication status is shown on that Mac → Companion → Apps.", 14f))
        val search = EditText(this).apply { hint = "Search installed apps"; setSingleLine(); setText(query); contentDescription = "Search installed apps" }; content.addView(search)
        val list = ListView(this).apply { dividerHeight = dp(8) }; adapter = AppsAdapter(); list.adapter = adapter; content.addView(list, LinearLayout.LayoutParams(-1, 0, 1f))
        search.addTextChangedListener(watcher { query = it; adapter?.notifyDataSetChanged() })
    }
    private fun watcher(change: (String) -> Unit) = object : TextWatcher { override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) {}; override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) { change(s.toString()) }; override fun afterTextChanged(s: Editable?) {} }
    private data class AppReceiver(val trustId: String?, val name: String, val running: Boolean)

    private inner class AppsAdapter : BaseAdapter() {
        private var rows = listOf<JSONObject>()
        private var displayedCatalog: List<JSONObject>? = null
        private var displayedQuery = ""
        private var favorites = emptySet<String>()
        private var duplicateLabels = emptySet<String>()
        private var receiver = AppReceiver(null, "", false)

        init { refreshRows() }

        override fun notifyDataSetChanged() {
            if (refreshRows()) super.notifyDataSetChanged()
        }

        private fun refreshRows(): Boolean {
            val catalogChanged = displayedCatalog !== catalog
            val nextFavorites = preferences.getStringSet("favorites", emptySet()).orEmpty()
            val nextReceiver = AppReceiver(selected, name(), store.running)
            val appListChanged = catalogChanged || displayedQuery != query || favorites != nextFavorites
            if (catalogChanged) {
                duplicateLabels = catalog.groupingBy { it.optString("label") }.eachCount().filterValues { it > 1 }.keys
                displayedCatalog = catalog
            }
            if (appListChanged) {
                val hasQuery = query.isNotBlank()
                rows = catalog.filter {
                    !hasQuery || it.optString("label").contains(query, true) || it.optString("package_name").contains(query, true)
                }.sortedByDescending { it.optString("package_name") in nextFavorites }
                displayedQuery = query
                favorites = nextFavorites
            }
            val changed = appListChanged || receiver != nextReceiver
            receiver = nextReceiver
            return changed
        }

        override fun getCount() = rows.size
        override fun getItem(position: Int) = rows[position]
        override fun getItemId(position: Int) = position.toLong()
        override fun getView(position: Int, convertView: View?, parent: ViewGroup?): View {
            val app = getItem(position)
            return (convertView as? AppRow ?: AppRow()).apply {
                bind(app, app.getString("label") in duplicateLabels,
                     app.getString("package_name") in favorites, receiver, ::notifyDataSetChanged)
            }
        }
    }

    private inner class AppRow : LinearLayout(this@MainActivity) {
        private val icon = ImageView(this@MainActivity)
        private val labelView = text("", 18f, true)
        private val packageView = text("", 12f)
        private val spotlight = CheckBox(this@MainActivity).apply { text = "Include in Spotlight"; minHeight = dp(48) }
        private val favorite = CheckBox(this@MainActivity).apply { text = "Favorite"; minHeight = dp(48) }
        private val open = button("", primary = true) {}
        private val pin = button("") {}

        init {
            orientation = VERTICAL
            setPadding(dp(10), dp(8), dp(10), dp(8))
            setBackgroundColor(getColor(R.color.bridge_surface))
            val heading = LinearLayout(this@MainActivity).apply { gravity = android.view.Gravity.CENTER_VERTICAL }
            heading.addView(icon, LayoutParams(dp(40), dp(40)).apply { marginEnd = dp(10) })
            heading.addView(labelView, LayoutParams(0, -2, 1f))
            for (view in listOf(heading, packageView, spotlight, favorite, open, pin)) addView(view)
        }

        fun bind(app: JSONObject, duplicateLabel: Boolean, isFavorite: Boolean, receiver: AppReceiver, refresh: () -> Unit) {
            val pkg = app.getString("package_name")
            val label = app.getString("label")
            val trust = receiver.trustId
            labelView.text = label
            packageView.text = if (duplicateLabel) pkg else ""
            packageView.visibility = if (duplicateLabel) VISIBLE else GONE
            loadIcon(app.optString("icon_sha256"), icon)
            spotlight.setOnCheckedChangeListener(null)
            spotlight.isEnabled = trust != null
            spotlight.isChecked = app.optBoolean("export_to_mac")
            if (trust != null) spotlight.setOnCheckedChangeListener { _, enabled ->
                work.execute {
                    val result = runCatching { store.chooseExport(pkg, enabled, trust) }
                    handler.post {
                        if (!alive) return@post
                        announce(if (result.isSuccess) "Spotlight choice saved on phone and queued for this Mac. Availability is not confirmed yet."
                                 else "Spotlight update not confirmed. Check Recent actions and the Mac before retrying.")
                        snapshot()
                    }
                }
            }
            favorite.setOnCheckedChangeListener(null)
            favorite.isChecked = isFavorite
            favorite.setOnCheckedChangeListener { _, checked ->
                val set = preferences.getStringSet("favorites", emptySet()).orEmpty().toMutableSet()
                if (checked) set.add(pkg) else set.remove(pkg)
                preferences.edit().putStringSet("favorites", set).apply()
                refresh()
            }
            open.text = "Open on ${receiver.name}"
            open.isEnabled = trust != null && receiver.running
            open.setOnClickListener { if (trust != null) send("open_app", JSONObject().put("package_name", pkg), "Open $label", trust) }
            pin.text = "Pin Open $label on Mac"
            pin.isEnabled = trust != null
            pin.setOnClickListener {
                if (trust == null) return@setOnClickListener
                val requested = runCatching { QuickAccess.pinApp(this@MainActivity, trust, pkg, label) }
                announce(when (requested.getOrNull()) {
                    true -> "Review the home-screen shortcut request. It stays bound to ${receiver.name}."
                    false -> "This launcher cannot pin shortcuts. Use Apps or Quick actions."
                    null -> "Could not pin this shortcut. Check that ${receiver.name} is still a trusted Mac, then try again."
                })
            }
        }
    }

    private fun loadIcon(hash: String, view: ImageView) {
        if (appIconTargets[view] == hash) return
        appIconTargets.remove(view)
        val image = cache.get(hash)
        if (image != null) { view.setImageBitmap(image); return }
        view.setImageResource(android.R.drawable.sym_def_app_icon)
        if (!APP_ICON_HASH.matches(hash)) return
        appIconTargets[view] = hash
        loadPendingAppIcons()
    }

    private fun loadPendingAppIcons() {
        while (alive && loadingIcons.size < 16) {
            val hash = appIconTargets.values.firstOrNull { it !in loadingIcons } ?: return
            loadingIcons.add(hash)
            imageWork.execute {
                val image = runCatching {
                    val bytes = store.icon(hash) ?: return@runCatching null
                    require(bytes.size <= 262144 && ProtocolRules.hash(bytes) == hash)
                    val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
                    require(options.outWidth in 1..512 && options.outHeight in 1..512)
                    BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
                }.getOrNull()
                handler.post {
                    loadingIcons.remove(hash)
                    if (!alive) return@post
                    if (image != null) cache.put(hash, image)
                    val targets = appIconTargets.entries.iterator()
                    while (targets.hasNext()) {
                        val target = targets.next()
                        if (target.value != hash) continue
                        if (image != null) target.key?.setImageBitmap(image)
                        targets.remove()
                    }
                    loadPendingAppIcons()
                }
            }
        }
    }
    private fun sharing() {
        card("Send selected text", "To ${name()}. Paste reads clipboard only after your action. Received text needs an explicit Copy.") {
            val input = EditText(this@MainActivity).apply { hint = "Text or https:// link"; minLines = 2; maxLines = 6; setText(draft); contentDescription = "Text to send to Mac" }; input.addTextChangedListener(watcher { draft = it }); addView(input)
            addView(button("Paste clipboard") {
                val clip = getSystemService(ClipboardManager::class.java).primaryClip
                val item = clip?.takeIf { it.itemCount > 0 }?.getItemAt(0)
                val plain = item?.text
                when {
                    item?.uri != null || item?.intent != null -> {
                        input.error = "Text only. Share this file to DroidAlly instead; your draft is unchanged."
                        announce("Clipboard file or intent was not read. Share this file instead.")
                    }
                    plain == null || plain.isEmpty() -> { input.error = "No clipboard text; your draft is unchanged."; announce("No text to paste.") }
                    plain.length > 65536 -> { input.error = "Clipboard text exceeds 64 KiB; your draft is unchanged."; announce("Clipboard text is too large; 64 KiB maximum.") }
                    else -> {
                        val value = plain.toString()
                        if (value.toByteArray(Charsets.UTF_8).size > 65536) {
                            input.error = "Clipboard text exceeds 64 KiB; your draft is unchanged."; announce("Clipboard text is too large; 64 KiB maximum.")
                        } else { input.error = null; input.setText(value); announce("Text pasted. Review it before sending.") }
                    }
                }
            })
            addView(button("Send, copy or open on Mac…", primary = true) {
                val value = input.text.toString()
                if (value.toByteArray().size !in 1..65536) input.error = "Enter 1–64 KiB; your draft is unchanged."
                else chooseShareReceiver { id, receiverName -> reviewText(value, id, receiverName) }
            }.apply { isEnabled = trusts.length() > 0 && store.running })
            addView(button("Save draft as snippet", tonal = true) { saveSnippet(input.text.toString()) })
        }
        val feed = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        sharingFeed = feed; content.addView(feed)
        refreshSharingFeed()
    }
    /** Refresh stateful results without replacing the user's focused draft editor. */
    private fun refreshSharingFeed() {
        val feed = sharingFeed ?: return
        val container = content; feed.removeAllViews(); content = feed
        sharingItems(); content = container
    }
    private fun sharingItems() {
        snippetLibrary()
        card("Files and photos", "Choose files here or share from another Android app. Review the receiver first. Two files per batch, 50 MiB each.") {
            addView(button("Choose files or photos…", tonal = true) {
                startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).setType("*/*").addCategory(Intent.CATEGORY_OPENABLE).putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true), 204)
            }.apply { isEnabled = !preparing && trusts.length() > 0 && store.running })
            if (preparing) { addView(text("Preparing in private phone storage…")); addView(ProgressBar(this@MainActivity)); addView(button("Cancel preparation") { preparation?.cancel(true); announce("Cancelling preparation…") }) }
            val transferRows = (0 until transfers.length()).map { transfers.getJSONObject(it) }
            for (batch in transferRows.groupBy { it.optString("batch_id").takeIf { id -> id.isNotEmpty() && id != "null" } ?: it.getString("transfer_id") }.values) {
                if (batch.size > 1) {
                    val completed = batch.count { it.optString("status") in listOf("downloaded", "received") }
                    addView(text("File batch · $completed of ${batch.size} verified", 18f, true))
                }
                for (file in batch) { val id = file.getString("transfer_id"); val label = file.getString("display_name"); val stagingState = file.optString("status") == "staging"; val size = if (stagingState) -1 else file.optLong("size", -1); val bytes = file.optLong(if (stagingState) "staged_bytes" else "accepted_bytes", 0)
                val ownerName = trusts.optJSONObject(file.optString("owner"))?.optString("name") ?: "previously selected Mac"
                val stageName = when (file.optString("status")) { "staging" -> "Preparing on phone"; "ready" -> "Waiting for Mac download"; "receiving" -> "Receiving on phone"; "received" -> "Verified on phone"; "downloaded" -> "Verified on Mac"; "cancelled" -> "Cancelled"; "failed" -> "Failed"; else -> "Outcome not confirmed" }
                addView(text("$label · $ownerName", bold = true)); addView(text("$stageName · ${formatBytes(bytes)}${if (size >= 0) " / ${formatBytes(size)}" else " · size unknown"}", 14f))
                if (size > 0 && file.optString("status") in listOf("ready", "receiving", "staging")) addView(ProgressBar(this@MainActivity, null, android.R.attr.progressBarStyleHorizontal).apply { max = 1000; progress = (bytes * 1000 / size).toInt(); contentDescription = "$label transfer progress" })
                if (file.optString("direction") == "mac_to_phone" && file.optBoolean("committed") && file.optString("status") == "received") {
                    if (file.optString("mime_type").startsWith("image/")) {
                        val preview = ImageView(this@MainActivity).apply { adjustViewBounds = true; scaleType = ImageView.ScaleType.FIT_CENTER; contentDescription = "Preview of $label" }
                        addView(preview, LinearLayout.LayoutParams(-1, dp(144))); loadTransferThumbnail(id, preview)
                    }
                    addView(button("Save $label…") { savingTransfer = id; startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT).setType(file.optString("mime_type", "application/octet-stream")).addCategory(Intent.CATEGORY_OPENABLE).putExtra(Intent.EXTRA_TITLE, label), 202) })
                    addView(button("Share $label onward…") { shareReceivedFile(id, file.optString("mime_type", "application/octet-stream")) })
                }
                if (file.optString("status") in listOf("failed", "cancelled")) addView(text("To retry, share the original file again. Review its receiver before resending.", 14f))
                else if (file.optString("status") in listOf("ready", "receiving")) addView(text("Keep the connection service running. Reconnect the same trusted Mac to continue this active transfer.", 14f))
                if (file.optBoolean("can_cancel")) addView(button(if (file.optBoolean("committed") && file.optString("direction") == "mac_to_phone") "Remove inbox copy" else "Cancel transfer") { work.execute { val r = runCatching { store.transfers.cancelLocal(id) }; handler.post { announce(if (r.isSuccess) "Owned transfer copy removed. Externally saved files are unchanged." else "Could not cancel transfer. Check its latest state."); snapshot() } } })
                }
            }
        }
        for (i in 0 until receivedTexts.length()) {
            val item = receivedTexts.getJSONObject(i); val receivedValue = item.getString("text")
            val sender = trusts.optJSONObject(item.optString("trust_id"))?.optString("name") ?: "trusted Mac"
            card("Received from $sender", receivedValue.take(2048) + if (receivedValue.length > 2048) "\nPreview shortened; Copy includes all text." else "") {
                addView(text("${item.optString("created_at")} · Removed after 30 minutes", 12f))
                addView(button("Save as snippet") { saveSnippet(receivedValue, item.optString("trust_id")) })
                addView(button("Copy received text") { getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("From $sender", receivedValue)); announce("Received text copied on this phone") })
                addView(button("Remove received text") { work.execute { store.clearReceivedText(item.getString("event_id")); handler.post { announce("Received text removed from DroidAlly. Your clipboard is unchanged."); snapshot() } } })
            }
        }
        operations()
    }
    private fun loadTransferThumbnail(id: String, view: ImageView) {
        val key = "transfer:$id"
        cache.get(key)?.let { view.setImageBitmap(it); return }
        if (loadingIcons.size >= 16 || !loadingIcons.add(key)) return
        imageWork.execute {
            val image = store.transfers.thumbnail(id)
            handler.post {
                loadingIcons.remove(key)
                if (alive && image != null) { cache.put(key, image); view.setImageBitmap(image) }
                loadPendingAppIcons()
            }
        }
    }
    private fun shareReceivedFile(id: String, mimeType: String) {
        work.execute {
            val result = runCatching { store.transfers.shareUri(id) }
            handler.post { result.onSuccess { uri ->
                runCatching { startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).setType(mimeType)
                    .putExtra(Intent.EXTRA_STREAM, uri).apply { clipData = ClipData.newUri(contentResolver, "DroidAlly received file", uri) }
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION), "Share received file")) }
                    .onFailure { announce("No app can receive this file. Save it to a chosen location instead.") }
            }.onFailure { announce("This inbox file is no longer available. Nothing was shared.") } }
        }
    }
    private fun saveSnippet(value: String, sourceTrust: String? = null) {
        if (value.toByteArray().size !in 1..65536) { announce("A snippet needs 1–64 KiB of text."); return }
        work.execute { val result = runCatching { store.saveSnippet(value, sourceTrust) }; handler.post {
            announce(if (result.isSuccess) "Snippet saved privately on this phone. It stays until you remove it." else "Could not save snippet: ${result.exceptionOrNull()?.message?.take(120)}")
            snapshot()
        } }
    }
    private fun snippetLibrary() {
        if (libraryUnavailable) { card("Clipboard & snippets unavailable", "The saved library could not be read. Existing encrypted bytes are retained; connection controls remain available."); return }
        card("Clipboard & snippets", "${snippets.length()} saved · Only text you explicitly save. Search, pin, copy or send to a named Mac.") {
            addView(button("Browse and search snippets") { browseSnippets() }.apply { isEnabled = snippets.length() > 0 })
            if (snippets.length() == 0) addView(text("Save your draft or received text to keep it here.", 14f))
            (0 until snippets.length()).map { snippets.getJSONObject(it) }.filter { it.optBoolean("pinned") }.take(3).forEach { item ->
                addView(button("Pinned · ${item.optString("text").take(60)}") { snippetActions(item) })
            }
        }
    }
    private fun browseSnippets() {
        val panel = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(20), dp(8), dp(20), dp(8)) }
        val search = EditText(this).apply { hint = "Search saved snippets"; contentDescription = hint; setSingleLine() }
        val results = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        fun render(query: String) {
            results.removeAllViews()
            val items = (0 until snippets.length()).map { snippets.getJSONObject(it) }.filter { it.optString("text").contains(query, true) }.sortedByDescending { it.optBoolean("pinned") }
            if (items.isEmpty()) results.addView(text("No snippets match your search."))
            items.forEach { item -> results.addView(button((if (item.optBoolean("pinned")) "Pinned · " else "") + item.optString("text").take(100)) { activeDialog?.dismiss(); snippetActions(item) }) }
        }
        panel.addView(search); panel.addView(ScrollView(this).apply { addView(results) }, LinearLayout.LayoutParams(-1, dp(320)))
        search.addTextChangedListener(watcher { render(it) }); render("")
        AlertDialog.Builder(this).setTitle("Saved snippets").setView(panel).setNegativeButton("Close", null).showAccessible()
    }
    private fun snippetActions(item: JSONObject) {
        val value = item.getString("text"); val id = item.getString("id")
        val options = arrayOf("Copy on phone", "Send to Mac…", if (item.optBoolean("pinned")) "Unpin snippet" else "Pin snippet", "Delete snippet")
        AlertDialog.Builder(this).setTitle(value.take(80)).setItems(options) { _, index -> when (index) {
            0 -> { getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("DroidAlly snippet", value)); announce("Snippet copied on this phone") }
            1 -> chooseShareReceiver { trust, name -> reviewText(value, trust, name) }
            2 -> work.execute { store.pinSnippet(id, !item.optBoolean("pinned")); handler.post { announce("Snippet pin updated"); snapshot() } }
            3 -> AlertDialog.Builder(this).setTitle("Delete saved snippet?").setMessage("The phone's saved copy will be removed. Your clipboard and copies already sent are unchanged.")
                .setNegativeButton("Cancel", null).setPositiveButton("Delete") { _, _ -> work.execute { store.deleteSnippet(id); handler.post { announce("Snippet deleted"); snapshot() } } }.showAccessible()
        } }.setNegativeButton("Close", null).showAccessible()
    }
    private fun desktopPresets() {
        if (libraryUnavailable) { card("Desktop presets unavailable", "The saved library could not be read. No preset was run. Existing encrypted bytes are retained."); return }
        card("Desktop presets", "Save apps, audio, performance and phone display choices for a named Mac. Review before each run.") {
            addView(button("Create desktop preset", tonal = true) { editPreset() }.apply { isEnabled = selected != null })
            for (i in 0 until presets.length()) {
                val preset = presets.getJSONObject(i); val trust = preset.getString("trust_id")
                val receiverName = trusts.optJSONObject(trust)?.optString("name", "Mac") ?: "Forgotten Mac"
                addView(text("${preset.optString("name")} · $receiverName", bold = true))
                addView(button("Run ${preset.optString("name")}", primary = true) {
                    AlertDialog.Builder(this@MainActivity).setTitle("Run on $receiverName?")
                        .setMessage("${preset.optString("name")}\n${preset.optJSONArray("packages")?.length() ?: 0} apps · ${preset.optString("audio_route")} audio · ${preset.optString("profile")}\nPhone display: ${if (preset.optBoolean("screen_off")) "off" else "unchanged"}\n\nResults are reported in Recent actions. A partial failure is never retried automatically.")
                        .setNegativeButton("Cancel", null).setPositiveButton("Run preset") { _, _ ->
                            val key = "preset:${preset.getString("id")}"
                            if (pendingRequests.containsKey(key)) { announce("This preset is pending. Check its receipt before repeating."); return@setPositiveButton }
                            pendingRequests[key] = "admitting"
                            work.execute {
                                val result = runCatching { store.runPreset(preset.getString("id")) }
                                handler.post {
                                    result.onSuccess { ids -> pendingRequests[key] = ids.optString(0, "unknown") }.onFailure { pendingRequests.remove(key) }
                                    announce(if (result.isSuccess) "Preset queued for $receiverName. Check Recent actions for completion." else "Preset not submitted: ${result.exceptionOrNull()?.message?.take(140)}"); snapshot()
                                }
                            }
                        }.showAccessible()
                }.apply { isEnabled = store.running && trusts.has(trust) && !pendingRequests.containsKey("preset:${preset.getString("id")}") })
                addView(button("Delete ${preset.optString("name")}") { work.execute { store.deletePreset(preset.getString("id")); handler.post { announce("Preset removed"); snapshot() } } })
            }
        }
    }
    private fun editPreset() {
        val trust = selected ?: return; val chosen = linkedSetOf<String>()
        val apps = catalog.sortedBy { it.optString("label").lowercase() }
        val selectedApps = BooleanArray(apps.size)
        AlertDialog.Builder(this).setTitle("Choose up to 8 apps").setMultiChoiceItems(apps.map { it.optString("label") }.toTypedArray(), selectedApps) { dialog, which, checked ->
            val pkg = apps[which].getString("package_name")
            if (checked && chosen.size >= 8) { (dialog as AlertDialog).listView.setItemChecked(which, false); announce("A preset supports up to 8 apps.") }
            else if (checked) chosen.add(pkg) else chosen.remove(pkg)
        }.setNegativeButton("Cancel", null).setPositiveButton("Next") { _, _ ->
            if (chosen.isEmpty()) { announce("Choose at least one app for a desktop preset."); return@setPositiveButton }
            val panel = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(20), dp(8), dp(20), dp(8)) }
            val name = EditText(this).apply { hint = "Preset name"; maxLines = 2; contentDescription = "Preset name" }; panel.addView(name)
            panel.addView(text("For ${trusts.optJSONObject(trust)?.optString("name", "Mac")} · ${chosen.size} apps", 14f))
            panel.addView(text("Audio destination", bold = true))
            val audio = Spinner(this).apply { adapter = ArrayAdapter(this@MainActivity, android.R.layout.simple_spinner_dropdown_item, arrayOf("Mac", "Phone", "Mac + Phone")); minimumHeight = dp(48) }; panel.addView(audio)
            panel.addView(text("Performance for new windows", bold = true))
            val profile = Spinner(this).apply { adapter = ArrayAdapter(this@MainActivity, android.R.layout.simple_spinner_dropdown_item, arrayOf("Balanced", "Responsive", "Battery")); minimumHeight = dp(48) }; panel.addView(profile)
            val display = CheckBox(this).apply { text = "Turn physical phone display off"; minHeight = dp(48) }; panel.addView(display)
            val dialog = AlertDialog.Builder(this).setTitle("Save desktop preset").setView(ScrollView(this).apply { addView(panel) }).setNegativeButton("Cancel", null).setPositiveButton("Save", null).showAccessible()
            dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener {
                val title = name.text.toString().trim()
                if (title.isEmpty() || title.length > 64) { name.error = "Enter a name, up to 64 characters"; return@setOnClickListener }
                val route = listOf("mac", "phone", "mac_and_phone")[audio.selectedItemPosition]; val quality = listOf("balanced", "responsive", "battery")[profile.selectedItemPosition]; val off = display.isChecked
                work.execute { val result = runCatching { store.savePreset(title, chosen.toList(), trust, route, quality, off) }; handler.post {
                    if (result.isSuccess) { dialog.dismiss(); announce("Preset saved. Run it explicitly from Home."); snapshot() } else name.error = result.exceptionOrNull()?.message?.take(160) ?: "Preset could not be saved"
                } }
            }
        }.showAccessible()
    }
    private fun operations() {
        card("Recent actions", "Queued is not completed. Results below belong to the selected receiving Mac.") {
            outcomeList = LinearLayout(this@MainActivity).apply { orientation = LinearLayout.VERTICAL }; addView(outcomeList)
        }
        updateOutcomes()
    }
    private fun audioOutputUnconfirmed(outcome: JSONObject): Boolean {
        val result = outcome.optJSONObject("result") ?: return false
        return outcome.optString("kind") in listOf("set_audio_route", "retry_audio") &&
            result.optBoolean("intent_committed") && result.has("output_confirmed") && !result.optBoolean("output_confirmed")
    }
    private fun updateOutcomes() {
        val list = outcomeList ?: return
        list.removeAllViews()
        val selectedOutcomes = (0 until outcomes.length()).map { outcomes.getJSONObject(it) }.filter { it.optString("trust_id") == selected }
        if (selectedOutcomes.isEmpty()) list.addView(text("No recent commands", 14f))
        selectedOutcomes.forEach { o ->
            val state = when (o.optString("status")) { "queued" -> "Waiting for Mac"; "accepted", "admitted" -> "Accepted · completing"; "applied" -> if (o.optJSONObject("result")?.optString("phase") == "preset_partial") "Partly completed · needs attention" else if (o.optJSONObject("result")?.optBoolean("materialization_pending") == true) "Selection saved · Mac app pending" else if (audioOutputUnconfirmed(o)) "Audio preference saved; output unconfirmed" else "Completed"; "rejected" -> "Rejected"; "expired" -> "Expired · check Mac outcome before retry"; else -> "Outcome not confirmed · check Mac before repeating" }
            list.addView(text("${o.optString("kind").replace('_', ' ')} · $state${o.optString("error_code").takeIf { it.isNotBlank() }?.let { " · $it" } ?: ""}", 14f))
            val result = o.optJSONObject("result")
            if (o.optString("kind") == "run_preset" && result != null) {
                val steps = if (result.has("completed_steps") && !result.isNull("completed_steps")) "${result.getInt("completed_steps")} steps completed" else "Completed step count unavailable"
                list.addView(text("$steps${result.optString("failed_step").takeIf { it.isNotEmpty() }?.let { " · Failed: $it" } ?: ""}${result.optString("message").takeIf { it.isNotEmpty() }?.let { "\n$it" } ?: ""}", 14f))
            }
            val timing = result?.optJSONObject("timing") ?: o.optJSONObject("timing")
            if (timing != null) {
                val parts = listOf("acknowledged_ms" to "Accepted", "completed_ms" to "Completed").mapNotNull { (key, label) ->
                    if (timing.has(key) && !timing.isNull(key)) "$label in ${timing.optLong(key)} ms" else null
                }
                if (parts.isNotEmpty()) list.addView(text(parts.joinToString(" · "), 12f))
            }
            if (o.optString("kind") == "set_export" && o.optString("status") == "applied" && o.optJSONObject("result")?.optBoolean("materialization_pending") == true && o.optJSONObject("result")?.optBoolean("retryable") == true) {
                val originalId = o.getString("request_id"); val trust = o.getString("trust_id"); val key = "retry_spotlight:$originalId"
                list.addView(button("Retry Spotlight on ${trusts.optJSONObject(trust)?.optString("name", "Mac") ?: "Mac"}") {
                    if (selected != trust || pendingRequests.containsKey(key)) { announce("Check the selected receiver and pending action first."); return@button }
                    pendingRequests[key] = "admitting"
                    work.execute {
                        val result = runCatching { store.retrySpotlight(originalId, trust) }
                        handler.post { if (!alive) return@post; result.onSuccess { id -> pendingRequests[key] = id; announce("Spotlight retry queued for ${trusts.optJSONObject(trust)?.optString("name", "Mac") ?: "Mac"}; completion is not confirmed."); snapshot() }
                            .onFailure { pendingRequests.remove(key); announce("Spotlight retry not confirmed. Check Recent actions and the Mac before repeating.") } }
                    }
                }.apply { isEnabled = store.running && !pendingRequests.containsKey(key) })
            }
        }
    }
    private fun notificationListener() = ComponentName(this, BridgeNotifications::class.java)
    private fun notificationAccess() = getSystemService(NotificationManager::class.java)
        .isNotificationListenerAccessGranted(notificationListener())

    private fun connectionNotificationState(): ConnectionNotificationState {
        val manager = getSystemService(NotificationManager::class.java)
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED || !manager.areNotificationsEnabled()) {
            return ConnectionNotificationState.APP_BLOCKED
        }
        return if (manager.getNotificationChannel(CONNECTION_NOTIFICATION_CHANNEL)?.importance == NotificationManager.IMPORTANCE_NONE) {
            ConnectionNotificationState.CHANNEL_BLOCKED
        } else ConnectionNotificationState.ALLOWED
    }

    private fun LinearLayout.addConnectionNotificationControls(showAllowed: Boolean) {
        if (!showAllowed && connectionNotification == ConnectionNotificationState.ALLOWED) return
        addView(text(connectionNotification.description, 14f))
        addView(button("Connection notification settings") { openConnectionNotificationSettings() })
    }

    private fun openConnectionNotificationSettings() {
        if (connectionNotificationState() == ConnectionNotificationState.CHANNEL_BLOCKED) {
            val channel = Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                .putExtra(Settings.EXTRA_CHANNEL_ID, CONNECTION_NOTIFICATION_CHANNEL)
            if (openSystemActivity(channel)) return
        }
        val app = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
        if (openSystemActivity(app)) return
        val path = "Open Android Settings → Apps → DroidAlly → Notifications to review the Mac connection notification. The connection service works with notifications off."
        if (openSystemActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null)))) {
            renderFeedback(path)
        } else {
            AlertDialog.Builder(this).setTitle("Connection notification settings").setMessage(path).setPositiveButton("Close", null).showAccessible()
        }
    }

    private fun openSystemActivity(intent: Intent): Boolean = try {
        startActivity(intent)
        true
    } catch (_: ActivityNotFoundException) {
        false
    } catch (_: SecurityException) {
        false
    }

    private fun reviewNotificationAccess() {
        val restricted = "If Android shows Restricted setting, verify your copy of DroidAlly, then look under App info → More → Allow restricted settings. If a device policy prevents access, leave sharing off or check with your administrator."
        AlertDialog.Builder(this).setTitle("Notification access")
            .setMessage("Android grants broad notification access. DroidAlly shares supported public notifications only with Macs you allow. Sensitive, hidden and ongoing notifications are excluded by default.\n\n$restricted")
            .setPositiveButton("Open Android settings") { _, _ ->
                val details = Intent(Settings.ACTION_NOTIFICATION_LISTENER_DETAIL_SETTINGS)
                    .putExtra(Settings.EXTRA_NOTIFICATION_LISTENER_COMPONENT_NAME, notificationListener().flattenToString())
                if (!openSystemActivity(details) && !openSystemActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))) {
                    announce("Open Android Settings → Apps → Special app access → Notification access to review DroidAlly. $restricted")
                }
            }.setNegativeButton("Cancel", null).showAccessible()
    }
    private fun settings() {
        card("Trusted Macs", "Choose the receiver at the top. Forgetting stops future access; saved copies on a Mac are not erased.") {
            if (trusts.length() == 0) addView(text("No trusted Macs. Pair from Home."))
            trusts.keys().forEach { id -> val record = trusts.getJSONObject(id); val n = record.optString("name", "Mac"); addView(text("$n${if (selected == id) " · Selected" else ""}", bold = true))
                addView(CheckBox(this@MainActivity).apply { text = "Share public notifications with $n"; minHeight = dp(48); isChecked = record.optBoolean("notifications", false); setOnCheckedChangeListener { _, value -> work.execute { store.allowNotifications(id, value); handler.post { announce("Notification permission for $n saved. Android access and global sharing remain separate."); snapshot() } } } })
                addView(button("Forget $n") { AlertDialog.Builder(this@MainActivity).setTitle("Forget $n?").setMessage("Companion sharing and commands from this Mac stop immediately. Existing ADB or scrcpy app windows can continue. Revoke USB and wireless debugging separately in Android developer settings to stop that access. Pairing requires approval again. Saved external files remain.").setPositiveButton("Forget Mac") { _, _ -> work.execute { store.revoke(id); handler.post { announce("$n forgotten"); snapshot() } } }.setNegativeButton("Cancel", null).showAccessible() })
            }
        }
        card("Sharing permissions", "Pairing grants neither clipboard collection nor notification access.") {
            addView(CheckBox(this@MainActivity).apply { text = "Allow explicit clipboard and text sharing"; minHeight = dp(48); isChecked = store.setting("clipboard_enabled"); setOnCheckedChangeListener { _, checked -> store.setting("clipboard_enabled", checked, Unit) } })
            addView(text("Android notification access: ${if (notificationAccess()) "Granted" else "Not granted"}"))
            addView(CheckBox(this@MainActivity).apply { text = "Enable notification sharing"; minHeight = dp(48); isChecked = store.setting("notifications_enabled"); setOnCheckedChangeListener { _, value -> store.setting("notifications_enabled", value, Unit); announce(if (value) "Sharing enabled; grant Android access and select each Mac above." else "New notification sharing stopped") } })
            addView(button("Review Android notification access") { reviewNotificationAccess() })
        }
        card("Connection notification", "This optional Android notification shows connection and transfer status.") {
            addConnectionNotificationControls(showAllowed = true)
        }
        val battery = if (health.isNull("battery_percent") || !health.has("battery_percent")) "Unknown" else "${health.optInt("battery_percent")}%"
        val charging = if (health.isNull("charging") || !health.has("charging")) "Charging unknown" else if (health.optBoolean("charging")) "Charging" else "Not charging"
        val thermal = if (health.isNull("thermal_status") || !health.has("thermal_status")) "Unknown" else when (health.optInt("thermal_status")) { 0 -> "Normal"; 1 -> "Light"; 2 -> "Moderate"; 3 -> "Severe"; 4 -> "Critical"; 5 -> "Emergency"; 6 -> "Shutdown"; else -> "Unknown" }
        card("Phone health", "Battery: $battery · $charging\nThermal: $thermal\nNetwork: ${if (health.isNull("network_class")) "Unknown" else health.optString("network_class", "Unknown")}\nObserved: ${health.optString("observed_at", "Not reported")}")
        connectionProfiles()
        card("Get DroidAlly for Mac", "On your Mac, download the official release, open its DMG, copy DroidAlly to Applications, then pair this phone. Android cannot install or approve Mac software. Check architecture, checksum and signing notes.") {
            addMacReleaseControls()
            addView(text("Companion ${packageManager.getPackageInfo(packageName, 0).versionName} · Protocol 1. Update the named app on version mismatch; video remains independent.", 14f))
            addView(button("Add connection tile") { requestTile(operations = false) })
            addView(button("Add actions tile") { requestTile(operations = true) })
            val status = text(tileStatus, 14f).apply {
                visibility = if (tileStatus.isEmpty()) View.GONE else View.VISIBLE
                accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
            }
            tileStatusView = status
            addView(status)
            addView(button("Add home-screen widget") { announce(if (QuickAccess.pinWidget(this@MainActivity)) "Review the home-screen widget request" else "This launcher cannot pin widgets. Add DroidAlly from its widget picker.") })
            addView(button("Third-party licenses") { startActivity(Intent(this@MainActivity, ThirdPartyActivity::class.java)) })
        }
        card("Diagnostics", "Scoped versions, permissions, battery, thermal and connection facts. No files, clipboard, notifications, hardware IDs or credentials.") {
            if (CompanionDiagnostics.available) addView(button("Open developer debug drawer") { CompanionDiagnostics.open(this@MainActivity) })
            addView(button("Show diagnostics") { work.execute { val report = store.status().toString(2); handler.post { AlertDialog.Builder(this@MainActivity).setTitle("Device diagnostics").setMessage(report).setPositiveButton("Close", null).showAccessible() } } })
            addView(button("Export redacted diagnostics…") { exportDiagnostics() })
        }
    }

    private fun LinearLayout.addMacReleaseControls() {
        addView(text(releaseMessage, 14f))
        addView(button("Open Official Releases") { openMacReleaseLink(ReleaseDelivery.RELEASES) })
        addView(button("Copy Official Releases link") { copyMacReleaseLink(ReleaseDelivery.RELEASES) })
        addView(button(if (releaseLoading) "Checking stable installer…" else "Refresh stable installer details") { refreshRelease() }
            .apply { isEnabled = !releaseLoading })
        addView(button("Open versioned Mac download") { releaseMetadata?.let { openMacReleaseLink(it.downloadUrl) } }
            .apply { isEnabled = releaseMetadata != null })
        addView(button("Copy Mac download link") { releaseMetadata?.let { copyMacReleaseLink(it.downloadUrl) } }
            .apply { isEnabled = releaseMetadata != null })
        addView(text(releaseActionMessage, 14f).apply {
            setTextIsSelectable(true)
            visibility = if (releaseActionMessage.isEmpty()) View.GONE else View.VISIBLE
        })
    }

    private fun openMacReleaseLink(link: String) {
        val opened = runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(link))) }.isSuccess
        showReleaseAction(if (opened) "Opening the release link…" else "Couldn’t open this link. Copy it or enter this address in a browser on your Mac.\n$link")
    }

    private fun copyMacReleaseLink(link: String) {
        val copied = runCatching {
            val clipboard = checkNotNull(getSystemService(ClipboardManager::class.java))
            clipboard.setPrimaryClip(ClipData.newPlainText("DroidAlly for Mac", link))
        }.isSuccess
        showReleaseAction(if (copied) "Link copied. Paste it into a browser on your Mac." else "Couldn’t copy this link. Select or enter this address in a browser on your Mac.\n$link")
    }

    private fun showReleaseAction(message: String) {
        releaseActionMessage = message
        announce(message.substringBefore('\n'))
        if (tab == "Settings") updateVisible()
    }

    private fun requestTile(operations: Boolean) {
        showTileStatus("Waiting for Android’s Quick Settings response…")
        QuickAccess.requestTile(this, operations) { message -> if (alive) showTileStatus(message) }
    }
    private fun showTileStatus(message: String) {
        tileStatus = message
        tileStatusView?.apply { text = message; visibility = View.VISIBLE }
    }
    private fun exportDiagnostics() {
        if (diagnosticExport != null) return
        work.execute {
            val report = runCatching { store.status().toString(2).toByteArray() }
            handler.post {
                if (!alive || diagnosticExport != null) return@post
                val bytes = report.getOrElse { announce("Could not prepare diagnostics. Try Export redacted diagnostics again."); return@post }
                if (bytes.size !in 1..DIAGNOSTICS_MAX_BYTES) { announce("Diagnostic report exceeded its safe size limit."); return@post }
                diagnosticExport = bytes
                val picker = Intent(Intent.ACTION_CREATE_DOCUMENT).setType("application/json").addCategory(Intent.CATEGORY_OPENABLE)
                    .putExtra(Intent.EXTRA_TITLE, "DroidAlly-diagnostics.json")
                try {
                    startActivityForResult(picker, DIAGNOSTICS_EXPORT_REQUEST)
                } catch (_: ActivityNotFoundException) {
                    diagnosticExport = null
                    announce("Android couldn’t open a save location. Use Show diagnostics to view the report.")
                } catch (_: SecurityException) {
                    diagnosticExport = null
                    announce("Android blocked the save dialog. Use Show diagnostics to view the report.")
                }
            }
        }
    }

    private fun finishDiagnosticsExport(resultCode: Int, uri: Uri?) {
        val bytes = diagnosticExport
        diagnosticExport = null
        if (resultCode != RESULT_OK) return
        if (bytes == null || uri?.scheme != "content") {
            announce("Diagnostics couldn’t be exported. Choose Export redacted diagnostics and select a save location again.")
            return
        }
        work.execute {
            val result = runCatching { checkNotNull(contentResolver.openOutputStream(uri)).use { it.write(bytes) } }
            handler.post { if (alive) announce(if (result.isSuccess) "Redacted diagnostics exported." else "Could not save diagnostics. Choose another save location and try again.") }
        }
    }
    private fun connectionProfiles() {
        val trust = selected
        val connected = peer.optBoolean("connected")
        val available = canChangeConnectionProfile(trust, selected, store.running, connected)
        val blocker = when {
            trust == null -> "Pair and choose a trusted Mac to change its connection profile."
            !store.running -> "Start the connection service on Home to change this Mac’s profile."
            !connected -> "Reconnect ${name()} to change its profile."
            else -> null
        }
        val confirmed = peer.optString("profile")
        card("Connection profile", "The selected profile is the Mac’s last reported value. Changes apply to newly opened Mac windows.") {
            blocker?.let { addView(text(it, 14f)) }
            val profiles = listOf("Balanced — recommended" to "balanced", "Responsive — higher quality and resource use" to "responsive", "Battery — reduced video and background work" to "battery")
            val group = RadioGroup(this@MainActivity)
            var confirmedId = View.NO_ID
            profiles.forEach { (label, value) ->
                val radio = RadioButton(this@MainActivity).apply {
                    id = View.generateViewId()
                    text = label
                    minHeight = dp(48)
                    isEnabled = available
                    setOnClickListener {
                        group.check(confirmedId)
                        if (!canChangeConnectionProfile(trust, selected, store.running, peer.optBoolean("connected"))) {
                            announce("Connect the intended Mac before changing its profile.")
                            snapshot()
                        } else if (value != confirmed) {
                            send("set_profile", JSONObject().put("profile", value), "Use $value profile for new windows", trust)
                        }
                    }
                }
                group.addView(radio)
                if (value == confirmed) confirmedId = radio.id
            }
            group.check(confirmedId)
            addView(group)
        }
    }
    private fun refreshRelease() {
        if (releaseLoading) return
        releaseLoading = true
        releaseMetadata = null
        releaseMessage = "Checking GitHub for stable installer details…"
        releaseActionMessage = ""
        val request = ReleaseDelivery(); releaseRequest = request
        updateVisible(); announce(releaseMessage)
        releaseWork.execute {
            val metadata = runCatching { request.fetch() }.getOrNull()
            runCatching { request.close() }
            handler.post {
                if (!alive || releaseRequest !== request) return@post
                releaseRequest = null
                finishReleaseRefresh(metadata)
            }
        }
    }

    private fun finishReleaseRefresh(metadata: ReleaseDelivery.Metadata?) {
        releaseLoading = false
        releaseMetadata = metadata
        releaseMessage = metadata?.summary()
            ?: "Stable installer details are unavailable. Open Official Releases to look for a technical prerelease, or refresh when you’re online."
        announce(if (metadata == null) "Stable installer details unavailable. Check Official Releases." else "Versioned installer details loaded.")
        if (tab == "Settings") updateVisible()
    }
    private fun formatBytes(n: Long) = when { n < 1024 -> "$n B"; n < 1048576 -> "${n / 1024} KiB"; else -> String.format(java.util.Locale.ROOT, "%.1f MiB", n / 1048576.0) }
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == DIAGNOSTICS_EXPORT_REQUEST) { finishDiagnosticsExport(resultCode, data?.data); return }
        if (resultCode != RESULT_OK || data == null) { if (requestCode == 202) savingTransfer = null; return }
        if (requestCode == 204) {
            val uris = data.clipData?.let { clip -> (0 until clip.itemCount).map { clip.getItemAt(it).uri } } ?: listOfNotNull(data.data)
            if (uris.isEmpty() || uris.size > 2 || uris.any { it.scheme != "content" }) { announce("Select one or two content files, 50 MiB each. Nothing was sent."); return }
            chooseShareReceiver { recipient, receiverName -> showFileReview(uris, recipient, receiverName, "${uris.size} selected files. File names and sizes are checked after you approve.") }
            return
        }
        val uri = data.data ?: return
        if (requestCode == 202) { val id = savingTransfer ?: return; savingTransfer = null; work.execute { val r = runCatching { store.transfers.exportReceived(id, uri) }; handler.post { announce(if (r.isSuccess) "File saved to selected destination" else "Unable to save; inbox copy retained") } } }
    }
    private fun chooseShareReceiver(action: (String, String) -> Unit) {
        val ids = trusts.keys().asSequence().toList()
        if (ids.isEmpty()) { announce("Pair a trusted Mac on Home before sharing. Your draft is unchanged."); return }
        val labels = ids.map { id ->
            val n = trusts.getJSONObject(id).optString("name", "Mac")
            n + if (ids.count { trusts.getJSONObject(it).optString("name") == n } > 1) " · ${id.take(6)}" else ""
        }.toTypedArray()
        AlertDialog.Builder(this).setTitle("Send to which Mac?").setItems(labels) { _, i -> action(ids[i], labels[i]) }
            .setNegativeButton("Cancel", null).showAccessible()
    }
    private fun reviewShare(intent: Intent) {
        val value = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
        val uris = if (intent.action == Intent.ACTION_SEND_MULTIPLE) intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java) ?: arrayListOf() else arrayListOf<Uri>().apply { intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)?.let { add(it) } }
        if (uris.any { it.scheme != "content" } || uris.size > 2) { announce("Share up to two Android content files, 50 MiB each. Nothing was sent."); return }
        if (uris.isEmpty() && value == null) { announce("Share contained no supported text or files"); return }
        if (uris.isEmpty() && value!!.toByteArray().size !in 1..65536) { announce("Text exceeds the 64 KiB limit. Nothing was sent."); return }
        chooseShareReceiver { recipient, receiverName ->
            if (uris.isNotEmpty()) {
                // Provider metadata is untrusted and is read only after named-recipient approval.
                val summary = "${uris.size} selected ${if (uris.size == 1) "file" else "files"}\n" +
                    uris.indices.joinToString("\n") { "File ${it + 1}" } +
                    "\nFile names and sizes are checked after you approve."
                showFileReview(uris, recipient, receiverName, summary)
            } else reviewText(value!!, recipient, receiverName)
        }
    }
    private fun reviewText(value: String, recipient: String, receiverName: String) {
        val uri = runCatching { Uri.parse(value.trim()) }.getOrNull()
        val isUrl = uri?.scheme?.lowercase() in listOf("http", "https") && !uri?.host.isNullOrBlank() && value.toByteArray().size <= 8192
        val choices = if (isUrl) arrayOf("Send to inbox", "Copy on Mac", "Open link on Mac") else arrayOf("Send to inbox", "Copy on Mac")
        AlertDialog.Builder(this).setTitle("Share with $receiverName").setItems(choices) { _, i ->
            val action = listOf("send", "copy", "open")[i]
            AlertDialog.Builder(this).setTitle("${choices[i]} · $receiverName?")
                .setMessage(value.take(2048) + if (value.length > 2048) "\nPreview shortened; all text will be sent." else "")
                .setNegativeButton("Cancel", null).setPositiveButton(if (i == 2) "Open link" else "Send") { _, _ ->
                    send(if (isUrl) "share_url" else "share_text", JSONObject().put("text", value).put("action", action), choices[i], recipient)
                }.showAccessible()
        }.setNegativeButton("Cancel", null).showAccessible()
    }
    private fun showFileReview(uris: List<Uri>, recipient: String, receiverName: String, summary: String) {
        AlertDialog.Builder(this).setTitle("Send to $receiverName?")
            .setMessage("$summary\n\nTwo files, 50 MiB each. Files are staged privately, then downloaded and verified by this named Mac. Nothing opens automatically.")
            .setNegativeButton("Cancel", null).setPositiveButton("Send files") { _, _ ->
                preparing = true; tab = "Sharing"; showTab(); announce("Preparing files for $receiverName…")
                val batchId = java.util.UUID.randomUUID().toString()
                preparation = fileWork.submit {
                    val ids = mutableListOf<String>()
                    val result = runCatching { for (uri in uris) { require(!Thread.currentThread().isInterrupted); ids.add(store.transfers.stage(uri, recipient, batchId = batchId).getString("transfer_id")) } }
                    if (result.isFailure) ids.forEach { runCatching { store.transfers.cancelLocal(it) } }
                    handler.post {
                        if (!alive) return@post
                        preparing = false; preparation = null
                        val message = if (result.isSuccess) {
                            "Files staged for $receiverName. Delivery is not confirmed yet."
                        } else when ((result.exceptionOrNull() as? BridgeFailure)?.code) {
                            "transfer_byte_capacity" -> "This phone’s transfer storage is full. Cancel a transfer or remove an inbox copy you’ve already saved, then try again."
                            "transfer_capacity", "staging_reader_capacity" -> "Wait for a current transfer to finish or cancel it, then try again."
                            else -> "Preparation stopped. Check transfer state before retrying."
                        }
                        announce(message)
                        snapshot(); updateVisible()
                    }
                }
            }.showAccessible()
    }
}
