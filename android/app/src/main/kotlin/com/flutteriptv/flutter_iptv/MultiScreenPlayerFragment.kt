package com.flutteriptv.flutter_iptv

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.util.LruCache
import android.view.KeyEvent
import android.view.LayoutInflater
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.ImageView
import android.widget.ProgressBar
import android.widget.TextView
import android.widget.Toast
import androidx.fragment.app.Fragment
import androidx.media3.common.C
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.Tracks
import androidx.media3.common.VideoSize
import androidx.media3.datasource.HttpDataSource
import androidx.media3.exoplayer.ExoPlaybackException
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import androidx.media3.exoplayer.mediacodec.MediaCodecUtil
import androidx.media3.ui.PlayerView
import androidx.recyclerview.widget.GridLayoutManager
import androidx.recyclerview.widget.LinearLayoutManager
import androidx.recyclerview.widget.RecyclerView
import okhttp3.Request
import java.lang.ref.WeakReference
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * TV端 2x2 分屏播放器 Fragment：
 * - 共享 OkHttp 连接池 + 轻量分屏缓冲 + DefaultTrackSelector 720p/4.5Mbps 自适应限制
 * - 真实并发源探活 + 缓冲超时/断流自动换源 + 记住可用源
 * - LoudnessEnhancer 音量增益 + LruCache 有界台标缓存 + RecyclerView 局部刷新
 */
class MultiScreenPlayerFragment : Fragment() {
    private val TAG = "MultiScreenPlayer"

    private val players = arrayOfNulls<ExoPlayer>(4)
    private val decoderPool = MultiScreenDecoderPool(players.size)
    private val videoDecoders = arrayOfNulls<String>(players.size)
    private val playerViews = arrayOfNulls<PlayerView>(4)
    private val screenContainers = arrayOfNulls<View>(4)
    private val overlays = arrayOfNulls<View>(4)
    private val volumeBoostControllers = Array(4) { TvPlayerCore.VolumeBoostController() }
    private val loudnessNormalizers = Array(4) { LoudnessNormalizerProcessor(false) }

    data class ScreenState(
        var channelIndex: Int = -1,
        var channelName: String = "",
        var channelUrl: String = "",
        var resolvedUrl: String = "",
        var mimeType: String? = null,
        var hlsFallbackAttempted: Boolean = false,
        var isLoading: Boolean = false,
        var hasError: Boolean = false,
        var videoWidth: Int = 0,
        var videoHeight: Int = 0,
        var retryCount: Int = 0,
        var currentSourceIndex: Int = 0,
        var isAutoSwitching: Boolean = false
    )

    private val screenStates = Array(4) { ScreenState() }
    private val resumeScreens = arrayOfNulls<Pair<Int, Int>>(4)
    private val screenGenerations = LongArray(4) { 0L }
    private val autoSelectedAudioGenerations = LongArray(4) { -1L }
    private val retryRunnables = arrayOfNulls<Runnable>(4)
    private val bufferingWatchdogs = arrayOfNulls<Runnable>(4)
    private val stabilityRunnables = arrayOfNulls<Runnable>(4)
    private val triedSourcesPerScreen = Array(4) { mutableSetOf<Int>() }

    private val MAX_RETRIES_SINGLE = 2
    private val BUFFERING_TIMEOUT_MS = 12_000L
    private val STABILITY_CONFIRM_MS = 3_000L
    private val RESTORE_INTERVAL_MS = 1_500L

    private var focusedScreenIndex = 0
    private var activeScreenIndex = 0

    // Controls
    private lateinit var topBar: View
    private lateinit var bottomBar: View
    private var controlsVisible = true

    // Channel selector
    private lateinit var channelSelectorPanel: View
    private lateinit var categoryList: RecyclerView
    private lateinit var channelGrid: RecyclerView
    private lateinit var selectorScreenTitle: TextView
    private lateinit var selectorCategoryTitle: TextView
    private lateinit var selectorChannelCount: TextView
    private var channelSelectorVisible = false
    private var targetScreenForSelector = 0
    private var selectedCategoryIndex = 0
    private var categoryFocusIndex = 0
    private var channelFocusIndex = 0
    private var isCategoryFocused = true
    private var cachedFilteredChannels: List<Int> = emptyList()

    // Channel catalog (loaded from TvPlayerSessionStore)
    private var channelUrls = arrayListOf<String>()
    private var channelNames = arrayListOf<String>()
    private var channelGroups = arrayListOf<String>()
    private var channelSources = arrayListOf<ArrayList<String>>()
    private var channelLogos = arrayListOf<String>()
    private var channelFallbackLogos = arrayListOf<String>()

    private data class SelectorCategory(
        val title: String,
        val rawGroup: String?,
        val count: Int,
        val isAll: Boolean = false,
        val isFavorites: Boolean = false
    )

    private var selectorCategories = arrayListOf<SelectorCategory>()

    // Settings
    private var initialChannelIndex = 0
    private var initialSourceIndex = 0
    private var defaultScreenPosition = 1
    private var volumeBoostDb = 0
    private var volumeNormalization = false
    private var baseVolume = 1.0f
    private var showChannelName = false
    private var userAgent = TvPlayerCore.DEFAULT_USER_AGENT
    private var bufferStrength = "fast"
    private var decodingMode = "auto"
    private var allowSoftwareFallback = true
    private var hasPausedOnce = false

    // Handler & key press state
    private val handler = Handler(Looper.getMainLooper())
    private var hideControlsRunnable: Runnable? = null
    private val CONTROLS_HIDE_DELAY = 4000L

    private var okKeyDownTime = 0L
    private var leftKeyDownTime = 0L
    private var rightKeyDownTime = 0L
    private val LONG_PRESS_THRESHOLD = 500L
    private var longPressHandled = false
    private var navLongPressHandled = false
    private var okLongPressRunnable: Runnable? = null
    private var leftLongPressRunnable: Runnable? = null
    private var rightLongPressRunnable: Runnable? = null
    private var ignoreInitialKeyEvents = true
    private var initTime = 0L

    // Lifecycle-managed executors for network logos and instant local APK asset logos
    private var imageExecutor: ExecutorService? = null
    private var assetExecutor: ExecutorService? = null

    private data class LogoTarget(
        val imageViewRef: WeakReference<ImageView>,
        val defaultViewRef: WeakReference<ImageView>,
        val expectedTag: String
    )

    private val pendingLogoTargets = ConcurrentHashMap<String, MutableList<LogoTarget>>()

    var onCloseListener: (() -> Unit)? = null
    var onExitToNormalPlayer: ((Int, Int) -> Unit)? = null
    var onResumeStateChanged: (() -> Unit)? = null

    companion object {
        private const val ARG_INITIAL_CHANNEL_INDEX = "initial_channel_index"
        private const val ARG_INITIAL_SOURCE_INDEX = "initial_source_index"
        private const val ARG_RESTORE_ACTIVE_INDEX = "restore_active_index"
        private const val ARG_RESTORE_FOCUSED_INDEX = "restore_focused_index"
        private const val ARG_RESTORE_SCREEN_STATES = "restore_screen_states"
        private const val ARG_OVERRIDE_ACTIVE_WITH_INITIAL = "override_active_with_initial"

        private const val MAX_LOGO_DIMENSION_PX = 160
        private const val LOGO_CACHE_MAX_KB = 12 * 1024 // 12 MB bounded cache
        private const val LOGO_FAIL_COOLDOWN_MS = 5 * 60 * 1000L // 5 min retry cooldown for failed URLs

        private val imageCache = object : LruCache<String, Bitmap>(LOGO_CACHE_MAX_KB) {
            override fun sizeOf(key: String, value: Bitmap): Int {
                return (value.byteCount / 1024).coerceAtLeast(1)
            }
        }
        private val failedLogoTimestamps = ConcurrentHashMap<String, Long>()

        fun newInstance(
            initialChannelIndex: Int = 0,
            initialSourceIndex: Int = 0,
            restoreActiveIndex: Int = -1,
            restoreFocusedIndex: Int = -1,
            restoreScreenStates: ArrayList<ArrayList<String>>? = null,
            overrideActiveWithInitial: Boolean = false
        ): MultiScreenPlayerFragment {
            return MultiScreenPlayerFragment().apply {
                arguments = Bundle().apply {
                    putInt(ARG_INITIAL_CHANNEL_INDEX, initialChannelIndex)
                    putInt(ARG_INITIAL_SOURCE_INDEX, initialSourceIndex)
                    putInt(ARG_RESTORE_ACTIVE_INDEX, restoreActiveIndex)
                    putInt(ARG_RESTORE_FOCUSED_INDEX, restoreFocusedIndex)
                    restoreScreenStates?.let { putSerializable(ARG_RESTORE_SCREEN_STATES, it) }
                    putBoolean(ARG_OVERRIDE_ACTIVE_WITH_INITIAL, overrideActiveWithInitial)
                }
            }
        }
    }

    fun getScreenState(index: Int): ScreenState? = if (index in 0..3) screenStates[index] else null
    fun getActiveScreenIndex(): Int = activeScreenIndex
    fun getResumeScreens(): List<Pair<Int, Int>?> = resumeScreens.toList()
    fun getFocusedScreenIndex(): Int = focusedScreenIndex

    override fun onCreateView(
        inflater: LayoutInflater,
        container: ViewGroup?,
        savedInstanceState: Bundle?
    ): View? {
        return inflater.inflate(R.layout.fragment_multi_screen_player, container, false)
    }

