package com.sloopworks.droidally

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CatalogRefreshQueueTest {
    @Test fun packageBurstHasOneScanAndOneSuccessor() {
        val pending = ArrayDeque<() -> Unit>()
        val scans = mutableListOf<CatalogRefreshQueue.Invalidations>()
        lateinit var queue: CatalogRefreshQueue
        queue = CatalogRefreshQueue({ pending.addLast(it) }) { invalidations ->
            scans.add(invalidations)
            if (scans.size == 1) {
                repeat(10_000) { queue.request("dev.fixture.changed") }
                queue.request("dev.fixture.added")
                // A new scan is scheduled only after the current scan returns.
                assertTrue(pending.isEmpty())
            }
        }

        repeat(10_000) { queue.request("dev.fixture.updated") }
        assertEquals(1, pending.size)
        pending.removeFirst().invoke()
        assertEquals(1, pending.size)
        pending.removeFirst().invoke()
        assertTrue(pending.isEmpty())
        assertEquals(listOf(setOf("dev.fixture.updated"), setOf("dev.fixture.changed", "dev.fixture.added")),
            scans.map { it.packages })
        assertFalse(scans.any { it.all })
    }

    @Test fun oversizeBurstInvalidatesAllAndClearsItsBound() {
        val pending = ArrayDeque<() -> Unit>()
        val scans = mutableListOf<CatalogRefreshQueue.Invalidations>()
        val queue = CatalogRefreshQueue({ pending.addLast(it) }, scans::add)
        repeat(10_000) { queue.request("dev.fixture.app$it") }
        assertEquals(1, pending.size)
        pending.removeFirst().invoke()
        assertTrue(scans.single().all)
        assertTrue(scans.single().packages.isEmpty())
        queue.request("dev.fixture.next")
        pending.removeFirst().invoke()
        assertEquals(CatalogRefreshQueue.Invalidations(setOf("dev.fixture.next")), scans.last())
    }

    @Test fun failedScanDoesNotDropPackageChangesRequestedDuringIt() {
        val pending = ArrayDeque<() -> Unit>()
        lateinit var queue: CatalogRefreshQueue
        var last: CatalogRefreshQueue.Invalidations? = null
        queue = CatalogRefreshQueue({ pending.addLast(it) }) { scan ->
            if ("dev.fixture.failure" in scan.packages) {
                queue.request("dev.fixture.next")
                error("fixture failed")
            }
            last = scan
        }
        queue.request("dev.fixture.failure")
        assertTrue(runCatching { pending.removeFirst().invoke() }.isFailure)
        pending.removeFirst().invoke()
        assertEquals(CatalogRefreshQueue.Invalidations(setOf("dev.fixture.next")), last)
        assertTrue(pending.isEmpty())
    }
}
