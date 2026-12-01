package com.sloopworks.droidally

/** Keeps one scheduled scan and one bounded set of package changes during a scan. */
internal class CatalogRefreshQueue(
    private val schedule: (() -> Unit) -> Unit,
    private val refresh: (Invalidations) -> Unit
) {
    data class Invalidations(val packages: Set<String> = emptySet(), val all: Boolean = false)

    private var scheduled = false
    private var requested = false
    private var invalidateAll = false
    private val packages = mutableSetOf<String>()

    @Synchronized fun request(packageName: String? = null) {
        requested = true
        if (packageName != null && !invalidateAll) {
            packages.add(packageName)
            if (packages.size > 4096) {
                invalidateAll = true
                packages.clear()
            }
        }
        if (!scheduled) {
            scheduled = true
            schedule(::run)
        }
    }

    private fun run() {
        val invalidations = synchronized(this) {
            Invalidations(packages.toSet(), invalidateAll).also {
                requested = false
                invalidateAll = false
                packages.clear()
            }
        }
        try {
            refresh(invalidations)
        } finally {
            synchronized(this) {
                if (requested) schedule(::run)
                else scheduled = false
            }
        }
    }
}
