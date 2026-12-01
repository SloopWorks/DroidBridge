package com.sloopworks.droidally

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ResolveInfo
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Canvas
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** Package discovery and rendering never hold BridgeStore's pairing/command lock. */
internal class BridgePackageCatalog(private val context: Context, private val changed: (String) -> Unit) {
    data class Entry(
        val component: ComponentName,
        val label: String,
        val versionCode: Long,
        val iconHash: String
    ) {
        val packageName: String get() = component.packageName

        fun json(exported: Boolean, privateActivityName: Boolean = false) = JSONObject().apply {
            put("package_name", packageName)
            put("label", label)
            val activity = if (privateActivityName) component.className else ProtocolRules.catalogActivityName(component.className)
            if (activity != null) put("activity_name", activity)
            put("icon_sha256", iconHash)
            put("export_to_mac", exported)
            put("version_code", versionCode)
            put("launchable", true)
        }
    }

    class Snapshot(val revision: String, val entries: List<Entry>) {
        val byPackage = entries.associateBy(Entry::packageName)
        val iconComponents = entries.groupBy({ it.iconHash }, { it.component })
    }

    private data class AssetKey(
        val component: ComponentName,
        val versionCode: Long,
        val firstInstalled: Long,
        val lastUpdated: Long,
        val iconResource: Int
    )
    private data class Asset(val key: AssetKey, val entry: Entry)

    private val scanLock = Any()
    private var assets = emptyMap<String, Asset>()
    private var lastConfiguration: Configuration? = null
    @Volatile var snapshot = Snapshot("empty", emptyList())
        private set
    private val icons = object : LinkedHashMap<String, ByteArray>(128, .75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, ByteArray>?) = size > 128
    }
    private val executor = Executors.newSingleThreadScheduledExecutor { work ->
        Thread(work, "DroidAlly package catalog").apply { isDaemon = true }
    }
    private val refreshQueue: CatalogRefreshQueue = CatalogRefreshQueue(
        schedule = { work -> executor.schedule({ work() }, 250, TimeUnit.MILLISECONDS) },
        refresh = { invalidations -> refresh(invalidations) }
    )

    fun requestRefresh(packageName: String? = null) {
        refreshQueue.request(packageName)
    }

    fun refresh(invalidations: CatalogRefreshQueue.Invalidations = CatalogRefreshQueue.Invalidations()): Unit = synchronized(scanLock) {
        val pm = context.packageManager
        val configuration = Configuration(context.resources.configuration)
        val previous = assets.takeIf { configuration == lastConfiguration && !invalidations.all }.orEmpty()
        val candidates = mutableMapOf<String, ResolveInfo>()
        // Keep the familiar phone launcher icon when present. Also discover
        // apps whose only front door is an info or Android TV activity.
        for (category in listOf(Intent.CATEGORY_LAUNCHER, Intent.CATEGORY_INFO, Intent.CATEGORY_LEANBACK_LAUNCHER)) {
            val intent = Intent(Intent.ACTION_MAIN).addCategory(category)
            for (candidate in pm.queryIntentActivities(intent, PackageManager.ResolveInfoFlags.of(0))) {
                val activity = candidate.activityInfo ?: continue
                if (activity.applicationInfo.enabled && ProtocolRules.packageName(activity.packageName)) {
                    candidates.putIfAbsent(activity.packageName, candidate)
                }
            }
        }
        val activities = candidates.toSortedMap().entries.take(4096)
        val nextAssets = LinkedHashMap<String, Asset>(activities.size)
        for ((pkg, candidate) in activities) {
            val component = ComponentName(pkg, candidate.activityInfo.name)
            try {
                val installed = pm.getPackageInfo(pkg, PackageManager.PackageInfoFlags.of(0))
                val key = AssetKey(component, installed.longVersionCode, installed.firstInstallTime,
                    installed.lastUpdateTime, candidate.iconResource)
                val cached = if (pkg in invalidations.packages) null else previous[pkg]?.takeIf { it.key == key }
                nextAssets[pkg] = cached ?: run {
                    val label = ProtocolRules.catalogLabel(candidate.loadLabel(pm).toString())
                    val data = renderIcon(pm, component)
                    val hash = ProtocolRules.hash(data)
                    synchronized(icons) { icons[hash] = data }
                    Asset(key, Entry(component, label, installed.longVersionCode, hash))
                }
            } catch (_: PackageManager.NameNotFoundException) {
                // A package can vanish between the launcher query and resource lookup.
            }
        }
        if (configuration != Configuration(context.resources.configuration)) {
            requestRefresh()
            return@synchronized
        }
        assets = nextAssets
        lastConfiguration = configuration
        val entries = nextAssets.values.map(Asset::entry)
        if (snapshot.revision == "empty" || entries != snapshot.entries) {
            val encoded = JSONArray(entries.map { it.json(exported = true, privateActivityName = true) })
            val revision = ProtocolRules.hash(encoded.toString().toByteArray())
            snapshot = Snapshot(revision, entries)
            changed(revision)
        }
    }

    fun icon(hash: String): ByteArray? {
        require(hash.length == 64 && hash.all { it in '0'..'9' || it in 'a'..'f' })
        synchronized(icons) { icons[hash]?.let { return it } }
        for (component in snapshot.iconComponents[hash].orEmpty()) {
            val data = try { renderIcon(context.packageManager, component) }
            catch (_: PackageManager.NameNotFoundException) { continue }
            if (ProtocolRules.hash(data) == hash) {
                synchronized(icons) { icons[hash] = data }
                return data
            }
        }
        return null
    }

    private fun renderIcon(pm: PackageManager, component: ComponentName): ByteArray {
        val drawable = pm.getActivityIcon(component)
        val bitmap = Bitmap.createBitmap(128, 128, Bitmap.Config.ARGB_8888)
        return try {
            drawable.setBounds(0, 0, 128, 128)
            drawable.draw(Canvas(bitmap))
            ByteArrayOutputStream().use { output ->
                check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, output))
                output.toByteArray()
            }
        } finally {
            bitmap.recycle()
        }
    }
}
