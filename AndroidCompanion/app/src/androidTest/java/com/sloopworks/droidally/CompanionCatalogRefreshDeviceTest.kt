package com.sloopworks.droidally

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class CompanionCatalogRefreshDeviceTest {
    @Test fun publishedPackageRowsAndIconBytesStayStableAcrossUnchangedScans() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val revisions = mutableListOf<String>()
        val catalog = BridgePackageCatalog(context) { revisions.add(it) }
        catalog.refresh()
        val first = catalog.snapshot
        assertTrue(first.entries.isNotEmpty())
        val settings = first.byPackage.getValue("com.android.settings")
        val icon = catalog.icon(settings.iconHash)
        assertNotNull(icon)
        assertEquals(settings.iconHash, ProtocolRules.hash(icon!!))
        catalog.refresh()
        catalog.refresh(CatalogRefreshQueue.Invalidations(setOf("com.android.settings")))
        assertEquals(listOf(first.revision), revisions)
        assertTrue(first === catalog.snapshot)
        val missing = "a".repeat(64)
        if (missing !in first.iconComponents) assertNull(catalog.icon(missing))
    }

    @Test fun catalogRowsCarryTheSameGenerationAndAreIndependentOfCallerMutation() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val store = BridgeStore.get(context)
        store.refreshCatalog()
        val (revision, first) = store.catalogLocal(since = "")
        assertNotNull(first)
        val firstLabel = first!!.getJSONObject(0).getString("label")
        first.getJSONObject(0).put("label", "caller-owned mutation")
        assertEquals(firstLabel, store.catalogLocal().getJSONObject(0).getString("label"))
        assertEquals(revision to null, store.catalogLocal(since = revision))
    }
}