    override fun onViewCreated(view: View, savedInstanceState: Bundle?) {
        super.onViewCreated(view, savedInstanceState)
        Log.d(TAG, "onViewCreated")

        initTime = System.currentTimeMillis()
        ignoreInitialKeyEvents = true
        activity?.window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

        imageExecutor = Executors.newFixedThreadPool(6)
        assetExecutor = Executors.newFixedThreadPool(2)

        var restoreActiveIndex = -1
        var restoreFocusedIndex = -1
        var restoreScreenStates: ArrayList<ArrayList<String>>? = null
        var overrideActiveWithInitial = false

        arguments?.let {
            initialChannelIndex = it.getInt(ARG_INITIAL_CHANNEL_INDEX, 0)
            initialSourceIndex = it.getInt(ARG_INITIAL_SOURCE_INDEX, 0)
            restoreActiveIndex = it.getInt(ARG_RESTORE_ACTIVE_INDEX, -1)
            restoreFocusedIndex = it.getInt(ARG_RESTORE_FOCUSED_INDEX, -1)
            overrideActiveWithInitial = it.getBoolean(ARG_OVERRIDE_ACTIVE_WITH_INITIAL, false)
            @Suppress("UNCHECKED_CAST")
            restoreScreenStates = it.getSerializable(ARG_RESTORE_SCREEN_STATES) as? ArrayList<ArrayList<String>>
        }

        // Load catalog & preferences from TvPlayerSessionStore
        channelUrls = ArrayList(TvPlayerSessionStore.urls)
        channelNames = ArrayList(TvPlayerSessionStore.names)
        channelGroups = ArrayList(TvPlayerSessionStore.groups)
        channelSources = ArrayList(TvPlayerSessionStore.sources.map { ArrayList(it) })
        channelLogos = ArrayList(TvPlayerSessionStore.logos)
        channelFallbackLogos = ArrayList(TvPlayerSessionStore.fallbackLogos)

        volumeBoostDb = TvPlayerSessionStore.volumeBoostDb
        volumeNormalization = TvPlayerSessionStore.volumeNormalization
        defaultScreenPosition = TvPlayerSessionStore.defaultScreenPosition
        showChannelName = TvPlayerSessionStore.showChannelName
        userAgent = TvPlayerSessionStore.userAgent
        bufferStrength = TvPlayerSessionStore.bufferStrength
        decodingMode = TvPlayerSessionStore.decodingMode
        allowSoftwareFallback = TvPlayerSessionStore.allowSoftwareFallback

        initViews(view)

        view.isFocusableInTouchMode = true
        view.requestFocus()
        view.setOnKeyListener { _, keyCode, event ->
            when (event.action) {
                KeyEvent.ACTION_DOWN -> handleKeyDown(keyCode, event)
                KeyEvent.ACTION_UP -> handleKeyUp(keyCode, event)
                else -> false
            }
        }

        if (restoreActiveIndex >= 0 && restoreScreenStates != null) {
            activeScreenIndex = restoreActiveIndex.coerceIn(0, 3)
            focusedScreenIndex = restoreFocusedIndex.coerceIn(0, 3)
            // Reserve the first hardware slot for the active channel. Avoid
            // briefly starting its old stream when returning from single view.
            var delayMs = 0L
            for (i in players.indices.sortedBy { it != activeScreenIndex }) {
                if (i == activeScreenIndex && overrideActiveWithInitial &&
                    initialChannelIndex in channelUrls.indices
                ) {
                    resumeScreens[i] = initialChannelIndex to initialSourceIndex
                    playChannelOnScreen(i, initialChannelIndex, initialSourceIndex,
                        explicitSource = initialSourceIndex > 0)
                    delayMs += RESTORE_INTERVAL_MS
                    continue
                }
                val stateData = restoreScreenStates?.getOrNull(i)
                if (stateData != null && stateData.size >= 3) {
                    val channelIndex = stateData[0].toIntOrNull() ?: -1
                    val sourceIndex = if (stateData.size >= 4) stateData[3].toIntOrNull() ?: 0 else 0
                    if (channelIndex in channelUrls.indices) {
                        resumeScreens[i] = channelIndex to sourceIndex
                        playChannelOnScreen(i, channelIndex, sourceIndex,
                            explicitSource = sourceIndex > 0, startDelayMs = delayMs)
                        delayMs += RESTORE_INTERVAL_MS
                    }
                }
            }
            applyAudioToAllScreens()
        } else {
            if (initialChannelIndex in channelUrls.indices) {
                val screenIndex = (defaultScreenPosition - 1).coerceIn(0, 3)
                activeScreenIndex = screenIndex
                focusedScreenIndex = screenIndex
                playChannelOnScreen(
                    screenIndex,
                    initialChannelIndex,
                    initialSourceIndex,
                    explicitSource = initialSourceIndex > 0
                )
                applyAudioToAllScreens()
            }
        }

        updateAllScreenOverlays()
        showControls()
    }

    private fun initViews(view: View) {
        topBar = view.findViewById(R.id.top_bar)
        bottomBar = view.findViewById(R.id.bottom_bar)

        channelSelectorPanel = view.findViewById(R.id.channel_selector_panel)
        categoryList = view.findViewById(R.id.selector_category_list)
        channelGrid = view.findViewById(R.id.selector_channel_grid)
        selectorScreenTitle = view.findViewById(R.id.selector_screen_title)
        selectorCategoryTitle = view.findViewById(R.id.selector_category_title)
        selectorChannelCount = view.findViewById(R.id.selector_channel_count)

        buildCategoryData()
        rebuildFilteredChannels()

        categoryList.layoutManager = LinearLayoutManager(requireContext())
        categoryList.adapter = CategoryAdapter()
        categoryList.itemAnimator = null

        channelGrid.layoutManager = GridLayoutManager(requireContext(), 5)
        channelGrid.adapter = ChannelAdapter()
        channelGrid.itemAnimator = null

        val containerIds = arrayOf(
            R.id.screen_container_0,
            R.id.screen_container_1,
            R.id.screen_container_2,
            R.id.screen_container_3
        )
        val playerViewIds = arrayOf(
            R.id.player_view_0,
            R.id.player_view_1,
            R.id.player_view_2,
            R.id.player_view_3
        )
        val overlayIds = arrayOf(R.id.overlay_0, R.id.overlay_1, R.id.overlay_2, R.id.overlay_3)

        for (i in 0..3) {
            screenContainers[i] = view.findViewById(containerIds[i])
            playerViews[i] = view.findViewById(playerViewIds[i])
            overlays[i] = view.findViewById(overlayIds[i])

            overlays[i]?.findViewById<TextView>(R.id.screen_number)?.text = getString(R.string.screen_number, i + 1)
            overlays[i]?.findViewById<TextView>(R.id.badge_number)?.text = "${i + 1}"
            playerViews[i]?.useController = false
        }
    }

