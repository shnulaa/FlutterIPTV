package com.flutteriptv.flutter_iptv

import android.util.Log
import java.util.concurrent.Callable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorCompletionService
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.ThreadFactory
import java.util.concurrent.atomic.AtomicInteger

/**
 * Tracks per-channel preferred working source indices and short-term cooldowns for failed sources,
 * and provides concurrent source probing with early exit and cancellation support.
 */
object SourceHealthStore {
    private const val TAG = "SourceHealthStore"
    private const val FAILED_COOLDOWN_MS = 90_000L
    private const val MAX_PARALLEL_PROBES = 3

    private val preferredSourceByChannel = ConcurrentHashMap<String, Int>()
    private val failedSourceTimestamps = ConcurrentHashMap<String, Long>()

    private val threadCounter = AtomicInteger(1)
    val backgroundExecutor: ExecutorService = Executors.newCachedThreadPool(
        ThreadFactory { runnable ->
            Thread(runnable, "tv-player-io-${threadCounter.getAndIncrement()}").apply {
                isDaemon = true
            }
        }
    )

    private val probeExecutor: ExecutorService = Executors.newFixedThreadPool(
        MAX_PARALLEL_PROBES,
        ThreadFactory { runnable ->
            Thread(runnable, "tv-source-probe-${threadCounter.getAndIncrement()}").apply {
                isDaemon = true
            }
        }
    )

    private fun normalizeUrlKey(url: String): String {
        return TvPlayerCore.parseStreamUrl(url).url
    }

    fun markSuccess(channelKey: String, sourceIndex: Int, url: String) {
        if (channelKey.isNotEmpty() && sourceIndex >= 0) {
            preferredSourceByChannel[channelKey] = sourceIndex
        }
        val key = normalizeUrlKey(url)
        if (key.isNotEmpty()) {
            failedSourceTimestamps.remove(key)
        }
    }

    fun markFailed(url: String) {
        val key = normalizeUrlKey(url)
        if (key.isNotEmpty()) {
            failedSourceTimestamps[key] = System.currentTimeMillis()
            RedirectResolver.clearCache(key)
        }
    }

    fun isInCooldown(url: String): Boolean {
        val key = normalizeUrlKey(url)
        val failedAt = failedSourceTimestamps[key] ?: return false
        if (System.currentTimeMillis() - failedAt < FAILED_COOLDOWN_MS) {
            return true
        }
        failedSourceTimestamps.remove(key)
        return false
    }

    /**
     * Picks the best starting source index for a channel:
     * 1. Explicit requestedIndex > 0 if valid
     * 2. Previously confirmed working source if not in failure cooldown
     * 3. First source not in failure cooldown
     * 4. Fallback to 0
     */
    fun getInitialSourceIndex(
        channelKey: String,
        sources: List<String>,
        requestedIndex: Int = 0
    ): Int {
        if (sources.isEmpty()) return 0
        if (requestedIndex in 1 until sources.size) {
            return requestedIndex
        }

        val preferred = preferredSourceByChannel[channelKey]
        if (preferred != null && preferred in sources.indices && !isInCooldown(sources[preferred])) {
            return preferred
        }

        val firstHealthy = sources.indices.firstOrNull { !isInCooldown(sources[it]) }
        return firstHealthy ?: 0
    }

    /**
     * Builds a circular candidate list wrapping around all sources (excluding [excludeIndexes]),
     * prioritizing sources that are not in recent failure cooldown.
     */
    fun buildCandidateOrder(
        sources: List<String>,
        currentIndex: Int,
        direction: Int = 1,
        excludeIndexes: Set<Int> = emptySet()
    ): List<Int> {
        val n = sources.size
        if (n <= 1) return emptyList()

        val step = if (direction >= 0) 1 else -1
        val healthy = mutableListOf<Int>()
        val cooledDown = mutableListOf<Int>()

        var idx = (currentIndex + step + n) % n
        var visited = 0
        while (visited < n) {
            if (idx !in excludeIndexes) {
                if (isInCooldown(sources[idx])) {
                    cooledDown.add(idx)
                } else {
                    healthy.add(idx)
                }
            }
            idx = (idx + step + n) % n
            visited++
        }

        return healthy + cooledDown
    }

    /**
     * Probes candidate sources concurrently (up to 3 in-flight at once) and returns
     * the first confirmed available source as soon as it responds.
     */
    fun findFirstAvailableSource(
        sources: List<String>,
        candidates: List<Int>,
        userAgent: String,
        isCancelled: () -> Boolean,
        onChecking: ((Int) -> Unit)? = null
    ): Pair<Int, RedirectResolver.ProbeResult>? {
        if (candidates.isEmpty() || isCancelled()) return null

        val completionService = ExecutorCompletionService<Pair<Int, RedirectResolver.ProbeResult>>(probeExecutor)
        val pendingFutures = mutableListOf<Future<Pair<Int, RedirectResolver.ProbeResult>>>()
        var nextSubmitPos = 0
        var inFlight = 0

        fun submitNext() {
            if (nextSubmitPos >= candidates.size || isCancelled()) return
            val candidateIndex = candidates[nextSubmitPos++]
            onChecking?.invoke(candidateIndex)
            val future = completionService.submit(Callable {
                val result = RedirectResolver.probeSource(
                    rawUrl = sources[candidateIndex],
                    userAgent = userAgent,
                    isCancelled = isCancelled
                )
                candidateIndex to result
            })
            pendingFutures.add(future)
            inFlight++
        }

        try {
            val initialBatch = minOf(MAX_PARALLEL_PROBES, candidates.size)
            for (i in 0 until initialBatch) {
                submitNext()
            }

            while (inFlight > 0) {
                if (isCancelled()) return null
                val completed = completionService.take()
                inFlight--
                val (idx, result) = try {
                    completed.get()
                } catch (e: Exception) {
                    Log.d(TAG, "Probe task failed: ${e.message}")
                    submitNext()
                    continue
                }

                if (isCancelled()) return null

                if (result.available) {
                    NativeLogger.i(
                        TAG,
                        "✓ 并发探活命中源 ${idx + 1}/${sources.size} (${result.latencyMs}ms): ${result.resolvedUrl}"
                    )
                    return idx to result
                } else {
                    markFailed(sources[idx])
                    NativeLogger.d(
                        TAG,
                        "✗ 源 ${idx + 1}/${sources.size} 探活失败 (${result.reason}, ${result.latencyMs}ms)"
                    )
                    submitNext()
                }
            }
            return null
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            return null
        } finally {
            for (f in pendingFutures) {
                if (!f.isDone) {
                    f.cancel(true)
                }
            }
        }
    }
}
