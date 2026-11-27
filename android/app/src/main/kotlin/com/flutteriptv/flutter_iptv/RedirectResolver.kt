package com.flutteriptv.flutter_iptv

import android.util.Log
import okhttp3.Request
import java.net.InetSocketAddress
import java.net.Socket
import java.net.URL
import java.util.concurrent.ConcurrentHashMap

/**
 * Unified 302 redirect resolver and real stream availability prober for Android TV.
 * Uses the shared OkHttp connection pool from TvPlayerCore and thread-safe caching.
 */
object RedirectResolver {
    private const val TAG = "RedirectResolver"
    private const val MAX_REDIRECT_DEPTH = 4
    private const val SOCKET_PROBE_TIMEOUT_MS = 2500
    private const val DEFAULT_USER_AGENT = TvPlayerCore.DEFAULT_USER_AGENT

    data class ProbeResult(
        val available: Boolean,
        val resolvedUrl: String,
        val statusCode: Int = 0,
        val latencyMs: Long = 0L,
        val reason: String = ""
    )

    // 302 cache (15 minutes TTL to avoid stale auth tokens on IPTV CDNs)
    private const val CACHE_EXPIRY_MS = 15 * 60 * 1000L
    private val redirectCache = ConcurrentHashMap<String, Pair<String, Long>>()

    /**
     * Resolves real playback URL (handling 302 redirects with thread-safe cache).
     */
    fun resolveRealPlayUrl(
        url: String,
        useCache: Boolean = true,
        userAgent: String = DEFAULT_USER_AGENT
    ): String {
        val startTime = System.currentTimeMillis()
        val parsed = TvPlayerCore.parseStreamUrl(url, userAgent)
        val cleanUrl = parsed.url

        if (cleanUrl.isEmpty()) return ""

        if (!isHttpProtocol(cleanUrl)) {
            NativeLogger.d(TAG, "✓ 非HTTP协议，跳过302检查: $cleanUrl")
            return cleanUrl
        }

        if (isUdpxyUrl(cleanUrl)) {
            NativeLogger.d(TAG, "✓ 检测到udpxy URL，跳过302检查: $cleanUrl")
            return cleanUrl
        }

        if (isDirectStreamUrl(cleanUrl)) {
            NativeLogger.d(TAG, "✓ 检测到直接流媒体URL，跳过302检查: $cleanUrl")
            return cleanUrl
        }

        if (useCache) {
            val cached = redirectCache[cleanUrl]
            if (cached != null) {
                val (cachedUrl, timestamp) = cached
                if (System.currentTimeMillis() - timestamp < CACHE_EXPIRY_MS) {
                    val elapsed = System.currentTimeMillis() - startTime
                    NativeLogger.d(TAG, "✓ 使用缓存的重定向 (${elapsed}ms): $cleanUrl -> $cachedUrl")
                    return cachedUrl
                } else {
                    redirectCache.remove(cleanUrl)
                }
            }
        }

        val realUrl = resolveRedirectIterative(
            initialUrl = cleanUrl,
            startTime = startTime,
            userAgent = parsed.userAgent,
            extraHeaders = parsed.headers
        )

        if (useCache && realUrl != cleanUrl) {
            redirectCache[cleanUrl] = Pair(realUrl, System.currentTimeMillis())
        }

        return realUrl
    }