    private fun initializePlayer(index: Int) {
        val ctx = requireContext()

        loudnessNormalizers[index].enabled = volumeNormalization && (index == activeScreenIndex)
        val renderersFactory = TvPlayerCore.createRenderersFactory(
            context = ctx,
            decodingMode = decodingMode,
            allowSoftwareFallback = allowSoftwareFallback,
            audioProcessor = loudnessNormalizers[index],
            decoderPool = decoderPool
        )
        // Auto mode assigns the initial decoder by available capacity. Keep
        // explicit software and hardware-only choices intact.
        if (decodingMode == "auto" || (decodingMode == "hardware" && allowSoftwareFallback)) {
            renderersFactory.setMediaCodecSelector(MediaCodecSelector { mime, secure, tunnel ->
                val codecs = MediaCodecUtil.getDecoderInfos(mime, secure, tunnel)
                if (!MimeTypes.isVideo(mime) || secure || tunnel) return@MediaCodecSelector codecs
                val hardware = codecs.firstOrNull { it.hardwareAccelerated }
                if (decoderPool.preferSoftware(index, hardware?.maxSupportedInstances ?: -1)) {
                    codecs.filter { it.softwareOnly }.ifEmpty { codecs }
                } else {
                    codecs
                }
            })
        }
        val loadControl = TvPlayerCore.createLoadControl(bufferStrength, isMultiScreen = true)
        val trackSelector = TvPlayerCore.createTrackSelector(ctx, isMultiScreen = true)
        val mediaSourceFactory = TvPlayerCore.createMediaSourceFactory(ctx, userAgent)
        val livePlaybackSpeedControl = TvPlayerCore.createLivePlaybackSpeedControl()
        val audioAttributes = TvPlayerCore.createAudioAttributes()

        players[index] = ExoPlayer.Builder(ctx, renderersFactory)
            .setLoadControl(loadControl)
            .setTrackSelector(trackSelector)
            .setMediaSourceFactory(mediaSourceFactory)
            .setLivePlaybackSpeedControl(livePlaybackSpeedControl)
            .setAudioAttributes(audioAttributes, false)
            .build().also { exoPlayer ->
                playerViews[index]?.player = exoPlayer
                exoPlayer.playWhenReady = true
                exoPlayer.repeatMode = Player.REPEAT_MODE_OFF

                exoPlayer.addListener(object : Player.Listener {
                    override fun onPlaybackStateChanged(playbackState: Int) {
                        when (playbackState) {
                            Player.STATE_BUFFERING -> {
                                screenStates[index].isLoading = true
                                screenStates[index].hasError = false
                                updateScreenOverlay(index)
                                if (exoPlayer.playWhenReady && screenStates[index].channelIndex >= 0) {
                                    scheduleBufferingTimeout(index, screenGenerations[index])
                                }
                            }
                            Player.STATE_READY -> {
                                cancelBufferingTimeout(index)
                                screenStates[index].isLoading = false
                                screenStates[index].hasError = false
                                updateScreenOverlay(index)
                                if (exoPlayer.isPlaying) {
                                    scheduleStabilityConfirmation(index, screenGenerations[index])
                                }
                            }
                            Player.STATE_ENDED -> {
                                cancelBufferingTimeout(index)
                                cancelStabilityConfirmation(index)
                                if (screenStates[index].channelIndex >= 0) {
                                    NativeLogger.w(TAG, "屏幕 $index 直播流结束，触发自动恢复")
                                    handleScreenFailure(index, "直播流中断", null, isTransient = true)
                                } else {
                                    screenStates[index].isLoading = false
                                    updateScreenOverlay(index)
                                }
                            }
                            Player.STATE_IDLE -> {
                                screenStates[index].isLoading = false
                                updateScreenOverlay(index)
                            }
                        }
                    }

                    override fun onIsPlayingChanged(isPlaying: Boolean) {
                        if (isPlaying) {
                            val state = screenStates[index]
                            if (state.channelIndex >= 0 && state.resolvedUrl.isNotEmpty()) {
                                resumeScreens[index] = state.channelIndex to state.currentSourceIndex
                                onResumeStateChanged?.invoke()
                            }
                            cancelBufferingTimeout(index)
                            scheduleStabilityConfirmation(index, screenGenerations[index])
                        }
                    }

                    override fun onVideoSizeChanged(videoSize: VideoSize) {
                        decoderPool.setVideoSize(index, videoSize.width, videoSize.height)
                        screenStates[index].videoWidth = videoSize.width
                        screenStates[index].videoHeight = videoSize.height
                        updateScreenOverlay(index)
                    }

                    override fun onTracksChanged(tracks: Tracks) {
                        if (index != activeScreenIndex) return
                        val generation = screenGenerations[index]
                        if (autoSelectedAudioGenerations[index] != generation) {
                            val preferred = TvPlayerCore.findPreferredHealthyAudioTrack(tracks)
                            if (preferred != null) {
                                autoSelectedAudioGenerations[index] = generation
                                NativeLogger.i(TAG, "屏幕 $index 检测到异常默认音轨，自动切换到健康音轨")
                                TvPlayerCore.applyAudioTrackOverride(exoPlayer, preferred)
                            }
                        }
                    }

                    override fun onPlayerError(error: PlaybackException) {
                        if (players[index] !== exoPlayer) return
                        NativeLogger.e(TAG, "屏幕 $index 播放器错误: ${error.message}, 错误码: ${error.errorCode}", error)
                        cancelBufferingTimeout(index)
                        cancelStabilityConfirmation(index)
                        if (retryVideoDecoder(index, error)) return
                        handleScreenFailure(
                            screenIndex = index,
                            reason = error.message ?: "Error ${error.errorCode}",
                            error = error,
                            isTransient = !isFatalSourceError(error)
                        )
                    }
                })

                exoPlayer.addAnalyticsListener(object : AnalyticsListener {
                    override fun onVideoDecoderInitialized(
                        eventTime: AnalyticsListener.EventTime,
                        decoderName: String,
                        initializedTimestampMs: Long,
                        initializationDurationMs: Long
                    ) {
                        if (players[index] !== exoPlayer) return
                        videoDecoders[index] = decoderName
                        TvPlayerCore.configureMultiScreenVideo(
                            trackSelector, software = !TvPlayerCore.isHardwareDecoderName(decoderName)
                        )
                        NativeLogger.i(TAG, "屏幕 $index 视频解码器 $decoderName")
                    }

                    override fun onAudioSessionIdChanged(
                        eventTime: AnalyticsListener.EventTime,
                        audioSessionId: Int
                    ) {
                        applyAudioToScreen(index)
                    }
                })
            }
        applyAudioToScreen(index)
    }

    // A codec may initialize successfully and then fail when allocating output
    // buffers. Media3's initialization fallback does not cover that failure.
    private fun retryVideoDecoder(index: Int, error: PlaybackException): Boolean {
        if (!allowSoftwareFallback || decodingMode == "software") return false
        if (error.errorCode != PlaybackException.ERROR_CODE_DECODER_INIT_FAILED &&
            error.errorCode != PlaybackException.ERROR_CODE_DECODING_FAILED
        ) return false
        val mime = (error as? ExoPlaybackException)?.rendererFormat?.sampleMimeType ?: return false
        if (!MimeTypes.isVideo(mime)) return false
        val state = screenStates[index]
        if (state.channelIndex < 0 || state.resolvedUrl.isEmpty()) return false
        if (videoDecoders[index]?.let { !TvPlayerCore.isHardwareDecoderName(it) } == true) return false
        if (!decoderPool.retryInSoftware(index)) return false
        val generation = screenGenerations[index]
        NativeLogger.w(TAG, "屏幕 $index 视频解码资源不足，使用软解重试当前源")
        handler.post {
            if (!isAdded || view == null || generation != screenGenerations[index]) return@post
            playUrlOnScreen(index, state.channelUrl, generation,
                preResolvedUrl = state.resolvedUrl, preResolvedMimeType = state.mimeType)
        }
        return true
    }

    private fun isFatalSourceError(error: PlaybackException?): Boolean {
        if (error == null) return false
        val cause = error.cause
        if (cause is HttpDataSource.InvalidResponseCodeException) {
            if (cause.responseCode in setOf(401, 403, 404, 410, 451)) return true
        }
        return when (error.errorCode) {
            PlaybackException.ERROR_CODE_IO_BAD_HTTP_STATUS,
            PlaybackException.ERROR_CODE_IO_FILE_NOT_FOUND,
            PlaybackException.ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED,
            PlaybackException.ERROR_CODE_PARSING_MANIFEST_MALFORMED,
            PlaybackException.ERROR_CODE_PARSING_MANIFEST_UNSUPPORTED -> true
            else -> false
        }
    }

    private fun applyAudioToScreen(index: Int) {
        if (index !in 0..3) return
        val muted = index != activeScreenIndex
        loudnessNormalizers[index].enabled = volumeNormalization && !muted
        val player = players[index] ?: return
        val params = player.trackSelectionParameters
        if (params.disabledTrackTypes.contains(C.TRACK_TYPE_AUDIO) != muted) {
            player.trackSelectionParameters = params.buildUpon()
                .setTrackTypeDisabled(C.TRACK_TYPE_AUDIO, muted)
                .build()
        }
        volumeBoostControllers[index].apply(
            player = player,
            baseVolume = baseVolume,
            boostDb = volumeBoostDb,
            muted = muted
        )
    }

    private fun applyAudioToAllScreens() {
        for (i in 0..3) {
            applyAudioToScreen(i)
        }
    }

    private fun getChannelKey(channelIndex: Int): String {
        val name = channelNames.getOrElse(channelIndex) { "" }
        val url = channelUrls.getOrElse(channelIndex) { "" }
        return "$name|$url"
    }

    private fun getSourcesForChannel(channelIndex: Int): List<String> {
        if (channelIndex in channelSources.indices && channelSources[channelIndex].isNotEmpty()) {
            return channelSources[channelIndex]
        }
        if (channelIndex in channelUrls.indices) {
            return listOf(channelUrls[channelIndex])
        }
        return emptyList()
    }

    private fun cancelScreenTimers(screenIndex: Int) {
        retryRunnables[screenIndex]?.let { handler.removeCallbacks(it) }
        retryRunnables[screenIndex] = null
        cancelBufferingTimeout(screenIndex)
        cancelStabilityConfirmation(screenIndex)
    }

    private fun scheduleBufferingTimeout(screenIndex: Int, generation: Long) {
        cancelBufferingTimeout(screenIndex)
        bufferingWatchdogs[screenIndex] = Runnable {
            if (generation != screenGenerations[screenIndex] || !isAdded) return@Runnable
            val p = players[screenIndex] ?: return@Runnable
            val state = screenStates[screenIndex]
            if (state.channelIndex >= 0 && p.playWhenReady &&
                (p.playbackState == Player.STATE_BUFFERING || p.playbackState == Player.STATE_IDLE)
            ) {
                NativeLogger.w(TAG, "屏幕 $screenIndex 缓冲超时 (${BUFFERING_TIMEOUT_MS}ms)，触发自动换源")
                handleScreenFailure(screenIndex, "加载超时", null, isTransient = false)
            }
        }
        handler.postDelayed(bufferingWatchdogs[screenIndex]!!, BUFFERING_TIMEOUT_MS)
    }

    private fun cancelBufferingTimeout(screenIndex: Int) {
        bufferingWatchdogs[screenIndex]?.let { handler.removeCallbacks(it) }
        bufferingWatchdogs[screenIndex] = null
    }

    private fun scheduleStabilityConfirmation(screenIndex: Int, generation: Long) {
        cancelStabilityConfirmation(screenIndex)
        stabilityRunnables[screenIndex] = Runnable {
            if (generation != screenGenerations[screenIndex] || !isAdded) return@Runnable
            val p = players[screenIndex] ?: return@Runnable
            val state = screenStates[screenIndex]
            if (state.channelIndex >= 0 && p.isPlaying && p.playbackState == Player.STATE_READY) {
                state.retryCount = 0
                state.isAutoSwitching = false
                state.hlsFallbackAttempted = false
                triedSourcesPerScreen[screenIndex].clear()
                SourceHealthStore.markSuccess(
                    channelKey = getChannelKey(state.channelIndex),
                    sourceIndex = state.currentSourceIndex,
                    url = state.channelUrl
                )
                val stableMime = state.mimeType
                if (!stableMime.isNullOrBlank() && state.channelUrl.isNotEmpty()) {
                    RedirectResolver.cacheDetectedMimeType(
                        originalUrl = state.channelUrl,
                        resolvedUrl = state.resolvedUrl.ifEmpty { state.channelUrl },
                        mimeType = stableMime
                    )
                }
            }
        }
        handler.postDelayed(stabilityRunnables[screenIndex]!!, STABILITY_CONFIRM_MS)
    }

