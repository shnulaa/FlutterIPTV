package com.flutteriptv.flutter_iptv

import android.content.Context
import android.media.audiofx.LoudnessEnhancer
import android.os.Handler
import android.util.Log
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.TrackGroup
import androidx.media3.common.TrackSelectionOverride
import androidx.media3.common.Tracks
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.okhttp.OkHttpDataSource
import androidx.media3.exoplayer.DefaultLivePlaybackSpeedControl
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.Renderer
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.DefaultAudioSink
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import androidx.media3.exoplayer.mediacodec.MediaCodecUtil
import androidx.media3.exoplayer.rtsp.RtspMediaSource
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import androidx.media3.exoplayer.video.MediaCodecVideoRenderer
import androidx.media3.exoplayer.video.VideoRendererEventListener
import okhttp3.ConnectionPool
import okhttp3.OkHttpClient
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.net.URLDecoder
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.util.concurrent.TimeUnit
import javax.net.SocketFactory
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
    private const val RTSP_CONNECT_TIMEOUT_MS = 3_000
    private const val RTSP_TIMEOUT_MS = 5_000L

    /**
     * Bounded TCP connect SocketFactory for Media3 RtspClient.
     * Media3's default SocketFactory calls Socket(host, port) synchronously on
     * ExoPlayer's single playback thread without a connect timeout, which can
     * freeze channel switching for ~1-2 minutes when an RTSP camera is unreachable.
     */
    private class TimeoutSocketFactory(
        private val connectTimeoutMs: Int = RTSP_CONNECT_TIMEOUT_MS
    ) : SocketFactory() {
        override fun createSocket(): Socket = Socket()

        override fun createSocket(host: String, port: Int): Socket =
            connectWithTimeout(InetSocketAddress(host, port))

        override fun createSocket(
            host: String,
            port: Int,
            localHost: InetAddress,
            localPort: Int
        ): Socket = connectWithTimeout(
            InetSocketAddress(host, port),
            InetSocketAddress(localHost, localPort)
        )

        override fun createSocket(host: InetAddress, port: Int): Socket =
            connectWithTimeout(InetSocketAddress(host, port))

        override fun createSocket(
            address: InetAddress,
            port: Int,
            localAddress: InetAddress,
            localPort: Int
        ): Socket = connectWithTimeout(
            InetSocketAddress(address, port),
            InetSocketAddress(localAddress, localPort)
        )

        private fun connectWithTimeout(
            remote: InetSocketAddress,
            local: InetSocketAddress? = null
        ): Socket {
            val socket = Socket()
            try {
                if (local != null) {
                    socket.bind(local)
                }
                socket.connect(remote, connectTimeoutMs)
                return socket
            } catch (e: IOException) {
                try {
                    socket.close()
                } catch (_: Exception) {
                }
                throw e
            }
        }
    }

    private val rtspSocketFactory: SocketFactory = TimeoutSocketFactory(RTSP_CONNECT_TIMEOUT_MS)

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
            .connectTimeout(5, TimeUnit.SECONDS)
            .readTimeout(6, TimeUnit.SECONDS)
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

    fun isRtspUrl(url: String): Boolean {
        val clean = parseStreamUrl(url).url.lowercase()
        return clean.startsWith("rtsp://") || clean.startsWith("rtsps://")
    }

    fun createRtspMediaSource(
        resolvedUrl: String,
        userAgent: String = DEFAULT_USER_AGENT,
        mimeType: String? = null
    ): MediaSource {
        return RtspMediaSource.Factory()
            .setSocketFactory(rtspSocketFactory)
            .setTimeoutMs(RTSP_TIMEOUT_MS)
            .setUserAgent(userAgent)
            .createMediaSource(buildMediaItem(resolvedUrl, mimeType))
    }

    fun createMediaSource(
        context: Context,
        resolvedUrl: String,
        userAgent: String,
        extraHeaders: Map<String, String>,
        mimeType: String? = null
    ): MediaSource {
        if (isRtspUrl(resolvedUrl)) {
            return createRtspMediaSource(resolvedUrl, userAgent, mimeType)
        }
        return createMediaSourceFactory(context, userAgent, extraHeaders)
            .createMediaSource(buildMediaItem(resolvedUrl, mimeType))
    }

    /**
     * Configures hardware-first rendering (EXTENSION_RENDERER_MODE_ON so FFmpeg handles
     * MP2/AC3/EAC3/DTS audio while MediaCodec handles hardware video), or software-first
     * when the user explicitly selects software decoding mode.
     */
    internal fun createRenderersFactory(
        context: Context,
        decodingMode: String = "auto",
        allowSoftwareFallback: Boolean = true,
        audioProcessor: AudioProcessor? = null,
        decoderPool: MultiScreenDecoderPool? = null
    ): DefaultRenderersFactory {
        val normalizedMode = decodingMode.lowercase()
        val factory = if (audioProcessor != null) {
            object : DefaultRenderersFactory(context) {
                override fun buildVideoRenderers(
                    context: Context,
                    extensionRendererMode: Int,
                    mediaCodecSelector: MediaCodecSelector,
                    enableDecoderFallback: Boolean,
                    eventHandler: Handler,
                    eventListener: VideoRendererEventListener,
                    allowedVideoJoiningTimeMs: Long,
                    out: ArrayList<Renderer>
                ) {
                    if (decoderPool == null) {
                        super.buildVideoRenderers(
                            context, extensionRendererMode, mediaCodecSelector, enableDecoderFallback,
                            eventHandler, eventListener, allowedVideoJoiningTimeMs, out
                        )
                        return
                    }
                    val builder = MediaCodecVideoRenderer.Builder(context)
                        .setCodecAdapterFactory(codecAdapterFactory)
                        .setMediaCodecSelector(mediaCodecSelector)
                        .setAllowedJoiningTimeMs(allowedVideoJoiningTimeMs)
                        .setEnableDecoderFallback(enableDecoderFallback)
                        .setEventHandler(eventHandler)
                        .setEventListener(eventListener)
                        .setMaxDroppedFramesToNotify(50)
                    out.add(MultiScreenVideoRenderer(builder, decoderPool))
                }

                override fun buildAudioSink(
                    context: Context,
                    enableFloatOutput: Boolean,
                    enableAudioTrackPlaybackParams: Boolean
                ): AudioSink {
                    return DefaultAudioSink.Builder(context)
                        .setEnableFloatOutput(enableFloatOutput)
                        .setEnableAudioTrackPlaybackParams(enableAudioTrackPlaybackParams)
                        .setAudioProcessors(arrayOf(audioProcessor))
                        .build()
                }
            }
        } else {
            DefaultRenderersFactory(context)
        }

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
            // Share at most a quarter of the heap across all four sample queues.
            val perScreenMiB = when (bufferStrength) {
                "stable" -> 24
                "balanced" -> 16
                else -> 12
            }
            minOf(Runtime.getRuntime().maxMemory() / 16, perScreenMiB * 1024L * 1024).toInt()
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
        if (isMultiScreen) configureMultiScreenVideo(trackSelector, software = false)
        return trackSelector
    }

    // Choose a lower variant on CPU-decoded tiles, keeping fixed-quality streams playable.
    fun configureMultiScreenVideo(trackSelector: DefaultTrackSelector, software: Boolean) {
        val params = trackSelector.buildUponParameters()
            .setMaxVideoSize(if (software) 960 else 1280, if (software) 576 else 720)
            .setMaxVideoFrameRate(30)
            .setMaxVideoBitrate(if (software) 2_500_000 else 4_500_000)
            .setExceedVideoConstraintsIfNecessary(true)
            .build()
        trackSelector.setParameters(params)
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

    data class AudioTrackCandidate(
        val mediaTrackGroup: TrackGroup,
        val trackIndex: Int,
        val format: Format,
        val isSelected: Boolean
    )

    /**
     * Detects unsupported or misprobed broadcast audio tracks (for example,
     * AVS3 Audio Vivid `av3a` streams misprobed as low-rate MPEG audio).
     */
    fun isSuspiciousAudioFormat(format: Format): Boolean {
        val mime = format.sampleMimeType?.trim()?.lowercase().orEmpty()
        val codecs = format.codecs?.trim()?.lowercase().orEmpty()

        if (mime.isEmpty() || mime == "audio/unknown") {
            return true
        }
        if (mime.contains("av3a") ||
            mime.contains("avs3") ||
            codecs.contains("av3a") ||
            codecs.contains("avs3")
        ) {
            return true
        }

        val isMpegAudio = mime == "audio/mpeg" ||
            mime == "audio/mpeg-l1" ||
            mime == "audio/mpeg-l2" ||
            mime.contains("mpeg")
        if (isMpegAudio) {
            if (format.sampleRate in 1..24_000) return true
            if (format.bitrate in 1..48_000) return true
            if (format.sampleRate <= 0 && format.bitrate <= 0) return true
        }

        return false
    }

    private fun audioFormatQualityScore(format: Format): Int {
        if (isSuspiciousAudioFormat(format)) return -1000
        val mime = format.sampleMimeType?.trim()?.lowercase().orEmpty()
        var score = when {
            mime.contains("mp4a") ||
                mime.contains("aac") ||
                mime.contains("eac3") ||
                mime.contains("ac3") ||
                mime.contains("opus") ||
                mime.contains("flac") ||
                mime.contains("dts") ||
                mime.contains("truehd") ||
                mime.contains("alac") ||
                mime.contains("raw") -> 220
            mime == "audio/mpeg-l2" || mime == "audio/mpeg" -> 120
            else -> 100
        }

        if (format.sampleRate >= 44_100) {
            score += 50
        } else if (format.sampleRate >= 32_000) {
            score += 30
        } else if (format.sampleRate > 0) {
            score += 10
        }

        if (format.bitrate >= 128_000) {
            score += 40
        } else if (format.bitrate >= 64_000) {
            score += 20
        }

        if (format.channelCount >= 2) {
            score += 20
        } else if (format.channelCount == 1) {
            score += 5
        }

        return score
    }

    /**
     * Returns a healthier replacement audio track ONLY when the currently selected
     * audio track is suspicious and another supported healthy track exists.
     */
    fun findPreferredHealthyAudioTrack(tracks: Tracks): AudioTrackCandidate? {
        val candidates = mutableListOf<AudioTrackCandidate>()
        for (group in tracks.groups) {
            if (group.type != C.TRACK_TYPE_AUDIO) continue
            for (i in 0 until group.length) {
                if (group.isTrackSupported(i)) {
                    candidates.add(
                        AudioTrackCandidate(
                            mediaTrackGroup = group.mediaTrackGroup,
                            trackIndex = i,
                            format = group.getTrackFormat(i),
                            isSelected = group.isTrackSelected(i)
                        )
                    )
                }
            }
        }
        if (candidates.size < 2) return null

        val active = candidates.firstOrNull { it.isSelected } ?: candidates.first()
        if (!isSuspiciousAudioFormat(active.format)) return null

        return candidates
            .filter {
                !(it.mediaTrackGroup == active.mediaTrackGroup && it.trackIndex == active.trackIndex)
            }
            .maxByOrNull { audioFormatQualityScore(it.format) }
            ?.takeIf { audioFormatQualityScore(it.format) > 0 }
    }

    fun clearAudioTrackOverrides(player: ExoPlayer, disabled: Boolean = false) {
        val params = player.trackSelectionParameters
            .buildUpon()
            .clearOverridesOfType(C.TRACK_TYPE_AUDIO)
            .setTrackTypeDisabled(C.TRACK_TYPE_AUDIO, disabled)
            .build()
        player.trackSelectionParameters = params
    }

    fun applyAudioTrackOverride(player: ExoPlayer, candidate: AudioTrackCandidate) {
        val params = player.trackSelectionParameters
            .buildUpon()
            .clearOverridesOfType(C.TRACK_TYPE_AUDIO)
            .setTrackTypeDisabled(C.TRACK_TYPE_AUDIO, false)
            .addOverride(TrackSelectionOverride(candidate.mediaTrackGroup, candidate.trackIndex))
            .build()
        player.trackSelectionParameters = params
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
