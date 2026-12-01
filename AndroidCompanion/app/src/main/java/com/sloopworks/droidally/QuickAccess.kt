package com.sloopworks.droidally

import android.app.PendingIntent
import android.app.StatusBarManager
import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.ShortcutInfo
import android.content.pm.ShortcutManager
import android.graphics.drawable.Icon
import android.net.Uri

/** All external entry points open a foreground review. Intent extras never authorize an effect. */
object QuickAccess {
    const val OPEN_APP = "com.sloopworks.droidally.OPEN_ON_MAC"
    const val CONNECTION = "com.sloopworks.droidally.CONNECTION"
    const val TRUST = "trust_id"
    const val PACKAGE = "package_name"
    fun intent(context: Context) = Intent(context, QuickAccessActivity::class.java).setAction("com.sloopworks.droidally.QUICK_ACTIONS")
    fun open(context: Context) = context.startActivity(intent(context).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    fun appIntent(context: Context, trustId: String, packageName: String): Intent = intent(context).setAction(OPEN_APP)
        .setData(Uri.Builder().scheme("droidally").authority("open").appendPath(trustId).appendPath(packageName).build())
        .putExtra(TRUST, trustId).putExtra(PACKAGE, packageName)
    fun pinApp(context: Context, trustId: String, packageName: String, label: String): Boolean {
        require(ProtocolRules.packageName(packageName) && BridgeStore.get(context).trusted().has(trustId))
        val manager = context.getSystemService(ShortcutManager::class.java)
        if (!manager.isRequestPinShortcutSupported) return false
        val id = ProtocolRules.hash("$trustId:$packageName".toByteArray())
        val mac = BridgeStore.get(context).trusted().getJSONObject(trustId).optString("name", "Mac")
        return manager.requestPinShortcut(ShortcutInfo.Builder(context, id)
            .setShortLabel(label.take(35).ifBlank { packageName }).setLongLabel("Open $label on $mac")
            .setIcon(Icon.createWithResource(context, R.drawable.ic_bridge)).setIntent(appIntent(context, trustId, packageName)).build(), null)
    }
    fun pinWidget(context: Context): Boolean {
        val manager = context.getSystemService(AppWidgetManager::class.java)
        return manager.isRequestPinAppWidgetSupported && manager.requestPinAppWidget(ComponentName(context, BridgeWidget::class.java), null, null)
    }
    fun requestTile(context: Context, operations: Boolean, result: (String) -> Unit) {
        val component = ComponentName(context, if (operations) OperationsTileService::class.java else ConnectionTileService::class.java)
        val label = if (operations) "DroidAlly actions" else "DroidAlly connection"
        val unavailable = "Quick Settings couldn’t open. Try again or use Edit in Quick Settings to add $label."
        try {
            val manager = context.getSystemService(StatusBarManager::class.java) ?: return result(unavailable)
            manager.requestAddTileService(component, label, Icon.createWithResource(context, R.drawable.ic_bridge_status), context.mainExecutor) { code ->
                result(when (code) {
                    StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ADDED -> "Added $label to Quick Settings."
                    StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ALREADY_ADDED -> "$label is already in Quick Settings."
                    StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_NOT_ADDED -> "$label wasn’t added. You can use Edit in Quick Settings to add it."
                    StatusBarManager.TILE_ADD_REQUEST_ERROR_REQUEST_IN_PROGRESS -> "A Quick Settings tile request is already open. Finish it before trying again."
                    StatusBarManager.TILE_ADD_REQUEST_ERROR_APP_NOT_IN_FOREGROUND -> "Keep DroidAlly open and try adding $label again."
                    StatusBarManager.TILE_ADD_REQUEST_ERROR_NOT_CURRENT_USER -> "Open DroidAlly in the current Android profile to add $label."
                    StatusBarManager.TILE_ADD_REQUEST_ERROR_BAD_COMPONENT,
                    StatusBarManager.TILE_ADD_REQUEST_ERROR_MISMATCHED_PACKAGE -> "Android can’t find the $label tile for this profile. Check that DroidAlly is enabled or update the app."
                    StatusBarManager.TILE_ADD_REQUEST_ERROR_NO_STATUS_BAR_SERVICE -> unavailable
                    else -> "Android didn’t confirm whether $label was added. Check Quick Settings before trying again."
                })
            }
        } catch (_: SecurityException) {
            result("Android blocked the request to add $label. Try Edit in Quick Settings or check with your device administrator.")
        } catch (_: RuntimeException) {
            result(unavailable)
        }
    }
    fun pending(context: Context, intent: Intent, request: Int = 0) = PendingIntent.getActivity(context, request, intent,
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
    fun mainIntent(context: Context, tab: String) = Intent(context, MainActivity::class.java).setAction("com.sloopworks.droidally.$tab").putExtra("tab", tab)
}

/** Kept independent of Android so state and privacy semantics can be tested directly. */
internal object QuickAccessState {
    fun label(running: Boolean, connected: Boolean) = if (!running) "Off" else if (connected) "Connected" else "Waiting for Mac"
    fun detail(running: Boolean, connected: Boolean, mac: String, count: Int) = when {
        !running -> "Companion off · independent app video may continue"
        connected -> "$mac · $count app ${if (count == 1) "window" else "windows"}"
        else -> "Companion ready · waiting for authenticated Mac"
    }
}