    private fun cancelStabilityConfirmation(screenIndex: Int) {
        stabilityRunnables[screenIndex]?.let { handler.removeCallbacks(it) }
        stabilityRunnables[screenIndex] = null
    }

    private fun handleScreenFailure(
        screenIndex: Int,
        reason: String,
        error: PlaybackException?,
        isTransient: Boolean,
        allowRetry: Boolean = true
    ) {
        val state = screenStates[screenIndex]
        if (state.channelIndex < 0) return

        val generation = screenGenerations[screenIndex]
        val sources = getSourcesForChannel(state.channelIndex)
        val hasMulti = sources.size > 1

        // Layer 3 fallback: retry once as explicit HLS on 3003 container-unsupported errors
        // (e.g. extensionless HLS streams when Content-Type was absent or resolver timed out).
        if (error?.errorCode == PlaybackException.ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED &&
            !state.hlsFallbackAttempted &&
            state.mimeType != MimeTypes.APPLICATION_M3U8 &&
            state.channelUrl.isNotEmpty()
        ) {
            val cleanUrl = TvPlayerCore.parseStreamUrl(state.channelUrl, userAgent).url
            val scheme = cleanUrl.substringBefore("://", "").lowercase()
            if (scheme == "http" || scheme == "https") {
                state.hlsFallbackAttempted = true
                state.isLoading = true
                state.hasError = false
                updateScreenOverlay(screenIndex)
                val fallbackUrl = state.resolvedUrl.ifEmpty { null }
                NativeLogger.w(
                    TAG,
                    "屏幕 $screenIndex 检测到 3003 容器无法识别，尝试以 HLS 模式兜底重试: ${fallbackUrl ?: state.channelUrl}"
                )
                playUrlOnScreen(
                    screenIndex = screenIndex,
                    rawUrl = state.channelUrl,
                    expectedGeneration = generation,
                    preResolvedUrl = fallbackUrl,
                    preResolvedMimeType = MimeTypes.APPLICATION_M3U8
                )
                return
            }
        }

        if (state.channelUrl.isNotEmpty()) {
            RedirectResolver.clearCache(state.channelUrl)
        }

        val maxRetries = when {
            !allowRetry -> 0
            !hasMulti -> MAX_RETRIES_SINGLE
            !isTransient || state.isAutoSwitching -> 0
            else -> 1
        }

        if (state.retryCount < maxRetries && state.channelUrl.isNotEmpty()) {
            state.retryCount++
            state.isLoading = true
            state.hasError = false
            updateScreenOverlay(screenIndex)

            val delayMs = if (state.retryCount == 1) 800L else 1600L
            retryRunnables[screenIndex]?.let { handler.removeCallbacks(it) }
            retryRunnables[screenIndex] = Runnable {
                if (generation == screenGenerations[screenIndex] && state.channelIndex >= 0) {
                    playUrlOnScreen(
                        screenIndex = screenIndex,
                        rawUrl = state.channelUrl,
                        expectedGeneration = generation,
                        forceFreshRedirect = true
                    )
                }
            }
            handler.postDelayed(retryRunnables[screenIndex]!!, delayMs)
            return
        }

        if (!hasMulti) {
            finishScreenFailure(screenIndex)
            return
        }

        // Multi-source circular concurrent failover
        SourceHealthStore.markFailed(state.channelUrl)
        triedSourcesPerScreen[screenIndex].add(state.currentSourceIndex)

        val candidates = SourceHealthStore.buildCandidateOrder(
            sources = sources,
            currentIndex = state.currentSourceIndex,
            direction = 1,
            excludeIndexes = triedSourcesPerScreen[screenIndex]
        )

        if (candidates.isEmpty()) {
            NativeLogger.e(TAG, "屏幕 $screenIndex 所有 ${sources.size} 个源均不可用")
            finishScreenFailure(screenIndex)
            return
        }

        val baseName = channelNames.getOrElse(state.channelIndex) { state.channelName }
        state.isLoading = true
        state.hasError = false
        updateScreenOverlay(screenIndex)

        SourceHealthStore.backgroundExecutor.execute {
            val hit = SourceHealthStore.findFirstAvailableSource(
                sources = sources,
                candidates = candidates,
                userAgent = userAgent,
                isCancelled = { generation != screenGenerations[screenIndex] || !isAdded },
                onChecking = { checkingIdx ->
                    activity?.runOnUiThread {
                        if (generation == screenGenerations[screenIndex] && isAdded && view != null) {
                            state.channelName = "$baseName (检测 ${checkingIdx + 1}/${sources.size})"
                            updateScreenOverlay(screenIndex)
                        }
                    }
                }
            )

            activity?.runOnUiThread {
                if (generation != screenGenerations[screenIndex] || !isAdded || view == null) {
                    return@runOnUiThread
                }
                state.channelName = baseName
                if (hit != null) {
                    val (hitIndex, probeResult) = hit
                    NativeLogger.i(TAG, "屏幕 $screenIndex 自动切换到可用源 ${hitIndex + 1}/${sources.size}")
                    state.currentSourceIndex = hitIndex
                    state.retryCount = 0
                    state.isAutoSwitching = true
                    state.channelUrl = sources[hitIndex]
                    state.resolvedUrl = ""
                    state.mimeType = null
                    state.hlsFallbackAttempted = false
                    state.isLoading = true
                    state.hasError = false
                    updateScreenOverlay(screenIndex)
                    playUrlOnScreen(
                        screenIndex = screenIndex,
                        rawUrl = state.channelUrl,
                        expectedGeneration = generation,
                        preResolvedUrl = probeResult.resolvedUrl,
                        preResolvedMimeType = probeResult.mimeType
                    )
                } else {
                    finishScreenFailure(screenIndex)
                }
            }
        }
    }

    private fun finishScreenFailure(index: Int) {
        cancelScreenTimers(index)
        players[index]?.stop()
        players[index]?.clearMediaItems()
        decoderPool.release(index)
        videoDecoders[index] = null
        screenStates[index].isLoading = false
        screenStates[index].hasError = true
        updateScreenOverlay(index)
    }

    private fun playChannelOnScreen(
        screenIndex: Int,
        channelIndex: Int,
        sourceIndex: Int = 0,
        explicitSource: Boolean = false,
        startDelayMs: Long = 0L
    ) {
        if (screenIndex !in 0..3) return
        if (channelIndex !in channelUrls.indices) return

        screenGenerations[screenIndex]++
        val generation = screenGenerations[screenIndex]
        cancelScreenTimers(screenIndex)
        triedSourcesPerScreen[screenIndex].clear()

        (activity as? MainActivity)?.addWatchHistory(channelIndex)

        val sources = getSourcesForChannel(channelIndex)
        val name = channelNames.getOrElse(channelIndex) { "Channel ${channelIndex + 1}" }

        val targetSourceIndex = if (sources.isEmpty()) {
            0
        } else if (explicitSource) {
            sourceIndex.coerceIn(0, sources.size - 1)
        } else {
            SourceHealthStore.getInitialSourceIndex(
                channelKey = getChannelKey(channelIndex),
                sources = sources,
                requestedIndex = sourceIndex
            ).coerceIn(0, sources.size - 1)
        }

        val url = if (sources.isNotEmpty()) sources[targetSourceIndex] else channelUrls[channelIndex]

        decoderPool.begin(screenIndex)
        if (players[screenIndex] == null) initializePlayer(screenIndex)
        screenStates[screenIndex].apply {
            this.channelIndex = channelIndex
            this.channelName = name
            this.channelUrl = url
            this.resolvedUrl = ""
            this.mimeType = null
            this.hlsFallbackAttempted = false
            this.isLoading = true
            this.hasError = false
            this.videoWidth = 0
            this.videoHeight = 0
            this.retryCount = 0
            this.currentSourceIndex = targetSourceIndex
            this.isAutoSwitching = false
        }

        updateScreenOverlay(screenIndex)
        if (startDelayMs == 0L) {
            playUrlOnScreen(screenIndex, url, expectedGeneration = generation)
        } else {
            // Some TVs reject even the second hardware decoder when all four
            // codecs allocate surfaces concurrently during restore.
            handler.postDelayed({
                if (!hasPausedOnce && screenGenerations[screenIndex] == generation) {
                    playUrlOnScreen(screenIndex, url, expectedGeneration = generation)
                }
            }, startDelayMs)
        }
    }

