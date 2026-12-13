package com.flutteriptv.flutter_iptv

import android.util.Log
import androidx.media3.common.MimeTypes
import okhttp3.Request
import okhttp3.Response
import java.net.InetSocketAddress
import java.net.Socket
import java.net.URL
import java.util.concurrent.ConcurrentHashMap

/**
 * Unified 302 redirect resolver, stream MIME type detector, and real stream availability prober
 * for Android TV. Uses the shared OkHttp connection pool from TvPlayerCore and thread-safe caching.
 */
object RedirectResolver {
    private const val TAG = "RedirectResolver"
    private const val MAX_REDIRECT_DEPTH = 4
    private const val SOCKET_PROBE_TIMEOUT_MS = 2500
    private const val DEFAULT_USER_AGENT = TvPlayerCore.DEFAULT_USER_AGENT

    data class ResolvedStream(
        val url: String,
        val mimeType: String? = null
    )

    data class ProbeResult(
        val available: Boolean,
        val resolvedUrl: String,
        val statusCode: Int = 0,
        val latencyMs: Long = 0L,
        val reason: String = "",
        val mimeType: String? = null
    )

    private data class CacheEntry(
        val url: String,
        val mimeType: String?,
        val timestamp: Long
    )

    // 302 & MIME cache (15 minutes TTL to avoid stale auth tokens on IPTV CDNs)
    private const val CACHE_EXPIRY_MS = 15 * 60 * 1000L
    private val redirectCache = ConcurrentHashMap<String, CacheEntry>()

    /**
     * Resolves real playback URL (handling 302 redirects) and detects stream MIME type
     * (e.g. extensionless HLS/DASH URLs returning Content-Type: application/x-mpegURL or #EXTM3U).
     */
    fun resolveStream(
        url: String,
        useCache: Boolean = true,
        userAgent: String = DEFAULT_USER_AGENT
    ): ResolvedStream {
        val startTime = System.currentTimeMillis()
        val parsed = TvPlayerCore.parseStreamUrl(url, userAgent)
        val cleanUrl = parsed.url

        if (cleanUrl.isEmpty()) return ResolvedStream("")

        if (!isHttpProtocol(cleanUrl)) {
            NativeLogger.d(TAG, "✓ 非HTTP协议，跳过302检查: $cleanUrl")
            return ResolvedStream(cleanUrl, detectMimeTypeFromUrl(cleanUrl))
        }

        if (isUdpxyUrl(cleanUrl)) {
            NativeLogger.d(TAG, "✓ 检测到udpxy URL，跳过302检查: $cleanUrl")
            return ResolvedStream(cleanUrl, null)
        }

        if (isDirectStreamUrl(cleanUrl)) {
            val mimeType = detectMimeTypeFromUrl(cleanUrl)
            NativeLogger.d(TAG, "✓ 检测到直接流媒体URL，跳过302检查: $cleanUrl (mime=${mimeType ?: "auto"})")
            return ResolvedStream(cleanUrl, mimeType)
        }

        if (useCache) {
            val cached = redirectCache[cleanUrl]
            if (cached != null) {
                if (System.currentTimeMillis() - cached.timestamp < CACHE_EXPIRY_MS) {
                    val elapsed = System.currentTimeMillis() - startTime
                    NativeLogger.d(
                        TAG,
                        "✓ 使用缓存解析 (${elapsed}ms): $cleanUrl -> ${cached.url} (mime=${cached.mimeType ?: "auto"})"
                    )
                    return ResolvedStream(cached.url, cached.mimeType)
                } else {
                    redirectCache.remove(cleanUrl)
                }
            }
        }

        val resolved = resolveRedirectIterative(
            initialUrl = cleanUrl,
            startTime = startTime,
            userAgent = parsed.userAgent,
            extraHeaders = parsed.headers
        )

        if (useCache && (resolved.url != cleanUrl || resolved.mimeType != null)) {
            redirectCache[cleanUrl] = CacheEntry(
                url = resolved.url,
                mimeType = resolved.mimeType,
                timestamp = System.currentTimeMillis()
            )
        }

        return resolved
    }

