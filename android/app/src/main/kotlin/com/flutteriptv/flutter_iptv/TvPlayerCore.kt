package com.flutteriptv.flutter_iptv

import android.content.Context
import android.media.audiofx.LoudnessEnhancer
import android.util.Log
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.DefaultLivePlaybackSpeedControl
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import androidx.media3.exoplayer.mediacodec.MediaCodecUtil
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import okhttp3.ConnectionPool
import okhttp3.OkHttpClient
import java.net.URLDecoder
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.util.concurrent.TimeUnit
import javax.net.ssl.HostnameVerifier
import javax.net.ssl.SSLContext
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager
import kotlin.math.pow

/**
 * Shared Media3 ExoPlayer factory, OkHttp connection pool, decoding strategy,
 * and LoudnessEnhancer volume boost controller for Android TV players.
 */
object TvPlayerCore {
    private const val TAG = "TvPlayerCore"
    const val DEFAULT_USER_AGENT = "Wget/1.21.3"

    data class ParsedStreamUrl(
        val url: String,
        val userAgent: String,
        val headers: Map<String, String>
    )

    private val trustAllManager = object : X509TrustManager {
        override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) {}
        override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) {}
        override fun getAcceptedIssuers(): Array<X509Certificate> = arrayOf()
    }

    private val trustAllHostnames = HostnameVerifier { _, _ -> true }

    private val sslContext: SSLContext by lazy {
        SSLContext.getInstance("TLS").apply {
            init(null, arrayOf<TrustManager>(trustAllManager), SecureRandom())
        }
    }

    /**
     * Shared OkHttpClient for media playback with Keep-Alive connection pool
     * and IPTV-compatible SSL handling (supports IP+HTTPS and self-signed certs).
     */
    val playbackClient: OkHttpClient by lazy {
        OkHttpClient.Builder()
            .sslSocketFactory(sslContext.socketFactory, trustAllManager)
            .hostnameVerifier(trustAllHostnames)
            .connectionPool(ConnectionPool(12, 5, TimeUnit.MINUTES))
            .connectTimeout(6, TimeUnit.SECONDS)
            .readTimeout(10, TimeUnit.SECONDS)
            .writeTimeout(6, TimeUnit.SECONDS)
            .followRedirects(true)
            .followSslRedirects(true)
            .retryOnConnectionFailure(true)
            .build()
    }

    /**
     * Derived OkHttpClient for fast source probing & manual redirect resolution.
     * Shares connection pool and dispatcher with playbackClient.
     */
    val probeClient: OkHttpClient by lazy {
        playbackClient.newBuilder()
            .connectTimeout(2500, TimeUnit.MILLISECONDS)
            .readTimeout(2500, TimeUnit.MILLISECONDS)
            .writeTimeout(2500, TimeUnit.MILLISECONDS)
            .followRedirects(false)
            .followSslRedirects(false)
            .retryOnConnectionFailure(false)
            .build()
    }

    /**
     * Derived OkHttpClient for channel logos in native UI.
     */
    val logoClient: OkHttpClient by lazy {
        playbackClient.newBuilder()
            .connectTimeout(3, TimeUnit.SECONDS)
            .readTimeout(4, TimeUnit.SECONDS)
            .build()
    }

    /**
     * Strips `$label` comments and parses optional IPTV pipe headers (`url|Referer=...&User-Agent=...`).
     */
    fun parseStreamUrl(rawUrl: String, defaultUserAgent: String = DEFAULT_USER_AGENT): ParsedStreamUrl {
        val withoutLabel = rawUrl.split('$').firstOrNull()?.trim() ?: rawUrl.trim()
        val pipeIndex = withoutLabel.indexOf('|')
        if (pipeIndex <= 0 || pipeIndex >= withoutLabel.length - 1) {
            return ParsedStreamUrl(withoutLabel, defaultUserAgent, emptyMap())
        }

        val headerPart = withoutLabel.substring(pipeIndex + 1)
        if (!headerPart.contains('=')) {
            return ParsedStreamUrl(withoutLabel, defaultUserAgent, emptyMap())
        }

        val baseUrl = withoutLabel.substring(0, pipeIndex).trim()
        val headers = linkedMapOf<String, String>()
        var effectiveUa = defaultUserAgent

        for (pair in headerPart.split('&')) {
            val eqIndex = pair.indexOf('=')
            if (eqIndex <= 0) continue
            val key = pair.substring(0, eqIndex).trim()
            val rawValue = pair.substring(eqIndex + 1).trim()
            if (key.isEmpty() || rawValue.isEmpty()) continue
            val value = try {
                URLDecoder.decode(rawValue, "UTF-8")
            } catch (_: Exception) {
                rawValue
            }
            if (key.equals("User-Agent", ignoreCase = true)) {
                effectiveUa = value
            } else {
                headers[key] = value
            }
        }

        return ParsedStreamUrl(baseUrl, effectiveUa, headers)
    }

    fun createMediaSourceFactory(
        context: Context,
        userAgent: String = DEFAULT_USER_AGENT,
        extraHeaders: Map<String, String> = emptyMap()
    ): DefaultMediaSourceFactory {
        val httpFactory = OkHttpDataSource.Factory(playbackClient)
            .setUserAgent(userAgent)
        if (extraHeaders.isNotEmpty()) {
            httpFactory.setDefaultRequestProperties(extraHeaders)
        }
        val dataSourceFactory = DefaultDataSource.Factory(context, httpFactory)
        return DefaultMediaSourceFactory(context)
            .setDataSourceFactory(dataSourceFactory)
    }

    fun buildMediaItem(url: String, mimeType: String? = null): MediaItem {
        val builder = MediaItem.Builder().setUri(url)
        if (!mimeType.isNullOrBlank()) {
            builder.setMimeType(mimeType)
        }
        return builder.build()
    }

    fun createMediaSource(
        context: Context,
        resolvedUrl: String,
        userAgent: String,
        extraHeaders: Map<String, String>,
        mimeType: String? = null
    ): MediaSource {
        return createMediaSourceFactory(context, userAgent, extraHeaders)
            .createMediaSource(buildMediaItem(resolvedUrl, mimeType))
    }

    /**
     * Configures hardware-first rendering (EXTENSION_RENDERER_MODE_ON so FFmpeg handles
     * MP2/AC3/EAC3/DTS audio while MediaCodec handles hardware video), or software-first
     * when the user explicitly selects software decoding mode.
     */
    fun createRenderersFactory(
        context: Context,
        decodingMode: String = "auto",
        allowSoftwareFallback: Boolean = true
    ): DefaultRenderersFactory {
        val normalizedMode = decodingMode.lowercase()
        val factory = DefaultRenderersFactory(context)

        return when (normalizedMode) {
            "software" -> {
                val softwareFirstSelector = MediaCodecSelector { mimeType, requiresSecureDecoder, requiresTunnelingDecoder ->
                    val decoders = MediaCodecUtil.getDecoderInfos(
                        mimeType,
                        requiresSecureDecoder,
                        requiresTunnelingDecoder
                    )
                    decoders.sortedBy { if (it.softwareOnly) 0 else 1 }
                }
                factory
                    .setExtensionRendererMode(DefaultRenderersFactory.EXTENSION_RENDERER_MODE_PREFER)
                    .setEnableDecoderFallback(true)
                    .setMediaCodecSelector(softwareFirstSelector)
            }
            "hardware" -> {
                factory
                    .setExtensionRendererMode(DefaultRenderersFactory.EXTENSION_RENDERER_MODE_ON)
                    .setEnableDecoderFallback(allowSoftwareFallback)
            }
            else -> {
                factory
                    .setExtensionRendererMode(DefaultRenderersFactory.EXTENSION_RENDERER_MODE_ON)
                    .setEnableDecoderFallback(allowSoftwareFallback)
            }
        }
    }

    fun createLoadControl(bufferStrength: String, isMultiScreen: Boolean): DefaultLoadControl {
        val (minBuffer, maxBuffer, playbackBuffer, rebufferBuffer) = if (isMultiScreen) {
            when (bufferStrength) {
                "balanced" -> intArrayOf(10_000, 25_000, 1_200, 2_500)
                "stable" -> intArrayOf(15_000, 35_000, 2_000, 4_000)
                else -> intArrayOf(6_000, 15_000, 500, 1_500)
            }
        } else {
            when (bufferStrength) {
                "balanced" -> intArrayOf(15_000, 35_000, 1_500, 3_000)
                "stable" -> intArrayOf(25_000, 55_000, 2_500, 5_000)
                else -> intArrayOf(10_000, 25_000, 600, 1_500)
            }
        }

        // Cap sample buffer bytes so ultra-high-bitrate 4K 50fps streams (~38 Mbps)
        // never exhaust Java heap on 2GB Android TVs while keeping ample headroom.
        val targetBufferBytes = if (isMultiScreen) {
            24 * 1024 * 1024
        } else {
            when (bufferStrength) {
                "balanced" -> 80 * 1024 * 1024
                "stable" -> 96 * 1024 * 1024
                else -> 64 * 1024 * 1024
            }
        }

        return DefaultLoadControl.Builder()
            .setBufferDurationsMs(minBuffer, maxBuffer, playbackBuffer, rebufferBuffer)
            .setTargetBufferBytes(targetBufferBytes)
            .setPrioritizeTimeOverSizeThresholds(false)
            .build()
    }

    fun createTrackSelector(context: Context, isMultiScreen: Boolean): DefaultTrackSelector {
        val trackSelector = DefaultTrackSelector(context)
        if (isMultiScreen) {
            // Limit multi-screen adaptive variants to 720p / 4.5Mbps to reduce TV hardware decoder contention,
            // while allowing fallback to higher variants if no lower variant exists.
            val params = trackSelector.buildUponParameters()
                .setMaxVideoSize(1280, 720)
                .setMaxVideoBitrate(4_500_000)
                .setExceedVideoConstraintsIfNecessary(true)
                .build()
            trackSelector.setParameters(params)
        }
        return trackSelector
    }

    fun createLivePlaybackSpeedControl(): DefaultLivePlaybackSpeedControl {
        return DefaultLivePlaybackSpeedControl.Builder()
            .setFallbackMinPlaybackSpeed(0.97f)
            .setFallbackMaxPlaybackSpeed(1.04f)
            .setMaxLiveOffsetErrorMsForUnitSpeed(500L)
            .setTargetLiveOffsetIncrementOnRebufferMs(1000L)
            .build()
    }

    fun createAudioAttributes(): AudioAttributes {
        return AudioAttributes.Builder()
            .setUsage(C.USAGE_MEDIA)
            .setContentType(C.AUDIO_CONTENT_TYPE_MOVIE)
            .build()
    }

    /**
     * Accurately distinguishes hardware vs software decoders on Android TV.
     */
    fun isHardwareDecoderName(decoderName: String): Boolean {
        val lower = decoderName.lowercase()
        if (lower.startsWith("omx.google.") ||
            lower.startsWith("c2.android.") ||
            lower.contains("ffmpeg") ||
            lower.contains(".sw.") ||
            lower.contains("software")
        ) {
            return false
        }
        return lower.startsWith("omx.") || lower.startsWith("c2.")
    }

    /**
     * Applies negative dB attenuation via player.volume and positive dB boost
     * via Android's LoudnessEnhancer audio effect (since ExoPlayer.volume caps at 1.0).
     */
    class VolumeBoostController {
        private var loudnessEnhancer: LoudnessEnhancer? = null
        private var attachedSessionId: Int = C.AUDIO_SESSION_ID_UNSET

        fun apply(player: ExoPlayer?, baseVolume: Float, boostDb: Int, muted: Boolean = false) {
            if (player == null) return

            if (muted || baseVolume <= 0f) {
                player.volume = 0f
                disableEnhancer()
                return
            }

            val clampedDb = boostDb.coerceIn(-20, 20)
            if (clampedDb <= 0) {
                val linearFactor = 10.0.pow(clampedDb / 20.0)
                player.volume = (baseVolume * linearFactor).coerceIn(0.0, 1.0).toFloat()
                disableEnhancer()
                return
            }

            player.volume = baseVolume.coerceIn(0f, 1f)
            val sessionId = player.audioSessionId
            if (sessionId == C.AUDIO_SESSION_ID_UNSET || sessionId == 0) {
                return
            }

            try {
                if (loudnessEnhancer == null || attachedSessionId != sessionId) {
                    release()
                    loudnessEnhancer = LoudnessEnhancer(sessionId)
                    attachedSessionId = sessionId
                }
                // LoudnessEnhancer takes gain in millibels (1 dB = 100 mB)
                loudnessEnhancer?.setTargetGain(clampedDb * 100)
                loudnessEnhancer?.enabled = true
            } catch (e: Exception) {
                Log.w(TAG, "LoudnessEnhancer not supported on this device: ${e.message}")
                release()
            }
        }

        private fun disableEnhancer() {
            try {
                loudnessEnhancer?.enabled = false
            } catch (_: Exception) {
            }
        }

        fun release() {
            try {
                loudnessEnhancer?.enabled = false
                loudnessEnhancer?.release()
            } catch (_: Exception) {
            } finally {
                loudnessEnhancer = null
                attachedSessionId = C.AUDIO_SESSION_ID_UNSET
            }
        }
    }
}