    private fun playUrlOnScreen(
        screenIndex: Int,
        rawUrl: String,
        expectedGeneration: Long = screenGenerations[screenIndex],
        forceFreshRedirect: Boolean = false,
        preResolvedUrl: String? = null,
        preResolvedMimeType: String? = null
    ) {
        scheduleBufferingTimeout(screenIndex, expectedGeneration)
        val parsed = TvPlayerCore.parseStreamUrl(rawUrl, userAgent)

        fun startOnMainThread(resolvedUrl: String, mimeType: String?) {
            if (expectedGeneration != screenGenerations[screenIndex] || !isAdded || view == null) return
            val exoPlayer = players[screenIndex] ?: return
            val ctx = context ?: return
            if (resolvedUrl.isEmpty()) {
                handleScreenFailure(screenIndex, "Empty URL", null, isTransient = false)
                return
            }

            screenStates[screenIndex].resolvedUrl = resolvedUrl
            screenStates[screenIndex].mimeType = mimeType
            autoSelectedAudioGenerations[screenIndex] = -1L
            videoDecoders[screenIndex] = null
            TvPlayerCore.clearAudioTrackOverrides(exoPlayer, disabled = screenIndex != activeScreenIndex)

            if (TvPlayerCore.isRtspUrl(resolvedUrl) || parsed.headers.isNotEmpty() || parsed.userAgent != userAgent) {
                val mediaSource = TvPlayerCore.createMediaSource(
                    context = ctx,
                    resolvedUrl = resolvedUrl,
                    userAgent = parsed.userAgent,
                    extraHeaders = parsed.headers,
                    mimeType = mimeType
                )
                exoPlayer.setMediaSource(mediaSource)
            } else {
                exoPlayer.setMediaItem(TvPlayerCore.buildMediaItem(resolvedUrl, mimeType))
            }
            exoPlayer.prepare()
            exoPlayer.playWhenReady = true
            applyAudioToScreen(screenIndex)
        }

        if (!preResolvedUrl.isNullOrEmpty()) {
            startOnMainThread(preResolvedUrl, preResolvedMimeType)
            return
        }

        SourceHealthStore.backgroundExecutor.execute {
            if (expectedGeneration != screenGenerations[screenIndex]) return@execute
            val resolved = RedirectResolver.resolveStream(
                url = rawUrl,
                useCache = !forceFreshRedirect,
                userAgent = parsed.userAgent
            )
            if (expectedGeneration != screenGenerations[screenIndex]) return@execute

            if (RedirectResolver.isSocketStreamProtocol(resolved.url)) {
                val reach = RedirectResolver.checkSocketReachable(resolved.url)
                if (expectedGeneration != screenGenerations[screenIndex]) return@execute
                if (!reach.available) {
                    NativeLogger.w(
                        TAG,
                        "屏幕 $screenIndex 流主机不可达 (${reach.reason}, ${reach.latencyMs}ms): ${resolved.url}"
                    )
                    activity?.runOnUiThread {
                        if (expectedGeneration != screenGenerations[screenIndex] || !isAdded || view == null) {
                            return@runOnUiThread
                        }
                        cancelBufferingTimeout(screenIndex)
                        handleScreenFailure(
                            screenIndex = screenIndex,
                            reason = "无法连接服务器 (${reach.reason})",
                            error = null,
                            isTransient = false,
                            allowRetry = false
                        )
                    }
                    return@execute
                }
            }

            val effectiveMimeType = preResolvedMimeType ?: resolved.mimeType
            activity?.runOnUiThread {
                startOnMainThread(resolved.url, effectiveMimeType)
            }
        }
    }

    private fun clearScreen(screenIndex: Int) {
        if (screenIndex !in 0..3) return

        screenGenerations[screenIndex]++
        cancelScreenTimers(screenIndex)
        triedSourcesPerScreen[screenIndex].clear()

        releasePlayer(screenIndex)

        screenStates[screenIndex].apply {
            channelIndex = -1
            channelName = ""
            channelUrl = ""
            resolvedUrl = ""
            mimeType = null
            hlsFallbackAttempted = false
            isLoading = false
            hasError = false
            videoWidth = 0
            videoHeight = 0
            retryCount = 0
            currentSourceIndex = 0
            isAutoSwitching = false
        }

        updateScreenOverlay(screenIndex)
        resumeScreens[screenIndex] = null
        onResumeStateChanged?.invoke()
    }

    private fun setActiveScreen(index: Int) {
        if (index !in 0..3) return
        if (screenStates[index].channelIndex < 0) return
        if (index == activeScreenIndex) return

        val previousActive = activeScreenIndex
        activeScreenIndex = index

        applyAudioToScreen(previousActive)
        applyAudioToScreen(activeScreenIndex)
        updateAllScreenOverlays()
        if (resumeScreens.any { it != null }) onResumeStateChanged?.invoke()

        if (isAdded) {
            Toast.makeText(
                requireContext(),
                getString(R.string.screen_activated, index + 1),
                Toast.LENGTH_SHORT
            ).show()
        }
    }

    private fun updateAllScreenOverlays() {
        for (i in 0..3) {
            updateScreenOverlay(i)
        }
    }

    private fun updateScreenOverlay(index: Int) {
        val overlay = overlays[index] ?: return
        val state = screenStates[index]
        val isFocused = index == focusedScreenIndex
        val isActive = index == activeScreenIndex && state.channelIndex >= 0

        activity?.runOnUiThread {
            if (!isAdded || view == null) return@runOnUiThread

            overlay.findViewById<View>(R.id.focus_border)?.visibility =
                if (isFocused) View.VISIBLE else View.GONE
            overlay.findViewById<View>(R.id.active_border)?.visibility = View.GONE
            overlay.findViewById<View>(R.id.screen_badge)?.visibility = View.GONE

            val loadingIndicator = overlay.findViewById<ProgressBar>(R.id.loading_indicator)
            val emptyPlaceholder = overlay.findViewById<View>(R.id.empty_placeholder)
            val errorContainer = overlay.findViewById<View>(R.id.error_container)
            val bottomInfo = overlay.findViewById<View>(R.id.bottom_info)
            val channelNameText = overlay.findViewById<TextView>(R.id.channel_name)
            val infoContainer = overlay.findViewById<View>(R.id.info_container)
            val resolutionText = overlay.findViewById<TextView>(R.id.resolution_text)
            val audioIcon = overlay.findViewById<ImageView>(R.id.audio_icon)
            val emptyHint = overlay.findViewById<TextView>(R.id.empty_hint)
            val emptyIcon = overlay.findViewById<ImageView>(R.id.empty_icon)

            when {
                state.channelIndex < 0 -> {
                    emptyPlaceholder?.visibility = View.VISIBLE
                    loadingIndicator?.visibility = View.GONE
                    errorContainer?.visibility = View.GONE
                    bottomInfo?.visibility = View.GONE
                    infoContainer?.visibility = View.GONE
                    emptyHint?.text = if (isFocused) getString(R.string.press_ok_to_add_channel) else ""
                    emptyIcon?.setColorFilter(if (isFocused) 0xFF00BCD4.toInt() else 0xFF666666.toInt())
                }
                state.hasError -> {
                    emptyPlaceholder?.visibility = View.GONE
                    loadingIndicator?.visibility = View.GONE
                    errorContainer?.visibility = View.VISIBLE
                    bottomInfo?.visibility = if (showChannelName) View.VISIBLE else View.GONE
                    channelNameText?.text = state.channelName
                    infoContainer?.visibility = View.GONE
                }
                state.isLoading -> {
                    emptyPlaceholder?.visibility = View.GONE
                    loadingIndicator?.visibility = View.VISIBLE
                    errorContainer?.visibility = View.GONE
                    bottomInfo?.visibility = if (showChannelName) View.VISIBLE else View.GONE
                    channelNameText?.text = state.channelName
                    infoContainer?.visibility = View.GONE
                }
                else -> {
                    emptyPlaceholder?.visibility = View.GONE
                    loadingIndicator?.visibility = View.GONE
                    errorContainer?.visibility = View.GONE
                    bottomInfo?.visibility = if (showChannelName) View.VISIBLE else View.GONE
                    channelNameText?.text = state.channelName

                    if (state.videoWidth > 0 && state.videoHeight > 0) {
                        infoContainer?.visibility = View.VISIBLE
                        resolutionText?.text = "${state.videoWidth}x${state.videoHeight}"
                        audioIcon?.visibility = if (isActive) View.VISIBLE else View.GONE
                    } else if (isActive) {
                        infoContainer?.visibility = View.VISIBLE
                        resolutionText?.text = ""
                        audioIcon?.visibility = View.VISIBLE
                    } else {
                        infoContainer?.visibility = View.GONE
                    }
                }
            }
        }
    }

    // ==================== 按键处理 ====================

    private fun handleKeyDown(keyCode: Int, event: KeyEvent): Boolean {
        if (ignoreInitialKeyEvents) {
            if (System.currentTimeMillis() - initTime < 500) {
                return true
            }
            ignoreInitialKeyEvents = false
        }

        if (channelSelectorVisible) {
            return handleSelectorKeyDown(keyCode)
        }

        when (keyCode) {
            KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER -> {
                if (okKeyDownTime == 0L) {
                    okKeyDownTime = System.currentTimeMillis()
                    longPressHandled = false
                    okLongPressRunnable?.let { handler.removeCallbacks(it) }
                    okLongPressRunnable = Runnable {
                        if (okKeyDownTime > 0 && !longPressHandled) {
                            longPressHandled = true
                            handleLongPressOk()
                        }
                    }
                    handler.postDelayed(okLongPressRunnable!!, LONG_PRESS_THRESHOLD)
                }
                return true
            }
            KeyEvent.KEYCODE_DPAD_UP -> {
                moveFocus(0, -1)
                return true
            }
            KeyEvent.KEYCODE_DPAD_DOWN -> {
                moveFocus(0, 1)
                return true
            }
            KeyEvent.KEYCODE_DPAD_LEFT -> {
                if (leftKeyDownTime == 0L) {
                    leftKeyDownTime = System.currentTimeMillis()
                    navLongPressHandled = false
                    leftLongPressRunnable?.let { handler.removeCallbacks(it) }
                    leftLongPressRunnable = Runnable {
                        if (leftKeyDownTime > 0 && !navLongPressHandled) {
                            navLongPressHandled = true
                            switchSourceOnFocusedScreen(-1)
                        }
                    }
                    handler.postDelayed(leftLongPressRunnable!!, LONG_PRESS_THRESHOLD)
                }
                return true
            }
            KeyEvent.KEYCODE_DPAD_RIGHT -> {
                if (rightKeyDownTime == 0L) {
                    rightKeyDownTime = System.currentTimeMillis()
                    navLongPressHandled = false
                    rightLongPressRunnable?.let { handler.removeCallbacks(it) }
                    rightLongPressRunnable = Runnable {
                        if (rightKeyDownTime > 0 && !navLongPressHandled) {
                            navLongPressHandled = true
                            switchSourceOnFocusedScreen(1)
                        }
                    }
                    handler.postDelayed(rightLongPressRunnable!!, LONG_PRESS_THRESHOLD)
                }
                return true
            }
            KeyEvent.KEYCODE_BACK, KeyEvent.KEYCODE_ESCAPE -> return handleBackKey()
            KeyEvent.KEYCODE_CHANNEL_UP, KeyEvent.KEYCODE_PAGE_UP -> {
                switchChannelOnFocusedScreen(-1)
                return true
            }
            KeyEvent.KEYCODE_CHANNEL_DOWN, KeyEvent.KEYCODE_PAGE_DOWN -> {
                switchChannelOnFocusedScreen(1)
                return true
            }
            KeyEvent.KEYCODE_VOLUME_UP, KeyEvent.KEYCODE_VOLUME_DOWN -> return false
            KeyEvent.KEYCODE_MENU, KeyEvent.KEYCODE_INFO -> {
                toggleControls()
                return true
            }
        }

        showControls()
        return false
    }