    /**
     * Performs a real availability probe on a source URL (checks HTTP status, rejects HTML error pages,
     * verifies first stream bytes or playlist header, or checks TCP connect for RTSP/RTMP),
     * and caches any resolved 302 target URL so playback can reuse it immediately.
     */
    fun probeSource(
        rawUrl: String,
        userAgent: String = DEFAULT_USER_AGENT,
        isCancelled: () -> Boolean = { false }
    ): ProbeResult {
        val startTime = System.currentTimeMillis()
        val parsed = TvPlayerCore.parseStreamUrl(rawUrl, userAgent)
        val cleanUrl = parsed.url

        if (cleanUrl.isEmpty()) {
            return ProbeResult(false, "", 0, 0L, "Empty URL")
        }

        if (isCancelled()) {
            return ProbeResult(false, cleanUrl, 0, System.currentTimeMillis() - startTime, "Cancelled")
        }

        val scheme = extractScheme(cleanUrl)
        if (scheme == "rtsp" || scheme == "rtmp") {
            return probeSocketStream(cleanUrl, scheme, startTime)
        }
        if (scheme == "udp" || scheme == "rtp" || scheme == "file" || scheme == "content") {
            return ProbeResult(true, cleanUrl, 200, System.currentTimeMillis() - startTime, "Direct non-HTTP")
        }
        if (scheme != "http" && scheme != "https") {
            return ProbeResult(false, cleanUrl, 0, System.currentTimeMillis() - startTime, "Unsupported scheme: $scheme")
        }

        var currentUrl = cleanUrl
        var depth = 0

        while (depth <= MAX_REDIRECT_DEPTH) {
            if (isCancelled()) {
                return ProbeResult(false, currentUrl, 0, System.currentTimeMillis() - startTime, "Cancelled")
            }

            val reqBuilder = Request.Builder()
                .url(currentUrl)
                .get()
                .header("User-Agent", parsed.userAgent)
                .header("Accept", "*/*")
            for ((k, v) in parsed.headers) {
                reqBuilder.header(k, v)
            }

            val call = TvPlayerCore.probeClient.newCall(reqBuilder.build())
            try {
                call.execute().use { response ->
                    val code = response.code
                    if (code in 300..399) {
                        val location = response.header("Location")
                        if (location.isNullOrBlank()) {
                            return ProbeResult(false, currentUrl, code, System.currentTimeMillis() - startTime, "Empty redirect location")
                        }
                        val nextUrl = resolveLocationUrl(currentUrl, location)
                        if (nextUrl.isEmpty()) {
                            return ProbeResult(false, currentUrl, code, System.currentTimeMillis() - startTime, "Invalid redirect URL")
                        }
                        currentUrl = nextUrl
                        depth++
                        return@use
                    }

                    val elapsed = System.currentTimeMillis() - startTime
                    if (code !in 200..299) {
                        return ProbeResult(false, currentUrl, code, elapsed, "HTTP $code")
                    }

                    val contentType = response.header("Content-Type")?.lowercase() ?: ""
                    if (contentType.contains("text/html")) {
                        return ProbeResult(false, currentUrl, code, elapsed, "HTML error page")
                    }

                    // Verify the upstream actually sends payload bytes instead of hanging after headers
                    val bodyStream = response.body?.byteStream()
                    if (bodyStream == null) {
                        return ProbeResult(false, currentUrl, code, elapsed, "Empty response body")
                    }

                    val isPlaylist = isPlaylistLike(currentUrl, contentType)
                    val bufferSize = if (isPlaylist) 1024 else 64
                    val buffer = ByteArray(bufferSize)
                    val bytesRead = bodyStream.read(buffer)
                    // Immediately abort the live stream download once first bytes arrive
                    call.cancel()

                    val totalElapsed = System.currentTimeMillis() - startTime
                    if (bytesRead <= 0) {
                        return ProbeResult(false, currentUrl, code, totalElapsed, "No stream bytes")
                    }

                    if (isPlaylist) {
                        val snippet = String(buffer, 0, bytesRead, Charsets.UTF_8).trimStart()
                        val snippetLower = snippet.lowercase()
                        if (snippetLower.startsWith("<!doctype") || snippetLower.startsWith("<html")) {
                            return ProbeResult(false, currentUrl, code, totalElapsed, "Invalid playlist HTML")
                        }
                        if (contentType.contains("mpegurl") || currentUrl.lowercase().contains(".m3u8")) {
                            if (!snippet.contains("#EXT", ignoreCase = true)) {
                                return ProbeResult(false, currentUrl, code, totalElapsed, "Missing #EXTM3U header")
                            }
                        }
                    }

                    if (currentUrl != cleanUrl) {
                        redirectCache[cleanUrl] = Pair(currentUrl, System.currentTimeMillis())
                    }
                    return ProbeResult(true, currentUrl, code, totalElapsed, "OK")
                }
            } catch (e: Exception) {
                call.cancel()
                val elapsed = System.currentTimeMillis() - startTime
                Log.d(TAG, "probeSource failed ($currentUrl): ${e.message}")
                return ProbeResult(false, currentUrl, 0, elapsed, e.message ?: "Probe exception")
            }
        }

        return ProbeResult(false, currentUrl, 0, System.currentTimeMillis() - startTime, "Too many redirects")
    }

    private fun probeSocketStream(url: String, scheme: String, startTime: Long): ProbeResult {
        return try {
            val uri = java.net.URI(url)
            val host = uri.host
            if (host.isNullOrBlank()) {
                return ProbeResult(false, url, 0, System.currentTimeMillis() - startTime, "Invalid host")
            }
            val defaultPort = if (scheme == "rtmp") 1935 else 554
            val port = if (uri.port > 0) uri.port else defaultPort
            Socket().use { socket ->
                socket.connect(InetSocketAddress(host, port), SOCKET_PROBE_TIMEOUT_MS)
            }
            ProbeResult(true, url, 200, System.currentTimeMillis() - startTime, "TCP OK")
        } catch (e: Exception) {
            ProbeResult(false, url, 0, System.currentTimeMillis() - startTime, e.message ?: "Socket failed")
        }
    }