    /**
     * Resolves real playback URL (handling 302 redirects with thread-safe cache).
     */
    fun resolveRealPlayUrl(
        url: String,
        useCache: Boolean = true,
        userAgent: String = DEFAULT_USER_AGENT
    ): String {
        return resolveStream(url, useCache, userAgent).url
    }

    /**
     * Caches a MIME type discovered via playback fallback so subsequent zaps start directly with it.
     */
    fun cacheDetectedMimeType(originalUrl: String, resolvedUrl: String, mimeType: String) {
        val cleanOrig = TvPlayerCore.parseStreamUrl(originalUrl).url
        val cleanResolved = TvPlayerCore.parseStreamUrl(resolvedUrl).url.ifEmpty { cleanOrig }
        if (cleanOrig.isEmpty() || mimeType.isBlank()) return
        redirectCache[cleanOrig] = CacheEntry(
            url = cleanResolved,
            mimeType = mimeType,
            timestamp = System.currentTimeMillis()
        )
        NativeLogger.d(TAG, "✓ 缓存流MIME类型: $cleanOrig -> $mimeType")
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
        if (scheme == "rtsp" || scheme == "rtsps" || scheme == "rtmp" || scheme == "rtmps") {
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

                    val headerMime = detectMimeTypeFromContentType(contentType) ?: detectMimeTypeFromUrl(currentUrl)
                    val shouldInspectBody = headerMime != null ||
                        isPlaylistLike(currentUrl, contentType) ||
                        isAmbiguousContentType(contentType)
                    val bufferSize = if (shouldInspectBody) 512 else 64
                    val buffer = ByteArray(bufferSize)
                    val bytesRead = bodyStream.read(buffer)
                    // Immediately abort the live stream download once first bytes arrive
                    call.cancel()

                    val totalElapsed = System.currentTimeMillis() - startTime
                    if (bytesRead <= 0) {
                        return ProbeResult(false, currentUrl, code, totalElapsed, "No stream bytes")
                    }

                    var detectedMime = headerMime
                    if (shouldInspectBody) {
                        val isExpectedM3u8 = detectedMime == MimeTypes.APPLICATION_M3U8 ||
                            contentType.contains("mpegurl") ||
                            currentUrl.lowercase().contains(".m3u8")
                        val snippet = decodeTextHead(buffer, bytesRead)
                        if (snippet != null) {
                            val snippetLower = snippet.lowercase()
                            if (snippetLower.startsWith("<!doctype") || snippetLower.startsWith("<html")) {
                                return ProbeResult(false, currentUrl, code, totalElapsed, "Invalid playlist HTML")
                            }
                            if (detectedMime == null) {
                                detectedMime = detectMimeTypeFromBody(snippet)
                            }
                            if (isExpectedM3u8 && !snippet.contains("#EXT", ignoreCase = true)) {
                                return ProbeResult(false, currentUrl, code, totalElapsed, "Missing #EXTM3U header")
                            }
                        } else if (isExpectedM3u8) {
                            return ProbeResult(false, currentUrl, code, totalElapsed, "Missing #EXTM3U header")
                        }
                    }

                    if (currentUrl != cleanUrl || detectedMime != null) {
                        redirectCache[cleanUrl] = CacheEntry(
                            url = currentUrl,
                            mimeType = detectedMime,
                            timestamp = System.currentTimeMillis()
                        )
                    }
                    return ProbeResult(true, currentUrl, code, totalElapsed, "OK", detectedMime)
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

    fun isSocketStreamProtocol(url: String): Boolean {
        val scheme = extractScheme(TvPlayerCore.parseStreamUrl(url).url)
        return scheme == "rtsp" || scheme == "rtsps" || scheme == "rtmp" || scheme == "rtmps"
    }

    fun checkSocketReachable(
        rawUrl: String,
        timeoutMs: Int = SOCKET_PROBE_TIMEOUT_MS
    ): ProbeResult {
        val startTime = System.currentTimeMillis()
        val cleanUrl = TvPlayerCore.parseStreamUrl(rawUrl).url
        if (cleanUrl.isEmpty()) {
            return ProbeResult(false, "", 0, 0L, "Empty URL")
        }
        val scheme = extractScheme(cleanUrl)
        return probeSocketStream(cleanUrl, scheme, startTime, timeoutMs)
    }

    private fun extractSocketHostPort(url: String, scheme: String): Pair<String, Int>? {
        val defaultPort = when (scheme) {
            "rtmp" -> 1935
            "rtmps" -> 443
            "rtsps" -> 322
            else -> 554
        }
        try {
            val uri = java.net.URI(url)
            val host = uri.host
            if (!host.isNullOrBlank()) {
                val port = if (uri.port > 0) uri.port else defaultPort
                return host to port
            }
        } catch (_: Exception) {
        }

        val schemeIdx = url.indexOf("://")
        if (schemeIdx < 0) return null
        val afterScheme = url.substring(schemeIdx + 3)
        val authority = afterScheme.substringBefore('/').substringBefore('?').substringBefore('#')
        if (authority.isEmpty()) return null
        val hostPort = authority.substringAfterLast('@')
        if (hostPort.isEmpty()) return null

        return if (hostPort.startsWith("[")) {
            val closeIdx = hostPort.indexOf(']')
            if (closeIdx <= 1) return null
            val host = hostPort.substring(1, closeIdx)
            val port = if (closeIdx + 1 < hostPort.length && hostPort[closeIdx + 1] == ':') {
                hostPort.substring(closeIdx + 2).toIntOrNull()?.takeIf { it > 0 } ?: defaultPort
            } else {
                defaultPort
            }
            host to port
        } else {
            val colonIdx = hostPort.lastIndexOf(':')
            if (colonIdx > 0) {
                val parsedPort = hostPort.substring(colonIdx + 1).toIntOrNull()
                if (parsedPort != null && parsedPort > 0) {
                    hostPort.substring(0, colonIdx) to parsedPort
                } else {
                    hostPort to defaultPort
                }
            } else {
                hostPort to defaultPort
            }
        }
    }

    private fun probeSocketStream(
        url: String,
        scheme: String,
        startTime: Long,
        timeoutMs: Int = SOCKET_PROBE_TIMEOUT_MS
    ): ProbeResult {
        return try {
            val endpoint = extractSocketHostPort(url, scheme)
                ?: return ProbeResult(false, url, 0, System.currentTimeMillis() - startTime, "Invalid host")
            val (host, port) = endpoint
            Socket().use { socket ->
                socket.connect(InetSocketAddress(host, port), timeoutMs)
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
    ): ResolvedStream {
        var currentUrl = initialUrl
        for (depth in 0 until MAX_REDIRECT_DEPTH) {
            if (depth > 0 && isDirectStreamUrl(currentUrl)) {
                val urlMime = detectMimeTypeFromUrl(currentUrl)
                NativeLogger.d(TAG, "✓ 第${depth}层重定向后检测到直接流媒体URL: $currentUrl (mime=${urlMime ?: "auto"})")
                return ResolvedStream(currentUrl, urlMime)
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

                    var detectedMime = detectMimeTypeFromUrl(currentUrl)
                    if (code in 200..299 && detectedMime == null) {
                        val contentType = response.header("Content-Type")
                        detectedMime = detectMimeTypeFromContentType(contentType)
                        if (detectedMime == null && isAmbiguousContentType(contentType)) {
                            detectedMime = peekMimeTypeFromBody(response)
                        }
                    }

                    call.cancel()
                    val totalTime = System.currentTimeMillis() - startTime
                    NativeLogger.d(
                        TAG,
                        "✓ 第${depth + 1}层无重定向 (累计:${totalTime}ms)，响应码: $code，MIME: ${detectedMime ?: "auto"}，最终URL: $currentUrl"
                    )
                    return ResolvedStream(currentUrl, detectedMime)
                }
            } catch (e: Exception) {
                call.cancel()
                val totalTime = System.currentTimeMillis() - startTime
                NativeLogger.e(TAG, "✗ 第${depth + 1}层解析失败 (${totalTime}ms): ${e.message}", e)
                return ResolvedStream(currentUrl, detectMimeTypeFromUrl(currentUrl))
            }
        }

        NativeLogger.w(TAG, "⚠ 达到最大重定向深度($MAX_REDIRECT_DEPTH)，停止解析: $currentUrl")
        return ResolvedStream(currentUrl, detectMimeTypeFromUrl(currentUrl))
    }

    fun detectMimeTypeFromUrl(url: String): String? {
        return try {
            val path = URL(url).path.lowercase()
            when {
                path.endsWith(".m3u8") -> MimeTypes.APPLICATION_M3U8
                path.endsWith(".mpd") -> MimeTypes.APPLICATION_MPD
                else -> null
            }
        } catch (_: Exception) {
            null
        }
    }

    fun detectMimeTypeFromContentType(contentType: String?): String? {
        if (contentType.isNullOrBlank()) return null
        val normalized = contentType.substringBefore(';').trim().lowercase()
        return when {
            normalized == "application/x-mpegurl" ||
                normalized == "application/vnd.apple.mpegurl" ||
                normalized == "application/vnd.apple.mpegurl.audio" ||
                normalized == "audio/mpegurl" ||
                normalized == "audio/x-mpegurl" ||
                normalized.contains("mpegurl") -> MimeTypes.APPLICATION_M3U8
            normalized == "application/dash+xml" ||
                normalized.contains("dash+xml") -> MimeTypes.APPLICATION_MPD
            else -> null
        }
    }

    fun detectMimeTypeFromBody(snippet: String?): String? {
        if (snippet.isNullOrBlank()) return null
        val head = snippet.trimStart('\uFEFF', ' ', '\t', '\r', '\n').take(256)
        return when {
            head.startsWith("#EXTM3U", ignoreCase = true) -> MimeTypes.APPLICATION_M3U8
            head.contains("<MPD", ignoreCase = true) -> MimeTypes.APPLICATION_MPD
            else -> null
        }
    }

    private fun isAmbiguousContentType(contentType: String?): Boolean {
        if (contentType.isNullOrBlank()) return true
        val normalized = contentType.substringBefore(';').trim().lowercase()
        if (normalized.startsWith("video/") || normalized.startsWith("audio/")) {
            return false
        }
        if (normalized.contains("text/html")) {
            return false
        }
        return normalized == "application/octet-stream" ||
            normalized == "binary/octet-stream" ||
            normalized == "text/plain" ||
            normalized == "text/xml" ||
            normalized == "application/xml" ||
            normalized.startsWith("text/") ||
            normalized.startsWith("application/")
    }

    private fun peekMimeTypeFromBody(response: Response): String? {
        return try {
            val stream = response.body?.byteStream() ?: return null
            val buffer = ByteArray(512)
            val bytesRead = stream.read(buffer)
            if (bytesRead <= 0) return null
            val snippet = decodeTextHead(buffer, bytesRead) ?: return null
            detectMimeTypeFromBody(snippet)
        } catch (_: Exception) {
            null
        }
    }

    /**
     * Decodes text header only if the first non-whitespace byte looks like a playlist/XML/HTML
     * marker (`#` or `<`), skipping binary media payloads (MPEG-TS 0x47, FLV, MP4) immediately.
     */
    private fun decodeTextHead(buffer: ByteArray, bytesRead: Int): String? {
        var idx = 0
        if (bytesRead >= 3 &&
            (buffer[0].toInt() and 0xFF) == 0xEF &&
            (buffer[1].toInt() and 0xFF) == 0xBB &&
            (buffer[2].toInt() and 0xFF) == 0xBF
        ) {
            idx = 3
        }
        while (idx < bytesRead) {
            val b = buffer[idx].toInt() and 0xFF
            if (b == ' '.code || b == '\t'.code || b == '\r'.code || b == '\n'.code) {
                idx++
            } else {
                break
            }
        }
        if (idx >= bytesRead) return null
        val firstChar = buffer[idx].toInt() and 0xFF
        if (firstChar != '#'.code && firstChar != '<'.code) {
            return null
        }
        return String(buffer, idx, bytesRead - idx, Charsets.UTF_8)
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
            if (now - entry.value.timestamp >= CACHE_EXPIRY_MS) {
                iterator.remove()
            }
        }
    }

    fun getCacheStats(): Map<String, Any> {
        return mapOf(
            "total" to redirectCache.size,
            "entries" to redirectCache.map { (url, entry) ->
                val age = (System.currentTimeMillis() - entry.timestamp) / 1000 / 60
                mapOf(
                    "url" to url,
                    "realUrl" to entry.url,
                    "mimeType" to (entry.mimeType ?: "auto"),
                    "age" to "${age}分钟"
                )
            }
        )
    }
}