    private fun handleKeyUp(keyCode: Int, event: KeyEvent): Boolean {
        if (channelSelectorVisible) {
            return true
        }
        when (keyCode) {
            KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER -> {
                okLongPressRunnable?.let { handler.removeCallbacks(it) }
                okLongPressRunnable = null
                val pressDuration = System.currentTimeMillis() - okKeyDownTime
                okKeyDownTime = 0L

                if (longPressHandled) {
                    longPressHandled = false
                    return true
                }
                if (pressDuration < LONG_PRESS_THRESHOLD) {
                    handleShortPressOk()
                }
                return true
            }
            KeyEvent.KEYCODE_DPAD_LEFT -> {
                leftLongPressRunnable?.let { handler.removeCallbacks(it) }
                leftLongPressRunnable = null
                if (leftKeyDownTime > 0) {
                    leftKeyDownTime = 0L
                    if (!navLongPressHandled) moveFocus(-1, 0)
                    navLongPressHandled = false
                }
                return true
            }
            KeyEvent.KEYCODE_DPAD_RIGHT -> {
                rightLongPressRunnable?.let { handler.removeCallbacks(it) }
                rightLongPressRunnable = null
                if (rightKeyDownTime > 0) {
                    rightKeyDownTime = 0L
                    if (!navLongPressHandled) moveFocus(1, 0)
                    navLongPressHandled = false
                }
                return true
            }
        }
        return false
    }

    private fun switchSourceOnFocusedScreen(direction: Int) {
        val index = focusedScreenIndex
        val state = screenStates[index]
        if (state.channelIndex < 0) return

        val sources = getSourcesForChannel(state.channelIndex)
        if (sources.size <= 1) {
            if (isAdded) {
                Toast.makeText(requireContext(), "当前频道只有一个源", Toast.LENGTH_SHORT).show()
            }
            return
        }

        val newSourceIndex = (state.currentSourceIndex + direction + sources.size) % sources.size
        playChannelOnScreen(index, state.channelIndex, newSourceIndex, explicitSource = true)

        val directionStr = if (direction > 0) "下一个" else "上一个"
        if (isAdded) {
            Toast.makeText(
                requireContext(),
                "切换到${directionStr}源 (${newSourceIndex + 1}/${sources.size})",
                Toast.LENGTH_SHORT
            ).show()
        }
    }

    private fun moveFocus(dx: Int, dy: Int) {
        val col = (focusedScreenIndex % 2 + dx).coerceIn(0, 1)
        val row = (focusedScreenIndex / 2 + dy).coerceIn(0, 1)
        val newIndex = row * 2 + col

        if (newIndex != focusedScreenIndex) {
            focusedScreenIndex = newIndex
            if (screenStates[newIndex].channelIndex >= 0) {
                setActiveScreen(newIndex)
            }
            updateAllScreenOverlays()
            showControls()
        }
    }

    private fun handleShortPressOk() {
        val currentState = screenStates[focusedScreenIndex]
        if (currentState.channelIndex < 0) {
            showChannelSelector(focusedScreenIndex)
        } else {
            setActiveScreen(focusedScreenIndex)
        }
        showControls()
    }

    private fun handleLongPressOk() {
        if (focusedScreenIndex == activeScreenIndex) {
            for (i in 0..3) {
                if (i != focusedScreenIndex && screenStates[i].channelIndex >= 0) {
                    setActiveScreen(i)
                    break
                }
            }
        }

        clearScreen(focusedScreenIndex)
        if (isAdded) {
            Toast.makeText(
                requireContext(),
                getString(R.string.screen_cleared, focusedScreenIndex + 1),
                Toast.LENGTH_SHORT
            ).show()
        }
    }

    private fun switchChannelOnFocusedScreen(direction: Int) {
        if (channelUrls.isEmpty()) return
        val currentState = screenStates[focusedScreenIndex]
        val currentIdx = if (currentState.channelIndex >= 0) {
            currentState.channelIndex
        } else {
            screenStates[activeScreenIndex].channelIndex.coerceAtLeast(0)
        }
        val newIndex = (currentIdx + direction + channelUrls.size) % channelUrls.size
        playChannelOnScreen(focusedScreenIndex, newIndex)
        showControls()
    }

    fun handleBackKey(): Boolean {
        if (channelSelectorVisible) {
            hideChannelSelector()
            return true
        }

        val activeState = screenStates[activeScreenIndex]
        if (activeState.channelIndex >= 0) {
            onExitToNormalPlayer?.invoke(activeState.channelIndex, activeState.currentSourceIndex)
        } else {
            onCloseListener?.invoke()
        }
        return true
    }

    // ==================== 控制栏 ====================

    private fun showControls() {
        if (!controlsVisible) {
            controlsVisible = true
            topBar.visibility = View.VISIBLE
            bottomBar.visibility = View.VISIBLE
        }
        hideControlsRunnable?.let { handler.removeCallbacks(it) }
        hideControlsRunnable = Runnable { hideControls() }
        handler.postDelayed(hideControlsRunnable!!, CONTROLS_HIDE_DELAY)
    }

    private fun hideControls() {
        controlsVisible = false
        topBar.visibility = View.GONE
        bottomBar.visibility = View.GONE
    }

    private fun toggleControls() {
        if (controlsVisible) hideControls() else showControls()
    }

    // ==================== 生命周期 ====================

    override fun onResume() {
        super.onResume()
        activity?.window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

        if (!hasPausedOnce) return
        hasPausedOnce = false

        for (i in 0..3) {
            val state = screenStates[i]
            if (state.channelIndex >= 0) {
                players[i]?.let { p ->
                    if (p.playbackState == Player.STATE_IDLE || p.playbackState == Player.STATE_ENDED) {
                        playChannelOnScreen(i, state.channelIndex, state.currentSourceIndex, explicitSource = true)
                    } else {
                        p.play()
                    }
                } ?: run {
                    initializePlayer(i)
                    playChannelOnScreen(i, state.channelIndex, state.currentSourceIndex, explicitSource = true)
                }
            }
        }
    }

    override fun onPause() {
        super.onPause()
        hasPausedOnce = true
        for (i in 0..3) {
            cancelBufferingTimeout(i)
            cancelStabilityConfirmation(i)
            players[i]?.pause()
        }
    }