    private fun resolveRedirectIterative(
        initialUrl: String,
        startTime: Long,
        userAgent: String,
        extraHeaders: Map<String, String>
    ): String {
        var currentUrl = initialUrl
        for (depth in 0 until MAX_REDIRECT_DEPTH) {
            if (depth > 0 && isDirectStreamUrl(currentUrl)) {
                NativeLogger.d(TAG, "✓ 第${depth}层重定向后检测到直接流媒体URL: $currentUrl")
                return currentUrl
            }

            val reqBuilder = Request.Builder()
                .url(currentUrl)
                .get()
                .header("User-Agent", userAgent)
            for ((k, v) in extraHeaders) {
                reqBuilder.header(k, v)
            }

            val call = TvPlayerCore.probeClient.newCall(reqBuilder.build())
            try {
                val connectStartTime = System.currentTimeMillis()
                call.execute().use { response ->
                    val connectTime = System.currentTimeMillis() - connectStartTime
                    val code = response.code
                    NativeLogger.d(TAG, "第${depth + 1}层 HTTP响应码: $code")

                    if (code == 403) {
                        NativeLogger.w(TAG, "收到403 Forbidden，可能User-Agent被拒绝")
                    }

                    if (code in 300..399) {
                        val location = response.header("Location")
                        if (!location.isNullOrBlank()) {
                            val nextUrl = resolveLocationUrl(currentUrl, location)
                            if (nextUrl.isNotEmpty()) {
                                val elapsed = System.currentTimeMillis() - startTime
                                NativeLogger.d(TAG, "✓ 第${depth + 1}层重定向 (${connectTime}ms, 累计:${elapsed}ms) -> $nextUrl")
                                currentUrl = nextUrl
                                return@use
                            }
                        }
                    }

                    call.cancel()
                    val totalTime = System.currentTimeMillis() - startTime
                    NativeLogger.d(TAG, "✓ 第${depth + 1}层无重定向 (累计:${totalTime}ms)，响应码: $code，最终URL: $currentUrl")
                    return currentUrl
                }
            } catch (e: Exception) {
                call.cancel()
                val totalTime = System.currentTimeMillis() - startTime
                NativeLogger.e(TAG, "✗ 第${depth + 1}层解析失败 (${totalTime}ms): ${e.message}", e)
                return currentUrl
            }
        }

        NativeLogger.w(TAG, "⚠ 达到最大重定向深度($MAX_REDIRECT_DEPTH)，停止解析: $currentUrl")
        return currentUrl
    }

    private fun resolveLocationUrl(baseUrl: String, location: String): String {
        return try {
            URL(URL(baseUrl), location.trim()).toString()
        } catch (_: Exception) {
            location.trim()
        }
    }

    private fun extractScheme(url: String): String {
        val idx = url.indexOf("://")
        return if (idx > 0) url.substring(0, idx).lowercase() else ""
    }

    private fun isHttpProtocol(url: String): Boolean {
        val scheme = extractScheme(url)
        return scheme == "http" || scheme == "https"
    }

    private fun isUdpxyUrl(url: String): Boolean {
        return try {
            val path = URL(url).path
            val udpxyRegex = Regex("^/(rtp|udp)/\\d{1,3}(\\.\\d{1,3}){3}:\\d+$", RegexOption.IGNORE_CASE)
            udpxyRegex.matches(path)
        } catch (_: Exception) {
            false
        }
    }

    private fun isPlaylistLike(url: String, contentType: String): Boolean {
        if (contentType.contains("mpegurl") || contentType.contains("dash+xml") || contentType.contains("text/")) {
            return true
        }
        return try {
            val path = URL(url).path.lowercase()
            path.endsWith(".m3u8") || path.endsWith(".m3u") || path.endsWith(".mpd")
        } catch (_: Exception) {
            false
        }
    }

    private fun isDirectStreamUrl(url: String): Boolean {
        return try {
            val path = URL(url).path.lowercase()
            val streamExtensions = listOf(
                ".m3u8", ".m3u", ".ts", ".flv", ".mp4", ".mkv",
                ".avi", ".mov", ".wmv", ".mpd", ".f4m", ".ism", ".webm"
            )
            streamExtensions.any { path.endsWith(it) }
        } catch (_: Exception) {
            false
        }
    }

    fun clearCache(url: String) {
        val cleanUrl = TvPlayerCore.parseStreamUrl(url).url
        redirectCache.remove(cleanUrl)
        redirectCache.remove(url)
        NativeLogger.d(TAG, "清除缓存: $cleanUrl")
    }

    fun clearAllCache() {
        redirectCache.clear()
        NativeLogger.d(TAG, "清除所有重定向缓存")
    }

    fun clearExpiredCache() {
        val now = System.currentTimeMillis()
        val iterator = redirectCache.entries.iterator()
        while (iterator.hasNext()) {
            val entry = iterator.next()
            if (now - entry.value.second >= CACHE_EXPIRY_MS) {
                iterator.remove()
            }
        }
    }

    fun getCacheStats(): Map<String, Any> {
        return mapOf(
            "total" to redirectCache.size,
            "entries" to redirectCache.map { (url, pair) ->
                val (realUrl, timestamp) = pair
                val age = (System.currentTimeMillis() - timestamp) / 1000 / 60
                mapOf(
                    "url" to url,
                    "realUrl" to realUrl,
                    "age" to "${age}分钟"
                )
            }
        )
    }
}