    override fun onDestroyView() {
        super.onDestroyView()
        for (i in 0..3) {
            screenGenerations[i]++
        }
        handler.removeCallbacksAndMessages(null)
        hideControlsRunnable = null
        okLongPressRunnable = null
        leftLongPressRunnable = null
        rightLongPressRunnable = null

        pendingLogoTargets.clear()
        imageExecutor?.shutdownNow()
        imageExecutor = null
        assetExecutor?.shutdownNow()
        assetExecutor = null

        // Stop feeding all codecs before waiting for individual releases.
        players.forEach { it?.stop() }
        players.indices.forEach(::releasePlayer)

        activity?.window?.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    private fun releasePlayer(index: Int) {
        val player = players[index]
        players[index] = null
        volumeBoostControllers[index].release()
        decoderPool.release(index)
        videoDecoders[index] = null
        playerViews[index]?.player = null
        player?.release()
    }

    fun setVolumeBoost(db: Int) {
        volumeBoostDb = db
        applyAudioToAllScreens()
    }

    // ==================== 台标图片加载（本地内置 WebP 兜底 + 并发合并回调 + LruCache） ====================

    private fun isLogoUrlInFailCooldown(url: String): Boolean {
        val failedAt = failedLogoTimestamps[url] ?: return false
        if (System.currentTimeMillis() - failedAt < LOGO_FAIL_COOLDOWN_MS) {
            return true
        }
        failedLogoTimestamps.remove(url)
        return false
    }

    private fun decodeSampledLogo(bytes: ByteArray): Bitmap? {
        val boundsOpts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, boundsOpts)
        val rawW = boundsOpts.outWidth
        val rawH = boundsOpts.outHeight
        if (rawW <= 0 || rawH <= 0) return null

        var sampleSize = 1
        while (rawW / sampleSize > MAX_LOGO_DIMENSION_PX || rawH / sampleSize > MAX_LOGO_DIMENSION_PX) {
            sampleSize *= 2
        }

        val decodeOpts = BitmapFactory.Options().apply {
            inSampleSize = sampleSize
        }
        return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, decodeOpts)
    }

    // Reads Flutter-bundled local channel logo WebP assets under assets/icons/img/ directly from APK in < 1ms
    private fun loadFlutterAssetBitmap(assetPath: String): Bitmap? {
        val appCtx = context?.applicationContext ?: return null
        val cleanPath = assetPath.trimStart('/')
        return try {
            appCtx.assets.open("flutter_assets/$cleanPath").use { input ->
                val bytes = input.readBytes()
                if (bytes.isEmpty()) null else decodeSampledLogo(bytes)
            }
        } catch (_: Exception) {
            null
        }
    }

    private fun fetchNetworkLogoBitmap(url: String): Bitmap? {
        val request = Request.Builder()
            .url(url)
            .header("User-Agent", userAgent)
            .header("Accept", "image/webp,image/png,image/jpeg,image/*;q=0.8")
            .build()
        return TvPlayerCore.logoClient.newCall(request).execute().use { response ->
            if (!response.isSuccessful) return null
            val contentType = response.header("Content-Type")?.lowercase() ?: ""
            if (contentType.contains("text/html") || contentType.contains("svg")) {
                return null
            }
            val bytes = response.body?.bytes() ?: return null
            if (bytes.isEmpty()) return null
            decodeSampledLogo(bytes)
        }
    }

    private fun applyBitmapToView(bitmap: Bitmap, imageView: ImageView, defaultView: ImageView) {
        imageView.setImageBitmap(bitmap)
        imageView.visibility = View.VISIBLE
        defaultView.visibility = View.GONE
    }

    private fun showDefaultLogo(imageView: ImageView, defaultView: ImageView) {
        imageView.setImageDrawable(null)
        imageView.visibility = View.GONE
        defaultView.visibility = View.VISIBLE
    }

    private fun loadChannelLogo(
        primaryUrl: String,
        fallbackAsset: String,
        imageView: ImageView,
        defaultView: ImageView
    ) {
        val trimmedPrimary = primaryUrl.trim()
        val trimmedFallback = fallbackAsset.trim()
        val tagKey = "$trimmedPrimary|$trimmedFallback"
        imageView.tag = tagKey

        val primaryIsAsset = trimmedPrimary.startsWith("assets/")
        val primaryIsHttp = trimmedPrimary.startsWith("http://", ignoreCase = true) ||
            trimmedPrimary.startsWith("https://", ignoreCase = true)
        val fallbackIsAsset = trimmedFallback.startsWith("assets/")

        // 1. Immediate memory cache hit on primary logo
        if (trimmedPrimary.isNotEmpty()) {
            val primaryKey = if (primaryIsAsset) "asset:$trimmedPrimary" else trimmedPrimary
            val cachedPrimary = imageCache.get(primaryKey)
            if (cachedPrimary != null) {
                applyBitmapToView(cachedPrimary, imageView, defaultView)
                return
            }
        }

        // 2. Show cached local fallback immediately (zero blank grey flicker) while network logo fetches
        val fallbackCacheKey = if (fallbackIsAsset) "asset:$trimmedFallback" else ""
        val cachedFallback = if (fallbackCacheKey.isNotEmpty()) imageCache.get(fallbackCacheKey) else null
        if (cachedFallback != null) {
            applyBitmapToView(cachedFallback, imageView, defaultView)
        } else {
            showDefaultLogo(imageView, defaultView)
        }

        // 3. If primary itself is a local APK asset, decode on dedicated fast assetExecutor
        if (primaryIsAsset) {
            enqueueLogoLoad(
                cacheKey = "asset:$trimmedPrimary",
                target = LogoTarget(WeakReference(imageView), WeakReference(defaultView), tagKey),
                useAssetPool = true
            ) {
                loadFlutterAssetBitmap(trimmedPrimary)
            }
            return
        }

        // 4. Load local APK fallback asset on dedicated fast pool so slow network URLs never block local logos
        if (fallbackIsAsset && cachedFallback == null) {
            enqueueLogoLoad(
                cacheKey = fallbackCacheKey,
                target = LogoTarget(WeakReference(imageView), WeakReference(defaultView), tagKey),
                useAssetPool = true
            ) {
                loadFlutterAssetBitmap(trimmedFallback)
            }
        }

        // 5. Fetch remote M3U logo in parallel (coalesced per URL; upgrades fallback when ready)
        if (primaryIsHttp && !isLogoUrlInFailCooldown(trimmedPrimary)) {
            enqueueLogoLoad(
                cacheKey = trimmedPrimary,
                target = LogoTarget(WeakReference(imageView), WeakReference(defaultView), tagKey),
                useAssetPool = false
            ) {
                fetchNetworkLogoBitmap(trimmedPrimary)
            }
        }
    }

    /**
     * Coalesces concurrent requests (both preload and visible ViewHolders) by cacheKey so every
     * waiting ImageView is updated once the single fetch finishes (fixes preload vs bind race).
     */
    private fun enqueueLogoLoad(
        cacheKey: String,
        target: LogoTarget?,
        useAssetPool: Boolean,
        loader: () -> Bitmap?
    ) {
        if (imageCache.get(cacheKey) != null) {
            val cached = imageCache.get(cacheKey)
            if (cached != null && target != null) {
                val iv = target.imageViewRef.get()
                val dv = target.defaultViewRef.get()
                if (iv != null && dv != null && iv.tag == target.expectedTag) {
                    applyBitmapToView(cached, iv, dv)
                }
            }
            return
        }

        var shouldStartLoad = false
        synchronized(pendingLogoTargets) {
            val existing = pendingLogoTargets[cacheKey]
            if (existing != null) {
                if (target != null) existing.add(target)
            } else {
                val list = mutableListOf<LogoTarget>()
                if (target != null) list.add(target)
                pendingLogoTargets[cacheKey] = list
                shouldStartLoad = true
            }
        }

        if (!shouldStartLoad) return

        val executor = if (useAssetPool) assetExecutor else imageExecutor
        if (executor == null || executor.isShutdown) {
            pendingLogoTargets.remove(cacheKey)
            return
        }

        executor.execute {
            val bitmap = try {
                loader()
            } catch (_: Exception) {
                null
            }

            if (bitmap != null) {
                imageCache.put(cacheKey, bitmap)
                failedLogoTimestamps.remove(cacheKey)
            } else if (!useAssetPool) {
                failedLogoTimestamps[cacheKey] = System.currentTimeMillis()
            }

            val targets = synchronized(pendingLogoTargets) {
                pendingLogoTargets.remove(cacheKey)?.toList() ?: emptyList()
            }

            if (bitmap != null && targets.isNotEmpty()) {
                handler.post {
                    if (!isAdded || view == null) return@post
                    for (t in targets) {
                        val iv = t.imageViewRef.get() ?: continue
                        val dv = t.defaultViewRef.get() ?: continue
                        if (iv.tag == t.expectedTag) {
                            // Never downgrade an already-displayed primary network logo with a late fallback
                            if (useAssetPool) {
                                val primaryUrl = t.expectedTag.substringBefore('|')
                                if (primaryUrl.startsWith("http", ignoreCase = true) &&
                                    imageCache.get(primaryUrl) != null
                                ) {
                                    continue
                                }
                            }
                            applyBitmapToView(bitmap, iv, dv)
                        }
                    }
                }
            }
        }
    }

    private fun preloadLogos(startIndex: Int, count: Int) {
        val endIndex = minOf(startIndex + count, cachedFilteredChannels.size)
        for (i in startIndex until endIndex) {
            val channelIndex = cachedFilteredChannels[i]
            val fallbackAsset = channelFallbackLogos.getOrElse(channelIndex) { "" }.trim()
            if (fallbackAsset.startsWith("assets/")) {
                val assetKey = "asset:$fallbackAsset"
                if (imageCache.get(assetKey) == null) {
                    enqueueLogoLoad(assetKey, target = null, useAssetPool = true) {
                        loadFlutterAssetBitmap(fallbackAsset)
                    }
                }
            }

            val logoUrl = channelLogos.getOrElse(channelIndex) { "" }.trim()
            if (logoUrl.startsWith("http://", ignoreCase = true) ||
                logoUrl.startsWith("https://", ignoreCase = true)
            ) {
                if (imageCache.get(logoUrl) == null && !isLogoUrlInFailCooldown(logoUrl)) {
                    enqueueLogoLoad(logoUrl, target = null, useAssetPool = false) {
                        fetchNetworkLogoBitmap(logoUrl)
                    }
                }
            }
        }
    }

    // ==================== 频道选择器 ====================

    private fun buildCategoryData() {
        selectorCategories.clear()
        selectorCategories.add(
            SelectorCategory(
                title = getString(R.string.all_channels),
                rawGroup = null,
                count = channelUrls.size,
                isAll = true
            )
        )

        val favIndices = TvPlayerSessionStore.getFavoriteSnapshot().filter { it in channelUrls.indices }
        if (favIndices.isNotEmpty()) {
            selectorCategories.add(
                SelectorCategory(
                    title = getString(R.string.favorites_category),
                    rawGroup = null,
                    count = favIndices.size,
                    isFavorites = true
                )
            )
        }

        val uncategorized = getString(R.string.uncategorized)
        val groupOrder = mutableListOf<String>()
        val groupCounts = hashMapOf<String, Int>()
        for (group in channelGroups) {
            if (!groupCounts.containsKey(group)) {
                groupOrder.add(group)
            }
            groupCounts[group] = (groupCounts[group] ?: 0) + 1
        }
        for (rawGroup in groupOrder) {
            selectorCategories.add(
                SelectorCategory(
                    title = rawGroup.ifEmpty { uncategorized },
                    rawGroup = rawGroup,
                    count = groupCounts[rawGroup] ?: 0
                )
            )
        }
    }

    private fun rebuildFilteredChannels() {
        val category = selectorCategories.getOrNull(selectedCategoryIndex)
        cachedFilteredChannels = when {
            category == null || category.isAll -> channelUrls.indices.toList()
            category.isFavorites -> TvPlayerSessionStore.getFavoriteSnapshot().filter { it in channelUrls.indices }
            else -> channelUrls.indices.filter { channelGroups.getOrNull(it) == category.rawGroup }
        }
    }

    private fun showChannelSelector(screenIndex: Int) {
        targetScreenForSelector = screenIndex
        channelSelectorVisible = true
        buildCategoryData()
        selectedCategoryIndex = 0
        categoryFocusIndex = 0
        channelFocusIndex = 0
        isCategoryFocused = true

        selectorScreenTitle.text = getString(R.string.screen_number, screenIndex + 1)
        categoryList.adapter?.notifyDataSetChanged()
        updateChannelGrid()

        channelSelectorPanel.visibility = View.VISIBLE
        hideControls()
    }

    private fun hideChannelSelector() {
        channelSelectorVisible = false
        channelSelectorPanel.visibility = View.GONE
        showControls()
    }

    private fun updateChannelGrid() {
        val category = selectorCategories.getOrNull(selectedCategoryIndex)
        selectorCategoryTitle.text = category?.title ?: getString(R.string.all_channels)
        rebuildFilteredChannels()
        selectorChannelCount.text = getString(R.string.channel_count, cachedFilteredChannels.size)
        channelGrid.adapter?.notifyDataSetChanged()
        // Preload items just beyond initial viewport (visible items bind immediately via coalesced queue)
        preloadLogos(0, 25)
    }

    private fun moveChannelGridFocus(newFocus: Int) {
        if (cachedFilteredChannels.isEmpty()) return
        val clamped = newFocus.coerceIn(0, cachedFilteredChannels.size - 1)
        if (clamped == channelFocusIndex) return
        val oldIndex = channelFocusIndex
        channelFocusIndex = clamped
        channelGrid.adapter?.notifyItemChanged(oldIndex)
        channelGrid.adapter?.notifyItemChanged(channelFocusIndex)
        channelGrid.scrollToPosition(channelFocusIndex)
        preloadLogos(channelFocusIndex, 20)
    }

    private fun handleSelectorKeyDown(keyCode: Int): Boolean {
        val columns = 5
        val pageJump = columns * 3
        when (keyCode) {
            KeyEvent.KEYCODE_BACK, KeyEvent.KEYCODE_ESCAPE -> {
                hideChannelSelector()
                return true
            }
            KeyEvent.KEYCODE_DPAD_LEFT -> {
                if (!isCategoryFocused) {
                    if (channelFocusIndex % columns > 0) {
                        moveChannelGridFocus(channelFocusIndex - 1)
                    } else {
                        val oldChannelFocus = channelFocusIndex
                        isCategoryFocused = true
                        categoryList.adapter?.notifyItemChanged(categoryFocusIndex)
                        channelGrid.adapter?.notifyItemChanged(oldChannelFocus)
                    }
                }
                return true
            }
            KeyEvent.KEYCODE_DPAD_RIGHT -> {
                if (isCategoryFocused) {
                    if (categoryFocusIndex != selectedCategoryIndex) {
                        val oldSelected = selectedCategoryIndex
                        selectedCategoryIndex = categoryFocusIndex
                        categoryList.adapter?.notifyItemChanged(oldSelected)
                        categoryList.adapter?.notifyItemChanged(selectedCategoryIndex)
                        updateChannelGrid()
                    }
                    if (cachedFilteredChannels.isNotEmpty()) {
                        isCategoryFocused = false
                        channelFocusIndex = 0
                        categoryList.adapter?.notifyItemChanged(categoryFocusIndex)
                        channelGrid.adapter?.notifyItemChanged(0)
                        channelGrid.scrollToPosition(0)
                    }
                } else {
                    if (channelFocusIndex % columns < columns - 1 &&
                        channelFocusIndex + 1 < cachedFilteredChannels.size
                    ) {
                        moveChannelGridFocus(channelFocusIndex + 1)
                    }
                }
                return true
            }
            KeyEvent.KEYCODE_DPAD_UP -> {
                if (isCategoryFocused) {
                    if (categoryFocusIndex > 0) {
                        val oldIndex = categoryFocusIndex
                        categoryFocusIndex--
                        categoryList.adapter?.notifyItemChanged(oldIndex)
                        categoryList.adapter?.notifyItemChanged(categoryFocusIndex)
                        categoryList.scrollToPosition(categoryFocusIndex)
                    }
                } else if (channelFocusIndex >= columns) {
                    moveChannelGridFocus(channelFocusIndex - columns)
                }
                return true
            }
            KeyEvent.KEYCODE_DPAD_DOWN -> {
                if (isCategoryFocused) {
                    val maxIndex = (selectorCategories.size - 1).coerceAtLeast(0)
                    if (categoryFocusIndex < maxIndex) {
                        val oldIndex = categoryFocusIndex
                        categoryFocusIndex++
                        categoryList.adapter?.notifyItemChanged(oldIndex)
                        categoryList.adapter?.notifyItemChanged(categoryFocusIndex)
                        categoryList.scrollToPosition(categoryFocusIndex)
                    }
                } else if (channelFocusIndex + columns < cachedFilteredChannels.size) {
                    moveChannelGridFocus(channelFocusIndex + columns)
                }
                return true
            }
            KeyEvent.KEYCODE_PAGE_UP, KeyEvent.KEYCODE_CHANNEL_UP -> {
                if (!isCategoryFocused && cachedFilteredChannels.isNotEmpty()) {
                    moveChannelGridFocus(channelFocusIndex - pageJump)
                }
                return true
            }
            KeyEvent.KEYCODE_PAGE_DOWN, KeyEvent.KEYCODE_CHANNEL_DOWN -> {
                if (!isCategoryFocused && cachedFilteredChannels.isNotEmpty()) {
                    moveChannelGridFocus(channelFocusIndex + pageJump)
                }
                return true
            }
            KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER -> {
                if (isCategoryFocused) {
                    val oldSelected = selectedCategoryIndex
                    selectedCategoryIndex = categoryFocusIndex
                    channelFocusIndex = 0
                    categoryList.adapter?.notifyItemChanged(oldSelected)
                    categoryList.adapter?.notifyItemChanged(selectedCategoryIndex)
                    updateChannelGrid()
                } else if (channelFocusIndex in cachedFilteredChannels.indices) {
                    val channelIndex = cachedFilteredChannels[channelFocusIndex]
                    playChannelOnScreen(targetScreenForSelector, channelIndex)
                    hideChannelSelector()
                }
                return true
            }
        }
        return false
    }

    // ==================== 适配器 ====================

    inner class CategoryAdapter : RecyclerView.Adapter<CategoryAdapter.ViewHolder>() {

        inner class ViewHolder(view: View) : RecyclerView.ViewHolder(view) {
            val indicator: View = view.findViewById(R.id.category_indicator)
            val name: TextView = view.findViewById(R.id.category_name)
            val count: TextView = view.findViewById(R.id.category_count)
        }

        override fun onCreateViewHolder(parent: ViewGroup, viewType: Int): ViewHolder {
            val view = LayoutInflater.from(parent.context)
                .inflate(R.layout.item_category, parent, false)
            return ViewHolder(view)
        }

        override fun onBindViewHolder(holder: ViewHolder, position: Int) {
            val item = selectorCategories.getOrNull(position) ?: return
            val isSelected = position == selectedCategoryIndex
            val isFocused = isCategoryFocused && position == categoryFocusIndex

            holder.name.text = item.title
            holder.count.text = item.count.toString()

            holder.indicator.visibility = if (isSelected) View.VISIBLE else View.INVISIBLE
            holder.name.setTextColor(if (isSelected) 0xFFE91E63.toInt() else Color.WHITE)
            holder.itemView.setBackgroundColor(
                when {
                    isFocused -> 0x33E91E63.toInt()
                    isSelected -> 0x1AE91E63.toInt()
                    else -> Color.TRANSPARENT
                }
            )
        }

        override fun getItemCount(): Int = selectorCategories.size
    }

    inner class ChannelAdapter : RecyclerView.Adapter<ChannelAdapter.ViewHolder>() {

        inner class ViewHolder(view: View) : RecyclerView.ViewHolder(view) {
            val logo: ImageView = view.findViewById(R.id.channel_logo)
            val defaultLogo: ImageView = view.findViewById(R.id.default_logo)
            val playingBadge: TextView? = view.findViewById(R.id.playing_screen_badge)
            val name: TextView = view.findViewById(R.id.channel_name)
            val bgView: View? = view.findViewById(R.id.item_background)
        }

        override fun onCreateViewHolder(parent: ViewGroup, viewType: Int): ViewHolder {
            val view = LayoutInflater.from(parent.context)
                .inflate(R.layout.item_channel_grid, parent, false)
            return ViewHolder(view)
        }

        override fun onBindViewHolder(holder: ViewHolder, position: Int) {
            if (position !in cachedFilteredChannels.indices) return

            val channelIndex = cachedFilteredChannels[position]
            val isFocused = !isCategoryFocused && position == channelFocusIndex

            holder.name.text = channelNames.getOrElse(channelIndex) { "Channel ${channelIndex + 1}" }

            val playingScreenIdx = screenStates.indexOfFirst { it.channelIndex == channelIndex }
            if (playingScreenIdx >= 0) {
                holder.playingBadge?.text = "${playingScreenIdx + 1}"
                holder.playingBadge?.visibility = View.VISIBLE
            } else {
                holder.playingBadge?.visibility = View.GONE
            }

            val logoUrl = channelLogos.getOrElse(channelIndex) { "" }
            val fallbackLogo = channelFallbackLogos.getOrElse(channelIndex) { "" }
            loadChannelLogo(logoUrl, fallbackLogo, holder.logo, holder.defaultLogo)

            holder.bgView?.setBackgroundResource(
                if (isFocused) R.drawable.channel_grid_item_focused else R.drawable.channel_grid_item_bg
            )
        }

        override fun getItemCount(): Int = cachedFilteredChannels.size
    }
}
