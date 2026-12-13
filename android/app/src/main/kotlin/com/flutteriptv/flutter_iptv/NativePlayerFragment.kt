package com.flutteriptv.flutter_iptv

import android.graphics.drawable.GradientDrawable
import android.net.TrafficStats
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.util.Log
import android.view.KeyEvent
import android.view.LayoutInflater
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.ImageButton
import android.widget.ImageView
import android.widget.ProgressBar
import android.widget.SeekBar
import android.widget.TextView
import android.widget.Toast
import androidx.fragment.app.Fragment
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.Timeline
import androidx.media3.common.TrackGroup
import androidx.media3.common.TrackSelectionOverride
import androidx.media3.common.Tracks
import androidx.media3.common.VideoSize
import androidx.media3.datasource.HttpDataSource
import androidx.media3.exoplayer.DecoderReuseEvaluation
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import androidx.recyclerview.widget.LinearLayoutManager
import androidx.recyclerview.widget.RecyclerView
import java.net.URI
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

class NativePlayerFragment : Fragment() {
    private val TAG = "NativePlayerFragment"

    private var player: ExoPlayer? = null
    private lateinit var playerView: PlayerView
    private lateinit var loadingIndicator: ProgressBar
    private lateinit var channelNameText: TextView
    private lateinit var statusText: TextView
    private lateinit var statusIndicator: View
    private lateinit var videoInfoText: TextView
    private lateinit var errorText: TextView
    private lateinit var backButton: ImageButton
    private lateinit var topBar: View
    private lateinit var bottomBar: View

    // EPG views
    private lateinit var epgContainer: View
    private lateinit var epgCurrentContainer: View
    private lateinit var epgNextContainer: View
    private lateinit var epgCurrentTitle: TextView
    private lateinit var epgCurrentTime: TextView
    private lateinit var epgNextTitle: TextView

    // Progress views (DLNA / VOD mode)
    private lateinit var progressContainer: View
    private lateinit var progressBar: SeekBar
    private lateinit var progressCurrent: TextView
    private lateinit var progressDuration: TextView
    private lateinit var helpText: TextView

    // Category panel views
    private lateinit var categoryPanel: View
    private lateinit var categoryListContainer: View
    private lateinit var channelListContainer: View
    private lateinit var categoryList: RecyclerView
    private lateinit var channelList: RecyclerView
    private lateinit var channelListTitle: TextView

    // Number-key jump overlay & Quick Settings menu views
    private lateinit var channelNumberOverlay: View
    private lateinit var channelNumberText: TextView
    private lateinit var channelNumberName: TextView
    private lateinit var quickMenuPanel: View
    private lateinit var quickMenuTitle: TextView
    private lateinit var quickMenuSubtitle: TextView
    private lateinit var quickMenuList: RecyclerView

    // OSD views
    private lateinit var fpsText: TextView
    private lateinit var clockText: TextView
    private lateinit var speedText: TextView
    private lateinit var resolutionText: TextView
    private lateinit var userAgentText: TextView
    private lateinit var favoriteIcon: ImageView
    private lateinit var sourceIndicator: View
    private lateinit var sourceText: TextView

    // Reusable UI objects to avoid per-second allocations
    private val clockDateFormat = SimpleDateFormat("HH:mm:ss", Locale.getDefault())
    private val statusDotDrawable = GradientDrawable().apply {
        shape = GradientDrawable.OVAL
    }

    // Settings
    private var showFps: Boolean = true
    private var showClock: Boolean = true
    private var showNetworkSpeed: Boolean = true
    private var showVideoInfo: Boolean = true
    private var showUserAgent: Boolean = false
    private var userAgent: String = TvPlayerCore.DEFAULT_USER_AGENT
    private var bufferStrength: String = "fast"
    private var progressBarMode: String = "auto"
    private var seekStepSeconds: Int = 10
    private var volumeBoostDb: Int = 0
    private var volumeNormalization: Boolean = false
    private var decodingMode: String = "auto"
    private var allowSoftwareFallback: Boolean = true
    private var aspectResizeMode: Int = AspectRatioFrameLayout.RESIZE_MODE_FIT
    private var baseVolume: Float = 1.0f
    private val volumeBoostController = TvPlayerCore.VolumeBoostController()
    private val loudnessNormalizer = LoudnessNormalizerProcessor(false)

    // Key press state
    private var leftKeyDownTime = 0L
    private val LONG_PRESS_THRESHOLD = 500L
    private var longPressHandled = false
    private var isSeekingWithLeftRight = false
    private var seekSpeedMultiplier = 1.0f

    private var lastLeftKeyUpTime = 0L
    private val LEFT_DOUBLE_CLICK_INTERVAL = 600L
    private var leftKeyShortPressRunnable: Runnable? = null

    private var rightKeyDownTime = 0L
    private var rightLongPressHandled = false

    private var centerKeyDownTime = 0L
    private var centerLongPressHandled = false

    private var channelUpKeyDownTime = 0L
    private var channelUpLongPressHandled = false
    private var channelDownKeyDownTime = 0L
    private var channelDownLongPressHandled = false

    private var lastBackPressTime = 0L
    private val BACK_PRESS_INTERVAL = 2000L

    private var lastOkPressTime = 0L
    private val OK_DOUBLE_CLICK_INTERVAL = 600L

    // Channel & source state
    private var currentUrl: String = ""
    private var currentResolvedUrl: String = ""
    private var currentMimeType: String? = null
    private var hlsFallbackAttempted: Boolean = false
    private var currentName: String = ""
    private var currentIndex: Int = 0
    private var currentSourceIndex: Int = 0
    private var isDlnaMode: Boolean = false
    private var isCatchup: Boolean = false
    private val isStandalonePlayback get() = isDlnaMode || isCatchup
    private var isFavorite: Boolean = false
    private var hasPausedOnce: Boolean = false

    private var channelUrls: ArrayList<String> = arrayListOf()
    private var channelNames: ArrayList<String> = arrayListOf()
    private var channelGroups: ArrayList<String> = arrayListOf()
    private var channelSources: ArrayList<ArrayList<String>> = arrayListOf()
    private var channelLogos: ArrayList<String> = arrayListOf()
    private var channelEpgIds: ArrayList<String> = arrayListOf()
    private var channelIsSeekable: ArrayList<Boolean> = arrayListOf()

    // Category & Quick Menu state
    private enum class QuickMenuPage { ROOT, SOURCE, ASPECT, AUDIO, SUBTITLE, DECODING }
    private var categories: MutableList<CategoryItem> = mutableListOf()
    private var selectedCategoryIndex: Int = -1
    private var categoryPanelVisible = false
    private var showingChannelList = false
    private var quickMenuVisible = false
    private var quickMenuPage = QuickMenuPage.ROOT
    private var quickMenuItems: List<QuickMenuItem> = emptyList()

    // Number-key channel jump & zapping debounce state
    private val numberInputBuffer = StringBuilder()
    private var numberInputCommitRunnable: Runnable? = null
    private var channelSwitchDebounceRunnable: Runnable? = null
    private val NUMBER_INPUT_TIMEOUT_MS = 1500L
    private val MAX_NUMBER_INPUT_DIGITS = 4
    private val CHANNEL_SWITCH_DEBOUNCE_MS = 280L

    // Async generation & source switching state
    @Volatile
    private var currentVerificationId = 0L
    private var isManualSwitching = false
    @Volatile
    private var isAutoDetecting = false
    private var isAutoSwitching = false
    private var retryCount = 0
    private val triedSourcesInCycle = mutableSetOf<Int>()
    private var userOverrodeAudioTrack = false
    private var autoSelectedAudioVerificationId = -1L

    private val MAX_RETRIES_SINGLE = 2
    private val BUFFERING_TIMEOUT_MS = 10_000L
    private val STABILITY_CONFIRM_MS = 3_000L

    // Handler & periodic tasks
    private val handler = Handler(Looper.getMainLooper())
    private var hideControlsRunnable: Runnable? = null
    private var retryRunnable: Runnable? = null
    private var bufferingTimeoutRunnable: Runnable? = null
    private var stabilityRunnable: Runnable? = null
    private var fpsUpdateRunnable: Runnable? = null
    private var clockUpdateRunnable: Runnable? = null
    private var progressUpdateRunnable: Runnable? = null
    private var networkSpeedUpdateRunnable: Runnable? = null

    private var controlsVisible = true
    private val CONTROLS_HIDE_DELAY = 3000L
    private val CLOCK_UPDATE_INTERVAL = 1000L
    private val FPS_UPDATE_INTERVAL = 1000L
    private val PROGRESS_UPDATE_INTERVAL = 1000L
    private val NETWORK_SPEED_UPDATE_INTERVAL = 1000L
    private val EPG_THROTTLE_MS = 30_000L

    private var lastEpgChannelIndex = -1
    private var lastEpgFetchTimeMs = 0L
    private var epgRetryRunnable: Runnable? = null

    // Video metrics
    private var videoWidth = 0
    private var videoHeight = 0
    private var videoCodec = ""
    private var isHardwareDecoder = false
    private var frameRate = 0f
    private var lastRenderedFrameCount = 0L
    private var lastFpsUpdateTime = 0L
    private var lastRxBytes = 0L
    private var lastSpeedUpdateTime = 0L

    var onCloseListener: (() -> Unit)? = null
    var onOpenProgrammeTimeline: ((Int, Int) -> Unit)? = null
    var onEnterMultiScreen: ((Int, Int) -> Unit)? = null
    var onPlaybackConfirmed: ((Int) -> Unit)? = null

    companion object {
        private const val ARG_VIDEO_URL = "video_url"
        private const val ARG_CHANNEL_NAME = "channel_name"
        private const val ARG_CHANNEL_INDEX = "channel_index"
        private const val ARG_IS_DLNA_MODE = "is_dlna_mode"
        private const val ARG_IS_CATCHUP = "is_catchup"
        private const val ARG_INITIAL_SOURCE_INDEX = "initial_source_index"

        fun newInstance(
            videoUrl: String,
            channelName: String,
            channelIndex: Int = 0,
            isDlnaMode: Boolean = false,
            isCatchup: Boolean = false,
            initialSourceIndex: Int = 0
        ): NativePlayerFragment {
            return NativePlayerFragment().apply {
                arguments = Bundle().apply {
                    putString(ARG_VIDEO_URL, videoUrl)
                    putString(ARG_CHANNEL_NAME, channelName)
                    putInt(ARG_CHANNEL_INDEX, channelIndex)
                    putBoolean(ARG_IS_DLNA_MODE, isDlnaMode)
                    putBoolean(ARG_IS_CATCHUP, isCatchup)
                    putInt(ARG_INITIAL_SOURCE_INDEX, initialSourceIndex)
                }
            }
        }
    }

    override fun onCreateView(
        inflater: LayoutInflater,
        container: ViewGroup?,
        savedInstanceState: Bundle?
    ): View? {
        return inflater.inflate(R.layout.activity_native_player, container, false)
    }

    override fun onViewCreated(view: View, savedInstanceState: Bundle?) {
        super.onViewCreated(view, savedInstanceState)
        Log.d(TAG, "onViewCreated")

        activity?.window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

        var requestedSourceIndex = 0
        arguments?.let {
            currentUrl = it.getString(ARG_VIDEO_URL, "")
            currentName = it.getString(ARG_CHANNEL_NAME, "")
            currentIndex = it.getInt(ARG_CHANNEL_INDEX, 0)
            isDlnaMode = it.getBoolean(ARG_IS_DLNA_MODE, false)
            isCatchup = it.getBoolean(ARG_IS_CATCHUP, false)
            requestedSourceIndex = it.getInt(ARG_INITIAL_SOURCE_INDEX, 0)
        }

        // Load settings from shared in-memory store
        bufferStrength = TvPlayerSessionStore.bufferStrength
        showFps = TvPlayerSessionStore.showFps
        showClock = TvPlayerSessionStore.showClock
        showNetworkSpeed = TvPlayerSessionStore.showNetworkSpeed
        showVideoInfo = TvPlayerSessionStore.showVideoInfo
        progressBarMode = TvPlayerSessionStore.progressBarMode
        seekStepSeconds = TvPlayerSessionStore.seekStepSeconds
        userAgent = TvPlayerSessionStore.userAgent
        showUserAgent = TvPlayerSessionStore.showUserAgent
        volumeBoostDb = TvPlayerSessionStore.volumeBoostDb
        volumeNormalization = TvPlayerSessionStore.volumeNormalization
        loudnessNormalizer.enabled = volumeNormalization
        decodingMode = TvPlayerSessionStore.decodingMode
        allowSoftwareFallback = TvPlayerSessionStore.allowSoftwareFallback
        aspectResizeMode = TvPlayerSessionStore.aspectResizeMode

        if (isStandalonePlayback) {
            channelUrls = arrayListOf(currentUrl)
            channelNames = arrayListOf(currentName)
            channelGroups = arrayListOf(if (isDlnaMode) "DLNA" else "")
            channelSources = arrayListOf(arrayListOf(currentUrl))
            channelLogos = arrayListOf("")
            channelEpgIds = arrayListOf("")
            channelIsSeekable = arrayListOf(true)
            currentIndex = 0
        } else {
            channelUrls = ArrayList(TvPlayerSessionStore.urls)
            channelNames = ArrayList(TvPlayerSessionStore.names)
            channelGroups = ArrayList(TvPlayerSessionStore.groups)
            channelSources = ArrayList(TvPlayerSessionStore.sources.map { ArrayList(it) })
            channelLogos = ArrayList(TvPlayerSessionStore.logos)
            channelEpgIds = ArrayList(TvPlayerSessionStore.epgIds)
            channelIsSeekable = ArrayList(TvPlayerSessionStore.isSeekable)
        }

        bindViews(view)
        setupProgressBar()
        setupCategoryPanel()
        setupQuickMenu()

        channelNameText.text = currentName
        updateStatus("Loading")
        backButton.setOnClickListener { closePlayer() }
        playerView.useController = false
        playerView.resizeMode = aspectResizeMode
        updateProgressBarVisibility()

        view.isFocusableInTouchMode = true
        view.requestFocus()
        view.setOnKeyListener { _, keyCode, event ->
            when (event.action) {
                KeyEvent.ACTION_DOWN -> handleKeyDown(keyCode, event)
                KeyEvent.ACTION_UP -> handleKeyUp(keyCode, event)
                else -> false
            }
        }

        initializePlayer()

        if (currentUrl.isNotEmpty()) {
            startChannelPlayback(requestedSourceIndex = requestedSourceIndex)
        } else {
            showError("No video URL provided")
        }

        startClockUpdate()
        refreshEpgInfo(force = true)
        startNetworkSpeedUpdate()
        checkInitialFavoriteStatus()
        showControls()
    }

    private fun bindViews(view: View) {
        playerView = view.findViewById(R.id.player_view)
        loadingIndicator = view.findViewById(R.id.loading_indicator)
        channelNameText = view.findViewById(R.id.channel_name)
        statusText = view.findViewById(R.id.status_text)
        statusIndicator = view.findViewById(R.id.status_indicator)
        videoInfoText = view.findViewById(R.id.video_info)
        errorText = view.findViewById(R.id.error_text)
        backButton = view.findViewById(R.id.back_button)
        topBar = view.findViewById(R.id.top_bar)
        bottomBar = view.findViewById(R.id.bottom_bar)

        categoryPanel = view.findViewById(R.id.category_panel)
        categoryListContainer = view.findViewById(R.id.category_list_container)
        channelListContainer = view.findViewById(R.id.channel_list_container)
        categoryList = view.findViewById(R.id.category_list)
        channelList = view.findViewById(R.id.channel_list)
        channelListTitle = view.findViewById(R.id.channel_list_title)

        channelNumberOverlay = view.findViewById(R.id.channel_number_overlay)
        channelNumberText = view.findViewById(R.id.channel_number_text)
        channelNumberName = view.findViewById(R.id.channel_number_name)
        quickMenuPanel = view.findViewById(R.id.quick_menu_panel)
        quickMenuTitle = view.findViewById(R.id.quick_menu_title)
        quickMenuSubtitle = view.findViewById(R.id.quick_menu_subtitle)
        quickMenuList = view.findViewById(R.id.quick_menu_list)

        epgContainer = view.findViewById(R.id.epg_container)
        epgCurrentContainer = view.findViewById(R.id.epg_current_container)
        epgNextContainer = view.findViewById(R.id.epg_next_container)
        epgCurrentTitle = view.findViewById(R.id.epg_current_title)
        epgCurrentTime = view.findViewById(R.id.epg_current_time)
        epgNextTitle = view.findViewById(R.id.epg_next_title)

        progressContainer = view.findViewById(R.id.progress_container)
        progressBar = view.findViewById(R.id.progress_bar)
        progressCurrent = view.findViewById(R.id.progress_current)
        progressDuration = view.findViewById(R.id.progress_duration)
        helpText = view.findViewById(R.id.help_text)

        fpsText = view.findViewById(R.id.fps_text)
        clockText = view.findViewById(R.id.clock_text)
        speedText = view.findViewById(R.id.speed_text)
        resolutionText = view.findViewById(R.id.resolution_text)
        userAgentText = view.findViewById(R.id.user_agent_text)
        favoriteIcon = view.findViewById(R.id.favorite_icon)
        sourceIndicator = view.findViewById(R.id.source_indicator)
        sourceText = view.findViewById(R.id.source_text)
    }

    private fun setupProgressBar() {
        progressBar.max = 1000
        progressBar.setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
            private var wasPlaying = false

            override fun onProgressChanged(seekBar: SeekBar?, progress: Int, fromUser: Boolean) {
                if (fromUser) {
                    val p = player ?: return
                    val duration = p.duration
                    val max = (seekBar?.max ?: 1000).coerceAtLeast(1)
                    if (duration != C.TIME_UNSET && duration > 0L) {
                        progressCurrent.text = formatTime(duration * progress / max)
                    }
                }
            }

            override fun onStartTrackingTouch(seekBar: SeekBar?) {
                wasPlaying = player?.isPlaying ?: false
                player?.pause()
                stopProgressUpdate()
            }

            override fun onStopTrackingTouch(seekBar: SeekBar?) {
                val p = player ?: return
                val duration = p.duration
                val max = (seekBar?.max ?: 1000).coerceAtLeast(1)
                if (duration != C.TIME_UNSET && duration > 0L) {
                    val progress = seekBar?.progress ?: 0
                    p.seekTo(duration * progress / max)
                }
                if (wasPlaying) p.play()
                startProgressUpdate()
            }
        })

        progressBar.setOnFocusChangeListener { _, hasFocus ->
            if (hasFocus) showControls()
        }
    }

    /**
     * Immediately starts playing the best source for the current channel (honoring explicit
     * source index, previously confirmed working source, or first non-cooled-down source)
     * without blocking startup on serial probing.
     */
    private fun startChannelPlayback(requestedSourceIndex: Int = 0) {
        currentVerificationId++
        val myVerificationId = currentVerificationId

        cancelPendingRecovery()
        retryCount = 0
        isAutoSwitching = false
        isAutoDetecting = false
        isManualSwitching = false
        currentResolvedUrl = ""
        currentMimeType = null
        hlsFallbackAttempted = false
        triedSourcesInCycle.clear()

        val sources = getCurrentSources()
        currentSourceIndex = if (sources.isNotEmpty()) {
            SourceHealthStore.getInitialSourceIndex(
                channelKey = getCurrentChannelKey(),
                sources = sources,
                requestedIndex = requestedSourceIndex
            ).coerceIn(0, sources.size - 1)
        } else {
            0
        }

        val urlToPlay = if (sources.isNotEmpty()) sources[currentSourceIndex] else currentUrl
        currentUrl = urlToPlay
        updateSourceIndicator()
        playUrl(urlToPlay, expectedVerificationId = myVerificationId)
    }

    private fun getCurrentChannelKey(): String {
        return if (isDlnaMode) {
            "dlna:$currentUrl"
        } else {
            val primary = channelUrls.getOrElse(currentIndex) { currentUrl }
            "$currentName|$primary"
        }
    }

    private fun setupCategoryPanel() {
        buildCategories()

        categoryList.layoutManager = LinearLayoutManager(requireContext())
        channelList.layoutManager = LinearLayoutManager(requireContext())

        val recyclerKeyListener = View.OnKeyListener { _, keyCode, event ->
            if (event.action == KeyEvent.ACTION_DOWN) {
                when (keyCode) {
                    KeyEvent.KEYCODE_BACK, KeyEvent.KEYCODE_ESCAPE, KeyEvent.KEYCODE_DPAD_LEFT -> {
                        handleBackKey()
                        true
                    }
                    else -> false
                }
            } else if (event.action == KeyEvent.ACTION_UP && keyCode == KeyEvent.KEYCODE_DPAD_LEFT) {
                longPressHandled = false
                leftKeyDownTime = 0L
                true
            } else {
                false
            }
        }
        categoryList.setOnKeyListener(recyclerKeyListener)
        channelList.setOnKeyListener(recyclerKeyListener)

        categoryList.adapter = object : RecyclerView.Adapter<CategoryViewHolder>() {
            override fun onCreateViewHolder(parent: ViewGroup, viewType: Int): CategoryViewHolder {
                val itemView = LayoutInflater.from(parent.context).inflate(R.layout.item_category, parent, false)
                return CategoryViewHolder(itemView)
            }

            override fun onBindViewHolder(holder: CategoryViewHolder, position: Int) {
                val item = categories[position]
                holder.nameText.text = item.name
                holder.countText.text = item.count.toString()
                holder.itemView.isSelected = showingChannelList && position == selectedCategoryIndex

                holder.itemView.setOnClickListener {
                    @Suppress("DEPRECATION")
                    val adapterPos = holder.adapterPosition
                    if (adapterPos != RecyclerView.NO_POSITION) {
                        selectCategory(adapterPos)
                    }
                }

                holder.itemView.setOnKeyListener { _, keyCode, event ->
                    if (event.action == KeyEvent.ACTION_DOWN) {
                        when (keyCode) {
                            KeyEvent.KEYCODE_BACK, KeyEvent.KEYCODE_ESCAPE -> {
                                handleBackKey()
                                true
                            }
                            KeyEvent.KEYCODE_DPAD_LEFT -> {
                                if (!longPressHandled) handleBackKey()
                                true
                            }
                            else -> false
                        }
                    } else if (event.action == KeyEvent.ACTION_UP && keyCode == KeyEvent.KEYCODE_DPAD_LEFT) {
                        longPressHandled = false
                        leftKeyDownTime = 0L
                        true
                    } else {
                        false
                    }
                }

                holder.itemView.setOnFocusChangeListener { _, hasFocus ->
                    @Suppress("DEPRECATION")
                    val adapterPos = holder.adapterPosition
                    if (hasFocus && !showingChannelList) {
                        holder.itemView.isSelected = true
                    } else if (!hasFocus && !(showingChannelList && adapterPos == selectedCategoryIndex)) {
                        holder.itemView.isSelected = false
                    }
                }
            }

            override fun getItemCount() = categories.size
        }
    }

    private fun buildCategories() {
        categories.clear()
        if (!isStandalonePlayback) {
            val favIndices = TvPlayerSessionStore.getFavoriteSnapshot().filter { it in channelNames.indices }
            if (favIndices.isNotEmpty()) {
                categories.add(
                    CategoryItem(
                        name = getString(R.string.favorites_category),
                        count = favIndices.size,
                        isFavorites = true
                    )
                )
            }
        }

        val groupOrder = mutableListOf<String>()
        val groupMap = mutableMapOf<String, Int>()
        val uncategorized = getString(R.string.uncategorized)

        for (group in channelGroups) {
            val name = group.ifEmpty { uncategorized }
            if (!groupMap.containsKey(name)) {
                groupOrder.add(name)
            }
            groupMap[name] = (groupMap[name] ?: 0) + 1
        }

        for (name in groupOrder) {
            categories.add(CategoryItem(name, groupMap[name] ?: 0, isFavorites = false))
        }
    }

    private fun selectCategory(position: Int) {
        selectCategoryInternal(position, locateCurrentChannel = false)
    }

    private fun selectCategoryAndLocateChannel(position: Int) {
        selectCategoryInternal(position, locateCurrentChannel = true)
    }

    private fun selectCategoryInternal(position: Int, locateCurrentChannel: Boolean) {
        if (position !in categories.indices) return
        selectedCategoryIndex = position
        val category = categories[position]
        channelListTitle.text = category.name
        categoryList.adapter?.notifyDataSetChanged()

        val channelsInCategory = mutableListOf<ChannelItem>()
        var currentChannelPositionInList = -1

        if (category.isFavorites) {
            val favIndices = TvPlayerSessionStore.getFavoriteSnapshot()
            for (i in favIndices) {
                if (i in channelNames.indices) {
                    val isPlaying = i == currentIndex
                    if (isPlaying) currentChannelPositionInList = channelsInCategory.size
                    channelsInCategory.add(
                        ChannelItem(i, channelNames.getOrElse(i) { "Channel ${i + 1}" }, isPlaying)
                    )
                }
            }
        } else {
            val uncategorizedStr = getString(R.string.uncategorized)
            for (i in channelGroups.indices) {
                val groupName = channelGroups[i].ifEmpty { uncategorizedStr }
                if (groupName == category.name) {
                    val isPlaying = i == currentIndex
                    if (isPlaying) currentChannelPositionInList = channelsInCategory.size
                    channelsInCategory.add(
                        ChannelItem(i, channelNames.getOrElse(i) { "Channel ${i + 1}" }, isPlaying)
                    )
                }
            }
        }

        channelList.adapter = object : RecyclerView.Adapter<ChannelViewHolder>() {
            override fun onCreateViewHolder(parent: ViewGroup, viewType: Int): ChannelViewHolder {
                val itemView = LayoutInflater.from(parent.context).inflate(R.layout.item_channel, parent, false)
                return ChannelViewHolder(itemView)
            }

            override fun onBindViewHolder(holder: ChannelViewHolder, position: Int) {
                val item = channelsInCategory[position]
                holder.nameText.text = "${item.index + 1}. ${item.name}"
                holder.playingIcon.visibility = if (item.isPlaying) View.VISIBLE else View.GONE
                holder.nameText.setTextColor(if (item.isPlaying) 0xFFE91E63.toInt() else 0xFFFFFFFF.toInt())

                holder.itemView.setOnClickListener {
                    switchChannel(item.index, immediate = true)
                    hideCategoryPanel()
                }

                holder.itemView.setOnKeyListener { _, keyCode, event ->
                    if (event.action == KeyEvent.ACTION_DOWN) {
                        when (keyCode) {
                            KeyEvent.KEYCODE_BACK, KeyEvent.KEYCODE_ESCAPE -> {
                                handleBackKey()
                                true
                            }
                            KeyEvent.KEYCODE_DPAD_LEFT -> {
                                if (!longPressHandled) handleBackKey()
                                true
                            }
                            else -> false
                        }
                    } else if (event.action == KeyEvent.ACTION_UP && keyCode == KeyEvent.KEYCODE_DPAD_LEFT) {
                        longPressHandled = false
                        leftKeyDownTime = 0L
                        true
                    } else {
                        false
                    }
                }

                holder.itemView.setOnFocusChangeListener { v, hasFocus ->
                    v.isSelected = hasFocus
                }
            }

            override fun getItemCount() = channelsInCategory.size
        }

        channelListContainer.visibility = View.VISIBLE
        showingChannelList = true

        val focusPosition = if (locateCurrentChannel && currentChannelPositionInList >= 0) {
            currentChannelPositionInList
        } else {
            0
        }
        channelList.post {
            channelList.scrollToPosition(focusPosition)
            channelList.post {
                channelList.findViewHolderForAdapterPosition(focusPosition)?.itemView?.requestFocus()
            }
        }
    }

    private fun showCategoryPanel() {
        cancelNumberKeyInput()
        if (quickMenuVisible) hideQuickMenu()

        buildCategories()
        categoryPanelVisible = true
        showingChannelList = false
        categoryPanel.visibility = View.VISIBLE
        channelListContainer.visibility = View.GONE

        val currentGroup = if (currentIndex in channelGroups.indices) {
            channelGroups[currentIndex].ifEmpty { getString(R.string.uncategorized) }
        } else {
            null
        }
        val categoryIndex = if (currentGroup != null) {
            categories.indexOfFirst { !it.isFavorites && it.name == currentGroup }
        } else {
            -1
        }

        if (categoryIndex >= 0) {
            selectedCategoryIndex = categoryIndex
            categoryList.adapter?.notifyDataSetChanged()
            categoryList.scrollToPosition(categoryIndex)
            selectCategoryAndLocateChannel(categoryIndex)
        } else {
            selectedCategoryIndex = -1
            categoryList.adapter?.notifyDataSetChanged()
            categoryList.post {
                categoryList.findViewHolderForAdapterPosition(0)?.itemView?.requestFocus()
            }
        }

        hideControlsRunnable?.let { handler.removeCallbacks(it) }
    }

    private fun hideCategoryPanel() {
        categoryPanelVisible = false
        showingChannelList = false
        selectedCategoryIndex = -1
        categoryPanel.visibility = View.GONE
        channelListContainer.visibility = View.GONE

        view?.requestFocus()
        scheduleHideControls()
    }

    // ==================== Quick Settings Menu (Source / Aspect / Audio / Subtitle / Decode) ====================

    private fun setupQuickMenu() {
        quickMenuList.layoutManager = LinearLayoutManager(requireContext())
        quickMenuList.itemAnimator = null
    }

    fun toggleQuickMenu() {
        if (!isAdded || view == null) return
        if (quickMenuVisible) hideQuickMenu() else showQuickMenu()
    }

    private fun showQuickMenu() {
        cancelNumberKeyInput()
        if (categoryPanelVisible) hideCategoryPanel()

        quickMenuVisible = true
        quickMenuPanel.visibility = View.VISIBLE
        hideControlsRunnable?.let { handler.removeCallbacks(it) }
        renderQuickMenuPage(QuickMenuPage.ROOT)
    }

    private fun hideQuickMenu() {
        quickMenuVisible = false
        quickMenuPage = QuickMenuPage.ROOT
        quickMenuPanel.visibility = View.GONE
        view?.requestFocus()
        scheduleHideControls()
    }

    private fun renderQuickMenuPage(page: QuickMenuPage) {
        quickMenuPage = page
        val sources = getCurrentSources()

        when (page) {
            QuickMenuPage.ROOT -> {
                quickMenuTitle.text = getString(R.string.quick_menu_title)
                quickMenuSubtitle.text = currentName
                quickMenuSubtitle.visibility = if (currentName.isNotEmpty()) View.VISIBLE else View.GONE

                val items = mutableListOf<QuickMenuItem>()
                val openProgrammeTimeline = onOpenProgrammeTimeline
                if (openProgrammeTimeline != null && currentIndex in channelUrls.indices) {
                    items.add(
                        QuickMenuItem(
                            title = getString(R.string.quick_menu_programme_timeline),
                            value = "",
                            onClick = {
                                hideQuickMenu()
                                openProgrammeTimeline(currentIndex, currentSourceIndex)
                            }
                        )
                    )
                }
                val sourceVal = if (sources.size > 1) {
                    getString(R.string.source_indicator, currentSourceIndex + 1, sources.size)
                } else {
                    getString(R.string.quick_menu_single_source)
                }
                items.add(
                    QuickMenuItem(
                        title = getString(R.string.quick_menu_source),
                        value = sourceVal,
                        onClick = {
                            if (sources.size > 1) {
                                renderQuickMenuPage(QuickMenuPage.SOURCE)
                            } else if (isAdded) {
                                Toast.makeText(requireContext(), "当前频道只有一个源", Toast.LENGTH_SHORT).show()
                            }
                        }
                    )
                )
                items.add(
                    QuickMenuItem(
                        title = getString(R.string.quick_menu_aspect_ratio),
                        value = getAspectRatioLabel(aspectResizeMode),
                        onClick = { renderQuickMenuPage(QuickMenuPage.ASPECT) }
                    )
                )
                items.add(
                    QuickMenuItem(
                        title = getString(R.string.quick_menu_audio_track),
                        value = getCurrentAudioTrackSummary(),
                        onClick = { renderQuickMenuPage(QuickMenuPage.AUDIO) }
                    )
                )
                items.add(
                    QuickMenuItem(
                        title = getString(R.string.quick_menu_subtitles),
                        value = getCurrentSubtitleSummary(),
                        onClick = { renderQuickMenuPage(QuickMenuPage.SUBTITLE) }
                    )
                )
                items.add(
                    QuickMenuItem(
                        title = getString(R.string.quick_menu_decoding),
                        value = getDecodingModeLabel(decodingMode),
                        onClick = { renderQuickMenuPage(QuickMenuPage.DECODING) }
                    )
                )
                if (!isStandalonePlayback && channelUrls.isNotEmpty()) {
                    items.add(
                        QuickMenuItem(
                            title = getString(R.string.quick_menu_multi_screen),
                            value = "2×2",
                            onClick = {
                                hideQuickMenu()
                                onEnterMultiScreen?.invoke(currentIndex, currentSourceIndex)
                            }
                        )
                    )
                }
                bindQuickMenuItems(items, focusIndex = 0)
            }
            QuickMenuPage.SOURCE -> {
                quickMenuTitle.text = getString(R.string.quick_menu_source)
                quickMenuSubtitle.text = currentName
                quickMenuSubtitle.visibility = View.VISIBLE

                val items = sources.mapIndexed { idx, url ->
                    val isSelected = idx == currentSourceIndex
                    val hostHint = extractHostLabel(url)
                    val valueTag = when {
                        isSelected -> "✓"
                        SourceHealthStore.isInCooldown(url) -> getString(R.string.source_cooldown_tag)
                        else -> ""
                    }
                    QuickMenuItem(
                        title = getString(R.string.source_indicator, idx + 1, sources.size),
                        subtitle = hostHint,
                        value = valueTag,
                        selected = isSelected,
                        onClick = {
                            if (idx != currentSourceIndex) {
                                switchToSpecificSource(idx)
                            }
                            hideQuickMenu()
                        }
                    )
                }
                bindQuickMenuItems(items, focusIndex = currentSourceIndex.coerceIn(0, (items.size - 1).coerceAtLeast(0)))
            }
            QuickMenuPage.ASPECT -> {
                quickMenuTitle.text = getString(R.string.quick_menu_aspect_ratio)
                quickMenuSubtitle.visibility = View.GONE

                val modes = listOf(
                    AspectRatioFrameLayout.RESIZE_MODE_FIT to getString(R.string.aspect_fit),
                    AspectRatioFrameLayout.RESIZE_MODE_ZOOM to getString(R.string.aspect_zoom),
                    AspectRatioFrameLayout.RESIZE_MODE_FILL to getString(R.string.aspect_fill)
                )
                val items = modes.map { (mode, label) ->
                    val isSelected = aspectResizeMode == mode
                    QuickMenuItem(
                        title = label,
                        value = if (isSelected) "✓" else "",
                        selected = isSelected,
                        onClick = {
                            aspectResizeMode = mode
                            TvPlayerSessionStore.aspectResizeMode = mode
                            playerView.resizeMode = mode
                            renderQuickMenuPage(QuickMenuPage.ASPECT)
                        }
                    )
                }
                val selectedIdx = modes.indexOfFirst { it.first == aspectResizeMode }.coerceAtLeast(0)
                bindQuickMenuItems(items, focusIndex = selectedIdx)
            }
            QuickMenuPage.AUDIO -> {
                quickMenuTitle.text = getString(R.string.quick_menu_audio_track)
                quickMenuSubtitle.visibility = View.GONE

                val audioEntries = collectTracks(C.TRACK_TYPE_AUDIO)
                val overrides = player?.trackSelectionParameters?.overrides
                val hasExplicitOverride = overrides?.values?.any { it.type == C.TRACK_TYPE_AUDIO } == true
                val items = mutableListOf<QuickMenuItem>()
                items.add(
                    QuickMenuItem(
                        title = getString(R.string.track_auto),
                        value = if (!hasExplicitOverride) "✓" else "",
                        selected = !hasExplicitOverride,
                        onClick = {
                            userOverrodeAudioTrack = true
                            clearTrackOverride(C.TRACK_TYPE_AUDIO)
                            renderQuickMenuPage(QuickMenuPage.AUDIO)
                        }
                    )
                )
                audioEntries.forEachIndexed { idx, entry ->
                    val isSelected = hasExplicitOverride &&
                        overrides?.get(entry.mediaTrackGroup)?.trackIndices?.contains(entry.trackIndex) == true
                    items.add(
                        QuickMenuItem(
                            title = formatAudioTrackLabel(entry.format, idx + 1),
                            subtitle = formatCodecHint(entry.format),
                            value = if (isSelected) "✓" else "",
                            selected = isSelected,
                            onClick = {
                                userOverrodeAudioTrack = true
                                selectTrackOverride(C.TRACK_TYPE_AUDIO, entry.mediaTrackGroup, entry.trackIndex)
                                renderQuickMenuPage(QuickMenuPage.AUDIO)
                            }
                        )
                    )
                }
                val selectedIdx = items.indexOfFirst { it.selected }.coerceAtLeast(0)
                bindQuickMenuItems(items, focusIndex = selectedIdx)
            }
            QuickMenuPage.SUBTITLE -> {
                quickMenuTitle.text = getString(R.string.quick_menu_subtitles)
                quickMenuSubtitle.visibility = View.GONE

                val textEntries = collectTracks(C.TRACK_TYPE_TEXT)
                val overrides = player?.trackSelectionParameters?.overrides
                val hasTextOverride = overrides?.values?.any { it.type == C.TRACK_TYPE_TEXT } == true
                val isDisabled = player?.trackSelectionParameters?.disabledTrackTypes?.contains(C.TRACK_TYPE_TEXT) == true
                val anySelected = !isDisabled && textEntries.any { entry ->
                    if (hasTextOverride) {
                        overrides?.get(entry.mediaTrackGroup)?.trackIndices?.contains(entry.trackIndex) == true
                    } else {
                        entry.isSelected
                    }
                }
                val items = mutableListOf<QuickMenuItem>()
                items.add(
                    QuickMenuItem(
                        title = getString(R.string.track_off),
                        value = if (isDisabled || !anySelected) "✓" else "",
                        selected = isDisabled || !anySelected,
                        onClick = {
                            disableTrackType(C.TRACK_TYPE_TEXT)
                            renderQuickMenuPage(QuickMenuPage.SUBTITLE)
                        }
                    )
                )
                textEntries.forEachIndexed { idx, entry ->
                    val isSelected = !isDisabled && if (hasTextOverride) {
                        overrides?.get(entry.mediaTrackGroup)?.trackIndices?.contains(entry.trackIndex) == true
                    } else {
                        entry.isSelected
                    }
                    items.add(
                        QuickMenuItem(
                            title = formatTextTrackLabel(entry.format, idx + 1),
                            value = if (isSelected) "✓" else "",
                            selected = isSelected,
                            onClick = {
                                selectTrackOverride(C.TRACK_TYPE_TEXT, entry.mediaTrackGroup, entry.trackIndex)
                                renderQuickMenuPage(QuickMenuPage.SUBTITLE)
                            }
                        )
                    )
                }
                val selectedIdx = items.indexOfFirst { it.selected }.coerceAtLeast(0)
                bindQuickMenuItems(items, focusIndex = selectedIdx)
            }
            QuickMenuPage.DECODING -> {
                quickMenuTitle.text = getString(R.string.quick_menu_decoding)
                quickMenuSubtitle.visibility = View.GONE

                val modes = listOf(
                    "auto" to getString(R.string.decode_auto),
                    "hardware" to getString(R.string.decode_hardware),
                    "software" to getString(R.string.decode_software)
                )
                val items = modes.map { (mode, label) ->
                    val isSelected = decodingMode.equals(mode, ignoreCase = true)
                    QuickMenuItem(
                        title = label,
                        value = if (isSelected) "✓" else "",
                        selected = isSelected,
                        onClick = {
                            if (!decodingMode.equals(mode, ignoreCase = true)) {
                                decodingMode = mode
                                TvPlayerSessionStore.decodingMode = mode
                                hideQuickMenu()
                                rebuildPlayerAndReplay()
                            } else {
                                hideQuickMenu()
                            }
                        }
                    )
                }
                val selectedIdx = modes.indexOfFirst { it.first.equals(decodingMode, ignoreCase = true) }.coerceAtLeast(0)
                bindQuickMenuItems(items, focusIndex = selectedIdx)
            }
        }
    }

    private fun bindQuickMenuItems(items: List<QuickMenuItem>, focusIndex: Int) {
        quickMenuItems = items
        quickMenuList.adapter = object : RecyclerView.Adapter<QuickMenuViewHolder>() {
            override fun onCreateViewHolder(parent: ViewGroup, viewType: Int): QuickMenuViewHolder {
                val itemView = LayoutInflater.from(parent.context).inflate(R.layout.item_quick_menu, parent, false)
                return QuickMenuViewHolder(itemView)
            }

            override fun onBindViewHolder(holder: QuickMenuViewHolder, position: Int) {
                val item = quickMenuItems[position]
                holder.titleText.text = item.title
                holder.titleText.setTextColor(if (item.selected) 0xFFE91E63.toInt() else 0xFFFFFFFF.toInt())

                if (item.subtitle.isNotEmpty()) {
                    holder.subtitleText.text = item.subtitle
                    holder.subtitleText.visibility = View.VISIBLE
                } else {
                    holder.subtitleText.visibility = View.GONE
                }

                if (item.value.isNotEmpty()) {
                    holder.valueText.text = item.value
                    holder.valueText.visibility = View.VISIBLE
                } else {
                    holder.valueText.visibility = View.GONE
                }

                holder.itemView.setOnClickListener {
                    item.onClick()
                }

                holder.itemView.setOnKeyListener { _, keyCode, event ->
                    if (event.action == KeyEvent.ACTION_DOWN) {
                        when (keyCode) {
                            KeyEvent.KEYCODE_BACK, KeyEvent.KEYCODE_ESCAPE, KeyEvent.KEYCODE_DPAD_LEFT -> {
                                handleBackKey()
                                true
                            }
                            KeyEvent.KEYCODE_DPAD_RIGHT -> {
                                if (quickMenuPage == QuickMenuPage.ROOT) {
                                    item.onClick()
                                }
                                true
                            }
                            KeyEvent.KEYCODE_MENU -> {
                                hideQuickMenu()
                                true
                            }
                            else -> false
                        }
                    } else {
                        false
                    }
                }

                holder.itemView.setOnFocusChangeListener { v, hasFocus ->
                    v.isSelected = hasFocus
                }
            }

            override fun getItemCount() = quickMenuItems.size
        }

        val safePos = focusIndex.coerceIn(0, (items.size - 1).coerceAtLeast(0))
        quickMenuList.post {
            quickMenuList.scrollToPosition(safePos)
            quickMenuList.post {
                quickMenuList.findViewHolderForAdapterPosition(safePos)?.itemView?.requestFocus()
            }
        }
    }

    private data class TrackEntry(
        val mediaTrackGroup: TrackGroup,
        val trackIndex: Int,
        val format: Format,
        val isSelected: Boolean
    )

    private fun collectTracks(trackType: Int): List<TrackEntry> {
        val exoPlayer = player ?: return emptyList()
        val result = mutableListOf<TrackEntry>()
        for (group in exoPlayer.currentTracks.groups) {
            if (group.type != trackType) continue
            for (i in 0 until group.length) {
                if (group.isTrackSupported(i)) {
                    result.add(
                        TrackEntry(
                            mediaTrackGroup = group.mediaTrackGroup,
                            trackIndex = i,
                            format = group.getTrackFormat(i),
                            isSelected = group.isTrackSelected(i)
                        )
                    )
                }
            }
        }
        return result
    }

    private fun selectTrackOverride(trackType: Int, mediaTrackGroup: TrackGroup, trackIndex: Int) {
        val exoPlayer = player ?: return
        val params = exoPlayer.trackSelectionParameters
            .buildUpon()
            .clearOverridesOfType(trackType)
            .setTrackTypeDisabled(trackType, false)
            .addOverride(TrackSelectionOverride(mediaTrackGroup, trackIndex))
            .build()
        exoPlayer.trackSelectionParameters = params
    }

    private fun clearTrackOverride(trackType: Int) {
        val exoPlayer = player ?: return
        val params = exoPlayer.trackSelectionParameters
            .buildUpon()
            .clearOverridesOfType(trackType)
            .setTrackTypeDisabled(trackType, false)
            .build()
        exoPlayer.trackSelectionParameters = params
    }

    private fun disableTrackType(trackType: Int) {
        val exoPlayer = player ?: return
        val params = exoPlayer.trackSelectionParameters
            .buildUpon()
            .clearOverridesOfType(trackType)
            .setTrackTypeDisabled(trackType, true)
            .build()
        exoPlayer.trackSelectionParameters = params
    }

    private fun getAspectRatioLabel(mode: Int): String {
        return when (mode) {
            AspectRatioFrameLayout.RESIZE_MODE_ZOOM -> getString(R.string.aspect_zoom)
            AspectRatioFrameLayout.RESIZE_MODE_FILL -> getString(R.string.aspect_fill)
            else -> getString(R.string.aspect_fit)
        }
    }

    private fun getDecodingModeLabel(mode: String): String {
        return when (mode.lowercase()) {
            "hardware" -> getString(R.string.decode_hardware)
            "software" -> getString(R.string.decode_software)
            else -> getString(R.string.decode_auto)
        }
    }

    private fun getCurrentAudioTrackSummary(): String {
        val tracks = collectTracks(C.TRACK_TYPE_AUDIO)
        val selectedIndex = tracks.indexOfFirst { it.isSelected }
        return if (selectedIndex >= 0) {
            formatAudioTrackLabel(tracks[selectedIndex].format, selectedIndex + 1)
        } else {
            getString(R.string.track_default)
        }
    }

    private fun getCurrentSubtitleSummary(): String {
        val isDisabled = player?.trackSelectionParameters?.disabledTrackTypes?.contains(C.TRACK_TYPE_TEXT) == true
        if (isDisabled) return getString(R.string.track_off)
        val tracks = collectTracks(C.TRACK_TYPE_TEXT)
        val selectedIndex = tracks.indexOfFirst { it.isSelected }
        return if (selectedIndex >= 0) {
            formatTextTrackLabel(tracks[selectedIndex].format, selectedIndex + 1)
        } else {
            getString(R.string.track_off)
        }
    }

    private fun formatAudioTrackLabel(format: Format, ordinal: Int): String {
        val parts = mutableListOf<String>()
        val label = format.label?.trim().orEmpty()
        val lang = format.language?.trim().orEmpty()
        if (label.isNotEmpty()) {
            parts.add(label)
        } else if (lang.isNotEmpty() && !lang.equals("und", ignoreCase = true)) {
            val displayLang = try {
                Locale(lang).displayLanguage.ifEmpty { lang.uppercase(Locale.US) }
            } catch (_: Exception) {
                lang.uppercase(Locale.US)
            }
            parts.add(displayLang)
        } else {
            parts.add("${getString(R.string.track_default)} $ordinal")
        }
        if (format.channelCount > 0) {
            parts.add("${format.channelCount}ch")
        }
        return parts.joinToString(" · ")
    }

    private fun formatTextTrackLabel(format: Format, ordinal: Int): String {
        val label = format.label?.trim().orEmpty()
        if (label.isNotEmpty()) return label
        val lang = format.language?.trim().orEmpty()
        if (lang.isNotEmpty() && !lang.equals("und", ignoreCase = true)) {
            return try {
                Locale(lang).displayLanguage.ifEmpty { lang.uppercase(Locale.US) }
            } catch (_: Exception) {
                lang.uppercase(Locale.US)
            }
        }
        return "${getString(R.string.quick_menu_subtitles)} $ordinal"
    }

    private fun formatCodecHint(format: Format): String {
        val mime = format.sampleMimeType?.lowercase().orEmpty()
        val codecs = format.codecs?.lowercase().orEmpty()
        val codec = when {
            mime.contains("av3a") || mime.contains("avs3") ||
                codecs.contains("av3a") || codecs.contains("avs3") -> "AV3A"
            mime.contains("mp4a") -> "AAC"
            mime.contains("eac3") -> "EAC3"
            mime.contains("ac3") -> "AC3"
            mime.contains("dts") -> "DTS"
            mime.contains("opus") -> "Opus"
            mime.contains("flac") -> "FLAC"
            mime.contains("mpeg-l2") -> "MP2"
            mime.contains("mpeg") -> "MP3"
            else -> format.codecs?.take(12).orEmpty()
        }
        val sampleRate = if (format.sampleRate > 0) {
            if (format.sampleRate % 1000 == 0) {
                "${format.sampleRate / 1000}kHz"
            } else {
                String.format(Locale.US, "%.1fkHz", format.sampleRate / 1000.0)
            }
        } else {
            ""
        }
        val bitrate = if (format.bitrate > 0) "${(format.bitrate + 500) / 1000}kbps" else ""
        val abnormal = if (TvPlayerCore.isSuspiciousAudioFormat(format)) "异常" else ""
        return listOf(codec, sampleRate, bitrate, abnormal).filter { it.isNotEmpty() }.joinToString(" · ")
    }

    private fun extractHostLabel(rawUrl: String): String {
        return try {
            val clean = TvPlayerCore.parseStreamUrl(rawUrl, userAgent).url
            val uri = URI(clean)
            val host = uri.host ?: return ""
            if (uri.port > 0) "$host:${uri.port}" else host
        } catch (_: Exception) {
            ""
        }
    }

    private fun switchToSpecificSource(targetIndex: Int) {
        val sources = getCurrentSources()
        if (targetIndex !in sources.indices) return

        currentVerificationId++
        val myVerificationId = currentVerificationId
        cancelPendingRecovery()
        isManualSwitching = false
        isAutoDetecting = false
        isAutoSwitching = false
        retryCount = 0
        triedSourcesInCycle.clear()

        currentSourceIndex = targetIndex
        currentUrl = sources[targetIndex]
        currentResolvedUrl = ""
        currentMimeType = null
        hlsFallbackAttempted = false

        updateSourceIndicator()
        playUrl(currentUrl, expectedVerificationId = myVerificationId)
    }

    private fun rebuildPlayerAndReplay() {
        currentVerificationId++
        val myVerificationId = currentVerificationId
        cancelPendingRecovery()
        isAutoDetecting = false
        isManualSwitching = false
        retryCount = 0

        try {
            volumeBoostController.release()
            playerView.player = null
            player?.stop()
            player?.release()
            player = null
        } catch (e: Exception) {
            Log.e(TAG, "Error rebuilding player", e)
        }

        initializePlayer()
        playerView.resizeMode = aspectResizeMode
        if (currentUrl.isNotEmpty()) {
            playUrl(currentUrl, expectedVerificationId = myVerificationId)
        }
    }

    // ==================== Number-Key Channel Jump ====================

    private fun extractDigitFromKeyCode(keyCode: Int): Int? {
        return when (keyCode) {
            in KeyEvent.KEYCODE_0..KeyEvent.KEYCODE_9 -> keyCode - KeyEvent.KEYCODE_0
            in KeyEvent.KEYCODE_NUMPAD_0..KeyEvent.KEYCODE_NUMPAD_9 -> keyCode - KeyEvent.KEYCODE_NUMPAD_0
            else -> null
        }
    }

    private fun handleNumberKeyInput(digit: Int) {
        if (isStandalonePlayback || channelUrls.isEmpty()) return
        if (categoryPanelVisible) hideCategoryPanel()
        if (quickMenuVisible) hideQuickMenu()

        if (numberInputBuffer.length >= MAX_NUMBER_INPUT_DIGITS) {
            numberInputBuffer.clear()
        }
        numberInputBuffer.append(digit)

        val channelNum = numberInputBuffer.toString().toIntOrNull() ?: return
        val targetIndex = channelNum - 1

        channelNumberText.text = numberInputBuffer.toString()
        channelNumberName.text = if (targetIndex in channelNames.indices) {
            channelNames[targetIndex]
        } else {
            getString(R.string.channel_not_found, channelNum)
        }
        channelNumberOverlay.visibility = View.VISIBLE

        numberInputCommitRunnable?.let { handler.removeCallbacks(it) }
        numberInputCommitRunnable = Runnable { commitNumberKeyInput() }
        handler.postDelayed(numberInputCommitRunnable!!, NUMBER_INPUT_TIMEOUT_MS)
    }

    private fun commitNumberKeyInput() {
        numberInputCommitRunnable?.let { handler.removeCallbacks(it) }
        numberInputCommitRunnable = null
        val text = numberInputBuffer.toString()
        numberInputBuffer.clear()
        channelNumberOverlay.visibility = View.GONE

        val channelNum = text.toIntOrNull() ?: return
        val targetIndex = channelNum - 1
        if (targetIndex in channelUrls.indices) {
            switchChannel(targetIndex, immediate = true)
        } else if (isAdded) {
            Toast.makeText(
                requireContext(),
                getString(R.string.channel_not_found, channelNum),
                Toast.LENGTH_SHORT
            ).show()
        }
    }

    private fun cancelNumberKeyInput() {
        numberInputCommitRunnable?.let { handler.removeCallbacks(it) }
        numberInputCommitRunnable = null
        numberInputBuffer.clear()
        if (::channelNumberOverlay.isInitialized) {
            channelNumberOverlay.visibility = View.GONE
        }
    }

    fun handleBackKey(): Boolean {
        if (numberInputBuffer.isNotEmpty()) {
            cancelNumberKeyInput()
            return true
        }

        if (quickMenuVisible) {
            if (quickMenuPage != QuickMenuPage.ROOT) {
                renderQuickMenuPage(QuickMenuPage.ROOT)
                return true
            }
            hideQuickMenu()
            return true
        }

        if (categoryPanelVisible) {
            if (showingChannelList) {
                channelListContainer.visibility = View.GONE
                showingChannelList = false
                categoryList.findViewHolderForAdapterPosition(selectedCategoryIndex.coerceAtLeast(0))
                    ?.itemView?.requestFocus()
                return true
            }
            hideCategoryPanel()
            return true
        }

        val currentTime = System.currentTimeMillis()
        if (currentTime - lastBackPressTime < BACK_PRESS_INTERVAL) {
            closePlayer()
        } else {
            lastBackPressTime = currentTime
            activity?.runOnUiThread {
                if (isAdded) {
                    Toast.makeText(
                        requireContext(),
                        getString(R.string.press_back_again_to_exit),
                        Toast.LENGTH_SHORT
                    ).show()
                }
            }
        }
        return true
    }

    private fun handleKeyDown(keyCode: Int, event: KeyEvent): Boolean {
        val digit = extractDigitFromKeyCode(keyCode)
        if (digit != null) {
            handleNumberKeyInput(digit)
            return true
        }

        when (keyCode) {
            KeyEvent.KEYCODE_BACK, KeyEvent.KEYCODE_ESCAPE -> {
                if (isSeekingWithLeftRight) {
                    isSeekingWithLeftRight = false
                    showControls()
                    return true
                }
                return handleBackKey()
            }
            KeyEvent.KEYCODE_MENU -> {
                toggleQuickMenu()
                return true
            }
            KeyEvent.KEYCODE_INFO, KeyEvent.KEYCODE_GUIDE -> {
                if (!categoryPanelVisible && !quickMenuVisible) {
                    if (controlsVisible) hideControls() else showControls()
                }
                return true
            }
            KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER -> {
                if (numberInputBuffer.isNotEmpty()) {
                    commitNumberKeyInput()
                    return true
                }
                if (quickMenuVisible) return false
                if (!categoryPanelVisible) {
                    if (centerLongPressHandled) return true
                    if (event.repeatCount == 0) {
                        centerKeyDownTime = System.currentTimeMillis()
                        centerLongPressHandled = false
                    }
                    if (event.repeatCount > 0 && !centerLongPressHandled &&
                        System.currentTimeMillis() - centerKeyDownTime >= LONG_PRESS_THRESHOLD
                    ) {
                        centerLongPressHandled = true
                        if (!isStandalonePlayback && channelUrls.isNotEmpty()) {
                            onEnterMultiScreen?.invoke(currentIndex, currentSourceIndex)
                        }
                        return true
                    }
                }
                return true
            }
            KeyEvent.KEYCODE_DPAD_LEFT -> {
                if (quickMenuVisible) {
                    handleBackKey()
                    return true
                }
                if (isStandalonePlayback) {
                    showControls()
                    player?.seekBack()
                    return true
                }

                if (longPressHandled) {
                    if (progressContainer.visibility == View.VISIBLE) {
                        seekSpeedMultiplier = (seekSpeedMultiplier + 0.05f).coerceAtMost(5.2f)
                        val seekAmount = (seekStepSeconds * 1000 * seekSpeedMultiplier).toLong()
                        player?.let { p ->
                            p.seekTo((p.currentPosition - seekAmount).coerceAtLeast(0))
                        }
                        showControls()
                    }
                    return true
                }

                if (categoryPanelVisible) return false

                if (event.repeatCount == 0) {
                    leftKeyDownTime = System.currentTimeMillis()
                    longPressHandled = false
                    seekSpeedMultiplier = 1.0f
                }

                val pressDuration = System.currentTimeMillis() - leftKeyDownTime
                if (event.repeatCount > 0 && !longPressHandled && pressDuration >= LONG_PRESS_THRESHOLD) {
                    if (progressContainer.visibility == View.VISIBLE) {
                        longPressHandled = true
                        isSeekingWithLeftRight = true
                        seekSpeedMultiplier = 1.0f
                        player?.let { p ->
                            p.seekTo((p.currentPosition - seekStepSeconds * 1000L).coerceAtLeast(0))
                        }
                        showControls()
                        return true
                    }
                }
                return true
            }
            KeyEvent.KEYCODE_DPAD_RIGHT -> {
                if (quickMenuVisible) return false
                if (isStandalonePlayback) {
                    showControls()
                    player?.seekForward()
                    return true
                }

                if (rightLongPressHandled) {
                    if (progressContainer.visibility == View.VISIBLE) {
                        seekSpeedMultiplier = (seekSpeedMultiplier + 0.1f).coerceAtMost(5.2f)
                        val seekAmount = (seekStepSeconds * 1000 * seekSpeedMultiplier).toLong()
                        player?.let { p ->
                            val duration = p.duration
                            if (duration > 0) {
                                p.seekTo((p.currentPosition + seekAmount).coerceAtMost(duration))
                            }
                        }
                        showControls()
                    }
                    return true
                }

                if (categoryPanelVisible) return false

                if (event.repeatCount == 0) {
                    rightKeyDownTime = System.currentTimeMillis()
                    rightLongPressHandled = false
                    seekSpeedMultiplier = 1.0f
                }

                val pressDuration = System.currentTimeMillis() - rightKeyDownTime
                if (event.repeatCount > 0 && !rightLongPressHandled && pressDuration >= LONG_PRESS_THRESHOLD) {
                    if (progressContainer.visibility == View.VISIBLE) {
                        rightLongPressHandled = true
                        isSeekingWithLeftRight = true
                        seekSpeedMultiplier = 1.0f
                        player?.let { p ->
                            val duration = p.duration
                            if (duration > 0) {
                                p.seekTo((p.currentPosition + seekStepSeconds * 1000L).coerceAtMost(duration))
                            }
                        }
                        showControls()
                        return true
                    }
                }
                return true
            }
            KeyEvent.KEYCODE_DPAD_UP, KeyEvent.KEYCODE_CHANNEL_UP -> {
                if (quickMenuVisible) return false
                if (!categoryPanelVisible) {
                    if (isStandalonePlayback) {
                        showControls()
                        return true
                    }
                    if (channelUpLongPressHandled) return true
                    if (event.repeatCount == 0) {
                        channelUpKeyDownTime = System.currentTimeMillis()
                        channelUpLongPressHandled = false
                    }
                    val pressDuration = System.currentTimeMillis() - channelUpKeyDownTime
                    if (event.repeatCount > 0 && !channelUpLongPressHandled && pressDuration >= LONG_PRESS_THRESHOLD) {
                        if (hasMultipleSources()) {
                            channelUpLongPressHandled = true
                            previousSource()
                            return true
                        }
                    }
                }
                return false
            }
            KeyEvent.KEYCODE_DPAD_DOWN, KeyEvent.KEYCODE_CHANNEL_DOWN -> {
                if (quickMenuVisible) return false
                if (!categoryPanelVisible) {
                    if (isStandalonePlayback) {
                        showControls()
                        return true
                    }
                    if (channelDownLongPressHandled) return true
                    if (event.repeatCount == 0) {
                        channelDownKeyDownTime = System.currentTimeMillis()
                        channelDownLongPressHandled = false
                    }
                    val pressDuration = System.currentTimeMillis() - channelDownKeyDownTime
                    if (event.repeatCount > 0 && !channelDownLongPressHandled && pressDuration >= LONG_PRESS_THRESHOLD) {
                        if (hasMultipleSources()) {
                            channelDownLongPressHandled = true
                            nextSource()
                            return true
                        }
                    }
                }
                return false
            }
            KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE -> {
                showControls()
                player?.let { if (it.isPlaying) it.pause() else it.play() }
                return true
            }
        }

        if (!categoryPanelVisible && !quickMenuVisible) {
            showControls()
        }
        return false
    }

    private fun handleKeyUp(keyCode: Int, event: KeyEvent): Boolean {
        if (quickMenuVisible) return false
        when (keyCode) {
            KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER -> {
                val wasLongPressHandled = centerLongPressHandled
                centerLongPressHandled = false
                if (wasLongPressHandled || categoryPanelVisible) {
                    centerKeyDownTime = 0L
                    return true
                }
                val pressDuration = System.currentTimeMillis() - centerKeyDownTime
                if (centerKeyDownTime > 0 && pressDuration < LONG_PRESS_THRESHOLD) {
                    val currentTime = System.currentTimeMillis()
                    if (lastOkPressTime > 0 && currentTime - lastOkPressTime < OK_DOUBLE_CLICK_INTERVAL) {
                        toggleFavorite()
                        lastOkPressTime = 0L
                    } else {
                        lastOkPressTime = currentTime
                        showControls()
                        player?.let { if (it.isPlaying) it.pause() else it.play() }
                    }
                }
                centerKeyDownTime = 0L
                return true
            }
            KeyEvent.KEYCODE_DPAD_LEFT -> {
                val wasLongPressHandled = longPressHandled
                longPressHandled = false
                seekSpeedMultiplier = 1.0f
                if (wasLongPressHandled || isStandalonePlayback || categoryPanelVisible) {
                    leftKeyDownTime = 0L
                    return true
                }
                val pressDuration = System.currentTimeMillis() - leftKeyDownTime
                if (leftKeyDownTime > 0 && pressDuration < LONG_PRESS_THRESHOLD) {
                    if (progressContainer.visibility != View.VISIBLE) {
                        // On live TV without progress bar, single-press Left opens category list immediately
                        leftKeyShortPressRunnable?.let { handler.removeCallbacks(it) }
                        leftKeyShortPressRunnable = null
                        lastLeftKeyUpTime = 0L
                        showCategoryPanel()
                    } else {
                        val currentTime = System.currentTimeMillis()
                        if (lastLeftKeyUpTime > 0 && currentTime - lastLeftKeyUpTime < LEFT_DOUBLE_CLICK_INTERVAL) {
                            leftKeyShortPressRunnable?.let { handler.removeCallbacks(it) }
                            leftKeyShortPressRunnable = null
                            showCategoryPanel()
                            lastLeftKeyUpTime = 0L
                        } else {
                            lastLeftKeyUpTime = currentTime
                            leftKeyShortPressRunnable?.let { handler.removeCallbacks(it) }
                            leftKeyShortPressRunnable = Runnable {
                                if (progressContainer.visibility == View.VISIBLE) {
                                    player?.let { p ->
                                        p.seekTo((p.currentPosition - seekStepSeconds * 1000L).coerceAtLeast(0))
                                    }
                                    showControls()
                                }
                            }
                            handler.postDelayed(leftKeyShortPressRunnable!!, LEFT_DOUBLE_CLICK_INTERVAL)
                        }
                    }
                }
                leftKeyDownTime = 0L
                return true
            }
            KeyEvent.KEYCODE_DPAD_RIGHT -> {
                val wasLongPressHandled = rightLongPressHandled
                rightLongPressHandled = false
                seekSpeedMultiplier = 1.0f
                if (wasLongPressHandled || isStandalonePlayback || categoryPanelVisible) {
                    rightKeyDownTime = 0L
                    return true
                }
                val pressDuration = System.currentTimeMillis() - rightKeyDownTime
                if (rightKeyDownTime > 0 && pressDuration < LONG_PRESS_THRESHOLD) {
                    if (progressContainer.visibility == View.VISIBLE) {
                        player?.let { p ->
                            val duration = p.duration
                            if (duration > 0) {
                                p.seekTo((p.currentPosition + seekStepSeconds * 1000L).coerceAtMost(duration))
                            }
                        }
                        showControls()
                    } else {
                        // On live TV without progress bar, single-press Right opens Quick Settings menu
                        showQuickMenu()
                    }
                }
                rightKeyDownTime = 0L
                return true
            }
            KeyEvent.KEYCODE_DPAD_UP, KeyEvent.KEYCODE_CHANNEL_UP -> {
                val wasLongPressHandled = channelUpLongPressHandled
                channelUpLongPressHandled = false
                if (wasLongPressHandled || categoryPanelVisible || isStandalonePlayback) {
                    channelUpKeyDownTime = 0L
                    return true
                }
                val pressDuration = System.currentTimeMillis() - channelUpKeyDownTime
                if (channelUpKeyDownTime > 0 && pressDuration < LONG_PRESS_THRESHOLD) {
                    previousChannel()
                }
                channelUpKeyDownTime = 0L
                return true
            }
            KeyEvent.KEYCODE_DPAD_DOWN, KeyEvent.KEYCODE_CHANNEL_DOWN -> {
                val wasLongPressHandled = channelDownLongPressHandled
                channelDownLongPressHandled = false
                if (wasLongPressHandled || categoryPanelVisible || isStandalonePlayback) {
                    channelDownKeyDownTime = 0L
                    return true
                }
                val pressDuration = System.currentTimeMillis() - channelDownKeyDownTime
                if (channelDownKeyDownTime > 0 && pressDuration < LONG_PRESS_THRESHOLD) {
                    nextChannel()
                }
                channelDownKeyDownTime = 0L
                return true
            }
        }
        return false
    }

    private fun initializePlayer() {
        val ctx = requireContext()
        Log.d(
            TAG,
            "Initializing ExoPlayer (buffer=$bufferStrength, decode=$decodingMode, fallback=$allowSoftwareFallback, boost=${volumeBoostDb}dB, normalize=$volumeNormalization)"
        )

        loudnessNormalizer.enabled = volumeNormalization
        val renderersFactory = TvPlayerCore.createRenderersFactory(
            context = ctx,
            decodingMode = decodingMode,
            allowSoftwareFallback = allowSoftwareFallback,
            audioProcessor = loudnessNormalizer
        )
        val loadControl = TvPlayerCore.createLoadControl(bufferStrength, isMultiScreen = false)
        val trackSelector = TvPlayerCore.createTrackSelector(ctx, isMultiScreen = false)
        val mediaSourceFactory = TvPlayerCore.createMediaSourceFactory(ctx, userAgent)
        val livePlaybackSpeedControl = TvPlayerCore.createLivePlaybackSpeedControl()
        val audioAttributes = TvPlayerCore.createAudioAttributes()

        player = ExoPlayer.Builder(ctx, renderersFactory)
            .setLoadControl(loadControl)
            .setTrackSelector(trackSelector)
            .setMediaSourceFactory(mediaSourceFactory)
            .setLivePlaybackSpeedControl(livePlaybackSpeedControl)
            .setAudioAttributes(audioAttributes, true)
            .setVideoChangeFrameRateStrategy(C.VIDEO_CHANGE_FRAME_RATE_STRATEGY_OFF)
            .build().also { exoPlayer ->
                playerView.player = exoPlayer
                exoPlayer.playWhenReady = true
                exoPlayer.repeatMode = Player.REPEAT_MODE_OFF
                exoPlayer.videoScalingMode = C.VIDEO_SCALING_MODE_SCALE_TO_FIT

                volumeBoostController.apply(exoPlayer, baseVolume, volumeBoostDb)

                exoPlayer.addListener(object : Player.Listener {
                    override fun onPlaybackStateChanged(playbackState: Int) {
                        when (playbackState) {
                            Player.STATE_BUFFERING -> {
                                NativeLogger.d(TAG, "播放器状态: BUFFERING")
                                showLoading()
                                updateStatus("Buffering")
                                if (exoPlayer.playWhenReady) {
                                    scheduleBufferingTimeout(currentVerificationId)
                                }
                            }
                            Player.STATE_READY -> {
                                NativeLogger.i(TAG, "播放器状态: READY")
                                cancelBufferingTimeout()
                                hideLoading()
                                updateStatus(if (!exoPlayer.isPlaying) "Paused" else if (isCatchup) "Replay" else "LIVE")
                                updateProgressBarVisibility()
                                startFpsCalculation()
                            }
                            Player.STATE_ENDED -> {
                                NativeLogger.d(TAG, "播放器状态: ENDED")
                                cancelBufferingTimeout()
                                cancelStabilityConfirmation()
                                stopFpsCalculation()
                                if (!isDlnaMode && !isCurrentChannelSeekable()) {
                                    NativeLogger.w(TAG, "直播流意外结束，触发自动恢复/换源")
                                    handlePlaybackFailure("直播流中断", null, isTransient = true)
                                } else {
                                    updateStatus("Ended")
                                }
                            }
                            Player.STATE_IDLE -> {
                                NativeLogger.d(TAG, "播放器状态: IDLE")
                                stopFpsCalculation()
                                updateStatus("Idle")
                            }
                        }
                    }

                    override fun onIsPlayingChanged(isPlaying: Boolean) {
                        if (isPlaying) {
                            NativeLogger.i(TAG, ">>> 播放成功开始")
                            if (!isStandalonePlayback) onPlaybackConfirmed?.invoke(currentIndex)
                            cancelBufferingTimeout()
                            updateStatus(if (isCatchup) "Replay" else "LIVE")
                            scheduleStabilityConfirmation(currentVerificationId)
                        } else if (player?.playbackState == Player.STATE_READY) {
                            cancelBufferingTimeout()
                            cancelStabilityConfirmation()
                            updateStatus("Paused")
                        }
                    }

                    override fun onTimelineChanged(timeline: Timeline, reason: Int) {
                        updateProgressBarVisibility()
                    }

                    override fun onTracksChanged(tracks: Tracks) {
                        if (!userOverrodeAudioTrack &&
                            autoSelectedAudioVerificationId != currentVerificationId
                        ) {
                            val preferred = TvPlayerCore.findPreferredHealthyAudioTrack(tracks)
                            if (preferred != null) {
                                autoSelectedAudioVerificationId = currentVerificationId
                                NativeLogger.i(
                                    TAG,
                                    "检测到异常默认音轨，自动切换到音轨 (${formatCodecHint(preferred.format)})"
                                )
                                TvPlayerCore.applyAudioTrackOverride(exoPlayer, preferred)
                            }
                        }
                        if (quickMenuVisible &&
                            (quickMenuPage == QuickMenuPage.ROOT || quickMenuPage == QuickMenuPage.AUDIO)
                        ) {
                            renderQuickMenuPage(quickMenuPage)
                        }
                    }

                    override fun onVideoSizeChanged(videoSize: VideoSize) {
                        videoWidth = videoSize.width
                        videoHeight = videoSize.height
                        NativeLogger.d(TAG, "视频尺寸: ${videoWidth}x${videoHeight}")
                        updateVideoInfoDisplay()
                    }

                    override fun onPlayerError(error: PlaybackException) {
                        NativeLogger.e(
                            TAG,
                            ">>> 播放器错误: ${error.message}, 错误码: ${error.errorCode}, URL: $currentUrl",
                            error
                        )
                        error.cause?.let { cause ->
                            NativeLogger.e(TAG, "错误原因: ${cause.message}", cause)
                        }
                        cancelBufferingTimeout()
                        cancelStabilityConfirmation()
                        val isFatal = isFatalSourceError(error)
                        handlePlaybackFailure(
                            reason = error.message ?: "Error ${error.errorCode}",
                            error = error,
                            isTransient = !isFatal
                        )
                    }
                })

                exoPlayer.addAnalyticsListener(object : AnalyticsListener {
                    override fun onAudioSessionIdChanged(
                        eventTime: AnalyticsListener.EventTime,
                        audioSessionId: Int
                    ) {
                        volumeBoostController.apply(player, baseVolume, volumeBoostDb)
                    }

                    override fun onVideoDecoderInitialized(
                        eventTime: AnalyticsListener.EventTime,
                        decoderName: String,
                        initializedTimestampMs: Long,
                        initializationDurationMs: Long
                    ) {
                        isHardwareDecoder = TvPlayerCore.isHardwareDecoderName(decoderName)
                        videoCodec = decoderName
                        updateVideoInfoDisplay()
                    }

                    override fun onVideoInputFormatChanged(
                        eventTime: AnalyticsListener.EventTime,
                        format: Format,
                        decoderReuseEvaluation: DecoderReuseEvaluation?
                    ) {
                        format.codecs?.let {
                            if (it.isNotEmpty()) videoCodec = it
                        }
                        updateVideoInfoDisplay()
                    }
                })
            }
    }

    private fun isFatalSourceError(error: PlaybackException?): Boolean {
        if (error == null) return false
        val cause = error.cause
        if (cause is HttpDataSource.InvalidResponseCodeException) {
            if (cause.responseCode in setOf(401, 403, 404, 410, 451)) {
                return true
            }
        }
        return when (error.errorCode) {
            PlaybackException.ERROR_CODE_IO_BAD_HTTP_STATUS,
            PlaybackException.ERROR_CODE_IO_FILE_NOT_FOUND,
            PlaybackException.ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED,
            PlaybackException.ERROR_CODE_PARSING_MANIFEST_MALFORMED,
            PlaybackException.ERROR_CODE_PARSING_MANIFEST_UNSUPPORTED,
            PlaybackException.ERROR_CODE_DECODER_INIT_FAILED,
            PlaybackException.ERROR_CODE_DECODING_FORMAT_UNSUPPORTED -> true
            else -> false
        }
    }

    private fun isCurrentChannelSeekable(): Boolean {
        if (isDlnaMode) return true
        val p = player
        if (p != null && !p.currentTimeline.isEmpty && p.playbackState != Player.STATE_IDLE) {
            val duration = p.duration
            val hasFiniteDuration =
                duration != C.TIME_UNSET && duration > 0L && duration <= 86_400_000L
            val isLiveOrDynamic = p.isCurrentMediaItemLive || p.isCurrentMediaItemDynamic
            if (isLiveOrDynamic) {
                return isCatchup &&
                    p.isCurrentMediaItemSeekable &&
                    hasFiniteDuration &&
                    duration >= 60_000L
            }
            return p.isCurrentMediaItemSeekable && hasFiniteDuration
        }
        if (isCatchup) return true
        return currentIndex in channelIsSeekable.indices && channelIsSeekable[currentIndex]
    }

    private fun scheduleStabilityConfirmation(verificationId: Long) {
        cancelStabilityConfirmation()
        stabilityRunnable = Runnable {
            if (verificationId == currentVerificationId &&
                player?.isPlaying == true &&
                player?.playbackState == Player.STATE_READY
            ) {
                NativeLogger.d(TAG, "播放稳定，记住源 ${currentSourceIndex + 1} 并重置重试状态")
                retryCount = 0
                isAutoSwitching = false
                hlsFallbackAttempted = false
                triedSourcesInCycle.clear()
                SourceHealthStore.markSuccess(getCurrentChannelKey(), currentSourceIndex, currentUrl)
                val stableMime = currentMimeType
                if (!stableMime.isNullOrBlank() && currentUrl.isNotEmpty()) {
                    RedirectResolver.cacheDetectedMimeType(
                        originalUrl = currentUrl,
                        resolvedUrl = currentResolvedUrl.ifEmpty { currentUrl },
                        mimeType = stableMime
                    )
                }
            }
        }
        handler.postDelayed(stabilityRunnable!!, STABILITY_CONFIRM_MS)
    }

    private fun cancelStabilityConfirmation() {
        stabilityRunnable?.let { handler.removeCallbacks(it) }
        stabilityRunnable = null
    }

    private fun scheduleBufferingTimeout(verificationId: Long) {
        cancelBufferingTimeout()
        if (isDlnaMode) return
        bufferingTimeoutRunnable = Runnable {
            if (verificationId != currentVerificationId || !isAdded) return@Runnable
            val p = player ?: return@Runnable
            val stillStuck = p.playWhenReady &&
                (p.playbackState == Player.STATE_BUFFERING || p.playbackState == Player.STATE_IDLE)
            if (stillStuck) {
                NativeLogger.w(TAG, "源 ${currentSourceIndex + 1} 加载/缓冲超时 (${BUFFERING_TIMEOUT_MS}ms)，触发自动恢复")
                handlePlaybackFailure("加载超时", null, isTransient = false)
            }
        }
        handler.postDelayed(bufferingTimeoutRunnable!!, BUFFERING_TIMEOUT_MS)
    }

    private fun cancelBufferingTimeout() {
        bufferingTimeoutRunnable?.let { handler.removeCallbacks(it) }
        bufferingTimeoutRunnable = null
    }

    private fun cancelPendingRecovery() {
        retryRunnable?.let { handler.removeCallbacks(it) }
        retryRunnable = null
        cancelBufferingTimeout()
        cancelStabilityConfirmation()
    }

    private fun handlePlaybackFailure(
        reason: String,
        error: PlaybackException?,
        isTransient: Boolean,
        allowRetry: Boolean = true
    ) {
        val myVerificationId = currentVerificationId
        val sources = getCurrentSources()
        val hasMulti = sources.size > 1

        // Layer 3 fallback: extensionless HLS streams whose Content-Type was missing/misconfigured
        // or whose redirect probe timed out fail immediately with 3003 (container unsupported) when
        // ExoPlayer treats #EXTM3U text as a progressive media stream. Retry once as explicit HLS.
        if (error?.errorCode == PlaybackException.ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED &&
            !hlsFallbackAttempted &&
            currentMimeType != MimeTypes.APPLICATION_M3U8 &&
            currentUrl.isNotEmpty()
        ) {
            val cleanUrl = TvPlayerCore.parseStreamUrl(currentUrl, userAgent).url
            val scheme = cleanUrl.substringBefore("://", "").lowercase()
            if (scheme == "http" || scheme == "https") {
                hlsFallbackAttempted = true
                val fallbackUrl = currentResolvedUrl.ifEmpty { null }
                NativeLogger.w(
                    TAG,
                    "检测到 3003 容器无法识别，尝试以 HLS (application/x-mpegURL) 模式兜底重试: ${fallbackUrl ?: currentUrl}"
                )
                updateStatus("Retrying")
                showLoading()
                playUrl(
                    rawUrl = currentUrl,
                    expectedVerificationId = myVerificationId,
                    preResolvedUrl = fallbackUrl,
                    preResolvedMimeType = MimeTypes.APPLICATION_M3U8
                )
                return
            }
        }

        // Always invalidate cached 302 redirect on failure (tokens may have expired)
        if (currentUrl.isNotEmpty()) {
            RedirectResolver.clearCache(currentUrl)
        }

        val maxRetriesForCurrent = when {
            !allowRetry -> 0
            !hasMulti -> MAX_RETRIES_SINGLE
            !isTransient || isAutoSwitching -> 0
            else -> 1
        }

        if (retryCount < maxRetriesForCurrent && currentUrl.isNotEmpty()) {
            retryCount++
            val retryDelayMs = if (retryCount == 1) 600L else 1400L
            NativeLogger.w(TAG, "播放异常($reason)，延迟 ${retryDelayMs}ms 重试 ($retryCount/$maxRetriesForCurrent)")
            updateStatus("Retrying")
            showLoading()

            retryRunnable?.let { handler.removeCallbacks(it) }
            retryRunnable = Runnable {
                if (myVerificationId == currentVerificationId && currentUrl.isNotEmpty()) {
                    playUrl(currentUrl, expectedVerificationId = myVerificationId, forceFreshRedirect = true)
                }
            }
            handler.postDelayed(retryRunnable!!, retryDelayMs)
            return
        }

        if (!hasMulti) {
            cancelBufferingTimeout()
            player?.stop()
            player?.clearMediaItems()
            showError("播放失败: $reason")
            updateStatus("Offline")
            return
        }

        // Multi-source auto switch (circular + concurrent probing + cooldown aware)
        SourceHealthStore.markFailed(currentUrl)
        triedSourcesInCycle.add(currentSourceIndex)

        val candidates = SourceHealthStore.buildCandidateOrder(
            sources = sources,
            currentIndex = currentSourceIndex,
            direction = 1,
            excludeIndexes = triedSourcesInCycle
        )

        if (candidates.isEmpty()) {
            NativeLogger.e(TAG, "所有 ${sources.size} 个源均已尝试并失败")
            showError("播放失败: $reason")
            updateStatus("Offline")
            return
        }

        NativeLogger.i(TAG, "源 ${currentSourceIndex + 1} 失败($reason)，开始并发探测剩余 ${candidates.size} 个备用源")
        isAutoDetecting = true
        updateStatus("自动切换源...")
        showLoading()

        SourceHealthStore.backgroundExecutor.execute {
            val hit = SourceHealthStore.findFirstAvailableSource(
                sources = sources,
                candidates = candidates,
                userAgent = userAgent,
                isCancelled = {
                    myVerificationId != currentVerificationId || !isAutoDetecting || !isAdded
                },
                onChecking = { checkingIdx ->
                    activity?.runOnUiThread {
                        if (myVerificationId == currentVerificationId && isAdded && view != null) {
                            updateStatus("检测源 ${checkingIdx + 1}/${sources.size}")
                        }
                    }
                }
            )

            activity?.runOnUiThread {
                if (myVerificationId != currentVerificationId || !isAdded || view == null) {
                    return@runOnUiThread
                }
                isAutoDetecting = false

                if (hit != null) {
                    val (hitIndex, probeResult) = hit
                    NativeLogger.i(
                        TAG,
                        ">>> 自动切换到可用源 ${hitIndex + 1}/${sources.size} (${probeResult.latencyMs}ms)"
                    )
                    isAutoSwitching = true
                    currentSourceIndex = hitIndex
                    retryCount = 0
                    currentUrl = sources[hitIndex]
                    currentResolvedUrl = ""
                    currentMimeType = null
                    hlsFallbackAttempted = false

                    updateSourceIndicator()
                    playUrl(
                        rawUrl = currentUrl,
                        expectedVerificationId = myVerificationId,
                        preResolvedUrl = probeResult.resolvedUrl,
                        preResolvedMimeType = probeResult.mimeType
                    )
                } else {
                    NativeLogger.e(TAG, "剩余备用源探活全部失败")
                    showError("所有 ${sources.size} 个源均不可用")
                    updateStatus("Offline")
                }
            }
        }
    }

    private fun playUrl(
        rawUrl: String,
        expectedVerificationId: Long = currentVerificationId,
        forceFreshRedirect: Boolean = false,
        preResolvedUrl: String? = null,
        preResolvedMimeType: String? = null
    ) {
        NativeLogger.i(TAG, ">>> 开始播放URL: $rawUrl")
        val startTime = System.currentTimeMillis()

        videoWidth = 0
        videoHeight = 0
        frameRate = 0f
        stopFpsCalculation()
        updateVideoInfoDisplay()

        showLoading()
        updateStatus("Loading")
        scheduleBufferingTimeout(expectedVerificationId)

        val parsed = TvPlayerCore.parseStreamUrl(rawUrl, userAgent)

        fun startOnMainThread(resolvedUrl: String, mimeType: String?) {
            if (expectedVerificationId != currentVerificationId || !isAdded || view == null) {
                return
            }
            val exoPlayer = player ?: return
            val ctx = context ?: return
            if (resolvedUrl.isEmpty()) {
                handlePlaybackFailure("Empty stream URL", null, isTransient = false)
                return
            }

            currentResolvedUrl = resolvedUrl
            currentMimeType = mimeType
            userOverrodeAudioTrack = false
            autoSelectedAudioVerificationId = -1L
            TvPlayerCore.clearAudioTrackOverrides(exoPlayer)
            NativeLogger.d(TAG, ">>> 使用播放地址: $resolvedUrl (mime=${mimeType ?: "auto"})")
            val playStartTime = System.currentTimeMillis()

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

            val playTime = System.currentTimeMillis() - playStartTime
            val totalTime = System.currentTimeMillis() - startTime
            NativeLogger.i(TAG, ">>> 播放器准备完成 (${playTime}ms, 总耗时:${totalTime}ms)")
        }

        if (!preResolvedUrl.isNullOrEmpty()) {
            startOnMainThread(preResolvedUrl, preResolvedMimeType)
            return
        }

        SourceHealthStore.backgroundExecutor.execute {
            if (expectedVerificationId != currentVerificationId) return@execute

            val redirectStartTime = System.currentTimeMillis()
            val resolved = RedirectResolver.resolveStream(
                url = rawUrl,
                useCache = !forceFreshRedirect,
                userAgent = parsed.userAgent
            )
            if (expectedVerificationId != currentVerificationId) return@execute

            if (RedirectResolver.isSocketStreamProtocol(resolved.url)) {
                val reach = RedirectResolver.checkSocketReachable(resolved.url)
                if (expectedVerificationId != currentVerificationId) return@execute
                if (!reach.available) {
                    NativeLogger.w(
                        TAG,
                        ">>> 流主机不可达 (${reach.reason}, ${reach.latencyMs}ms): ${resolved.url}"
                    )
                    activity?.runOnUiThread {
                        if (expectedVerificationId != currentVerificationId || !isAdded || view == null) {
                            return@runOnUiThread
                        }
                        cancelBufferingTimeout()
                        handlePlaybackFailure(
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
            val redirectTime = System.currentTimeMillis() - redirectStartTime
            NativeLogger.d(
                TAG,
                ">>> 流地址解析完成 (${redirectTime}ms): ${resolved.url} (mime=${effectiveMimeType ?: "auto"})"
            )

            activity?.runOnUiThread {
                startOnMainThread(resolved.url, effectiveMimeType)
            }
        }
    }

    // FPS calculation
    private fun startFpsCalculation() {
        stopFpsCalculation()
        lastRenderedFrameCount = 0L
        lastFpsUpdateTime = System.currentTimeMillis()

        fpsUpdateRunnable = Runnable {
            calculateFps()
            handler.postDelayed(fpsUpdateRunnable!!, FPS_UPDATE_INTERVAL)
        }
        handler.postDelayed(fpsUpdateRunnable!!, FPS_UPDATE_INTERVAL)
    }

    private fun stopFpsCalculation() {
        fpsUpdateRunnable?.let { handler.removeCallbacks(it) }
        fpsUpdateRunnable = null
    }

    private fun calculateFps() {
        val p = player ?: return
        if (!p.isPlaying) {
            lastFpsUpdateTime = System.currentTimeMillis()
            lastRenderedFrameCount = 0L
            return
        }

        val currentTime = System.currentTimeMillis()
        val timeDelta = currentTime - lastFpsUpdateTime
        if (timeDelta < 800) return

        try {
            val counters = p.videoDecoderCounters
            if (counters != null) {
                val currentFrames = counters.renderedOutputBufferCount.toLong()
                if (lastRenderedFrameCount > 0 && currentFrames > lastRenderedFrameCount) {
                    val frameDelta = currentFrames - lastRenderedFrameCount
                    val calculatedFps = frameDelta * 1000f / timeDelta
                    if (calculatedFps in 10f..120f) {
                        frameRate = calculatedFps
                        updateVideoInfoDisplay()
                    }
                }
                lastRenderedFrameCount = currentFrames
                lastFpsUpdateTime = currentTime
            }
        } catch (e: Exception) {
            Log.d(TAG, "Failed to calculate FPS: ${e.message}")
        }
    }

    // Clock update
    private fun startClockUpdate() {
        stopClockUpdate()
        clockText.visibility = if (showClock) View.VISIBLE else View.GONE
        if (!showClock) return

        clockUpdateRunnable = Runnable {
            if (isAdded && view != null) {
                clockText.text = clockDateFormat.format(Date())
                handler.postDelayed(clockUpdateRunnable!!, CLOCK_UPDATE_INTERVAL)
            }
        }
        handler.post(clockUpdateRunnable!!)
    }

    private fun stopClockUpdate() {
        clockUpdateRunnable?.let { handler.removeCallbacks(it) }
        clockUpdateRunnable = null
    }

    // Network speed update (per-app UID bytes with fallback)
    private fun getAppRxBytes(): Long {
        val uidBytes = TrafficStats.getUidRxBytes(Process.myUid())
        return if (uidBytes != TrafficStats.UNSUPPORTED.toLong() && uidBytes >= 0L) {
            uidBytes
        } else {
            TrafficStats.getTotalRxBytes()
        }
    }

    private fun startNetworkSpeedUpdate() {
        stopNetworkSpeedUpdate()
        if (!showNetworkSpeed) {
            speedText.visibility = View.GONE
            return
        }
        lastRxBytes = getAppRxBytes()
        lastSpeedUpdateTime = System.currentTimeMillis()

        networkSpeedUpdateRunnable = Runnable {
            updateNetworkSpeed()
            handler.postDelayed(networkSpeedUpdateRunnable!!, NETWORK_SPEED_UPDATE_INTERVAL)
        }
        handler.postDelayed(networkSpeedUpdateRunnable!!, NETWORK_SPEED_UPDATE_INTERVAL)
    }

    private fun stopNetworkSpeedUpdate() {
        networkSpeedUpdateRunnable?.let { handler.removeCallbacks(it) }
        networkSpeedUpdateRunnable = null
    }

    private fun updateNetworkSpeed() {
        if (!isAdded || view == null) return
        if (!showNetworkSpeed) {
            speedText.visibility = View.GONE
            return
        }

        try {
            val currentRxBytes = getAppRxBytes()
            val currentTime = System.currentTimeMillis()
            val timeDelta = currentTime - lastSpeedUpdateTime

            val speedStr = if (timeDelta > 0 && lastRxBytes > 0 && currentRxBytes >= lastRxBytes) {
                val bytesDelta = currentRxBytes - lastRxBytes
                val speedBytesPerSecond = bytesDelta * 1000.0 / timeDelta
                val speedKbps = speedBytesPerSecond / 1024.0
                val speedMbps = speedKbps / 1024.0
                when {
                    speedMbps >= 1.0 -> "↓%.1f MB/s".format(speedMbps)
                    speedKbps >= 1.0 -> "↓%.0f KB/s".format(speedKbps)
                    else -> "↓%.0f B/s".format(speedBytesPerSecond)
                }
            } else {
                "↓--"
            }

            lastRxBytes = currentRxBytes
            lastSpeedUpdateTime = currentTime

            speedText.text = speedStr
            speedText.visibility = View.VISIBLE
        } catch (e: Exception) {
            Log.d(TAG, "Failed to update network speed: ${e.message}")
            speedText.visibility = View.GONE
        }
    }

    private fun getCurrentSources(): List<String> {
        return if (currentIndex in channelSources.indices && channelSources[currentIndex].isNotEmpty()) {
            channelSources[currentIndex]
        } else if (currentIndex in channelUrls.indices) {
            listOf(channelUrls[currentIndex])
        } else if (currentUrl.isNotEmpty()) {
            listOf(currentUrl)
        } else {
            emptyList()
        }
    }

    private fun hasMultipleSources(): Boolean = getCurrentSources().size > 1

    private fun nextSource() = switchSourceIteratively(1)

    private fun previousSource() = switchSourceIteratively(-1)

    /**
     * Manually switches to next/previous available source in requested direction using real probing.
     */
    private fun switchSourceIteratively(direction: Int) {
        val sources = getCurrentSources()
        if (sources.size <= 1) return

        if (isManualSwitching) {
            activity?.let {
                Toast.makeText(it, "正在检测源，请稍候...", Toast.LENGTH_SHORT).show()
            }
            return
        }

        currentVerificationId++
        val myVerificationId = currentVerificationId

        cancelPendingRecovery()
        isAutoDetecting = false
        retryCount = 0
        isAutoSwitching = false
        triedSourcesInCycle.clear()
        isManualSwitching = true

        showControls()
        showLoading()
        updateStatus("正在寻找可用源...")

        val startIndex = currentSourceIndex
        val step = if (direction >= 0) 1 else -1

        SourceHealthStore.backgroundExecutor.execute {
            try {
                var foundIndex = -1
                var foundResolvedUrl: String? = null
                var foundMimeType: String? = null
                var idx = (startIndex + step + sources.size) % sources.size
                var checked = 0

                while (checked < sources.size - 1) {
                    if (myVerificationId != currentVerificationId || !isAdded) {
                        activity?.runOnUiThread { isManualSwitching = false }
                        return@execute
                    }

                    val displayIdx = idx
                    activity?.runOnUiThread {
                        if (myVerificationId == currentVerificationId && isAdded && view != null) {
                            updateStatus("检测源 ${displayIdx + 1}/${sources.size}")
                            showControls()
                        }
                    }

                    val probe = RedirectResolver.probeSource(
                        rawUrl = sources[idx],
                        userAgent = userAgent,
                        isCancelled = { myVerificationId != currentVerificationId || !isAdded }
                    )
                    if (probe.available) {
                        foundIndex = idx
                        foundResolvedUrl = probe.resolvedUrl
                        foundMimeType = probe.mimeType
                        break
                    } else {
                        SourceHealthStore.markFailed(sources[idx])
                    }

                    idx = (idx + step + sources.size) % sources.size
                    checked++
                }

                activity?.runOnUiThread {
                    if (myVerificationId != currentVerificationId || !isAdded || view == null) {
                        isManualSwitching = false
                        return@runOnUiThread
                    }
                    isManualSwitching = false

                    val targetIndex = if (foundIndex >= 0) {
                        foundIndex
                    } else {
                        // Fallback: let user still try the immediate neighbor directly
                        (startIndex + step + sources.size) % sources.size
                    }

                    currentSourceIndex = targetIndex
                    currentUrl = sources[targetIndex]
                    currentResolvedUrl = ""
                    currentMimeType = null
                    hlsFallbackAttempted = false
                    updateSourceIndicator()
                    playUrl(
                        rawUrl = currentUrl,
                        expectedVerificationId = myVerificationId,
                        preResolvedUrl = foundResolvedUrl,
                        preResolvedMimeType = foundMimeType
                    )
                }
            } catch (e: Exception) {
                Log.e(TAG, "Source switching error: ${e.message}")
                activity?.runOnUiThread {
                    isManualSwitching = false
                    if (isAdded && view != null) hideLoading()
                }
            }
        }
    }

    private fun updateSourceIndicator() {
        val sources = getCurrentSources()
        activity?.runOnUiThread {
            if (!isAdded || view == null) return@runOnUiThread
            channelNameText.text = currentName
            if (sources.size > 1) {
                sourceText.text = getString(R.string.source_indicator, currentSourceIndex + 1, sources.size)
                sourceIndicator.visibility = View.VISIBLE
            } else {
                sourceIndicator.visibility = View.GONE
            }
        }
    }

    private fun switchChannel(newIndex: Int, immediate: Boolean = false) {
        if (channelUrls.isEmpty() || newIndex !in channelUrls.indices) return

        currentVerificationId++
        cancelPendingRecovery()
        channelSwitchDebounceRunnable?.let { handler.removeCallbacks(it) }
        channelSwitchDebounceRunnable = null

        currentIndex = newIndex
        currentUrl = channelUrls[newIndex]
        currentName = channelNames.getOrElse(newIndex) { "Channel ${newIndex + 1}" }
        currentSourceIndex = 0
        isFavorite = TvPlayerSessionStore.favoriteIndexes.contains(newIndex)
        updateFavoriteIcon()

        // Stop old stream and update OSD immediately for zero-lag zapping feedback
        player?.stop()
        player?.clearMediaItems()
        channelNameText.text = currentName
        updateSourceIndicator()
        updateProgressBarVisibility()
        showLoading()
        updateStatus("Loading")
        showControls()

        if (immediate) {
            commitChannelSwitch(newIndex)
        } else {
            // Debounce rapid UP/DOWN channel zapping so intermediate channels don't fire HTTP probes
            channelSwitchDebounceRunnable = Runnable {
                if (isAdded && view != null && currentIndex == newIndex) {
                    commitChannelSwitch(newIndex)
                }
            }
            handler.postDelayed(channelSwitchDebounceRunnable!!, CHANNEL_SWITCH_DEBOUNCE_MS)
        }
    }

    private fun commitChannelSwitch(targetIndex: Int) {
        if (targetIndex != currentIndex) return
        if (!isStandalonePlayback) {
            (activity as? MainActivity)?.addWatchHistory(targetIndex)
        }
        refreshEpgInfo(force = true)
        checkInitialFavoriteStatus()
        startChannelPlayback(requestedSourceIndex = 0)
    }

    private fun refreshEpgInfo(force: Boolean = false, allowRetry: Boolean = true) {
        if (!isAdded || activity == null) return

        if (isStandalonePlayback || channelNames.isEmpty() || currentIndex !in channelNames.indices) {
            activity?.runOnUiThread {
                if (isAdded && view != null) epgContainer.visibility = View.GONE
            }
            return
        }

        val now = System.currentTimeMillis()
        if (!force && lastEpgChannelIndex == currentIndex && now - lastEpgFetchTimeMs < EPG_THROTTLE_MS) {
            return
        }

        epgRetryRunnable?.let { handler.removeCallbacks(it) }
        epgRetryRunnable = null

        val requestIndex = currentIndex
        val name = channelNames[currentIndex]
        val epgId = channelEpgIds.getOrElse(currentIndex) { "" }

        (activity as? MainActivity)?.requestEpgInfo(name, epgId) { result ->
            activity?.runOnUiThread {
                if (!isAdded || view == null || currentIndex != requestIndex) return@runOnUiThread
                if (result != null) {
                    val currentTitle = result["currentTitle"] as? String
                    val currentRemaining = result["currentRemaining"] as? Int
                    val nextTitle = result["nextTitle"] as? String

                    var hasContent = false
                    if (!currentTitle.isNullOrEmpty()) {
                        epgCurrentTitle.text = currentTitle
                        epgCurrentTime.text = if (currentRemaining != null) {
                            getString(R.string.epg_ends_in_minutes, currentRemaining)
                        } else {
                            ""
                        }
                        epgCurrentContainer.visibility = View.VISIBLE
                        hasContent = true
                    } else {
                        epgCurrentContainer.visibility = View.GONE
                    }

                    if (!nextTitle.isNullOrEmpty()) {
                        epgNextTitle.text = nextTitle
                        epgNextContainer.visibility = View.VISIBLE
                        hasContent = true
                    } else {
                        epgNextContainer.visibility = View.GONE
                    }

                    epgContainer.visibility = if (hasContent) View.VISIBLE else View.GONE
                    if (hasContent) {
                        // Only throttle subsequent EPG queries once valid EPG data has been received
                        lastEpgChannelIndex = requestIndex
                        lastEpgFetchTimeMs = System.currentTimeMillis()
                    }
                } else {
                    epgContainer.visibility = View.GONE
                    // If EPG was still loading in background on app startup, retry once shortly
                    if (allowRetry) {
                        epgRetryRunnable = Runnable {
                            if (isAdded && view != null && currentIndex == requestIndex) {
                                refreshEpgInfo(force = true, allowRetry = false)
                            }
                        }
                        handler.postDelayed(epgRetryRunnable!!, 4_000L)
                    }
                }
            }
        }
    }

    private fun nextChannel() {
        if (channelUrls.isEmpty()) return
        val newIndex = if (currentIndex < channelUrls.size - 1) currentIndex + 1 else 0
        switchChannel(newIndex)
    }

    private fun previousChannel() {
        if (channelUrls.isEmpty()) return
        val newIndex = if (currentIndex > 0) currentIndex - 1 else channelUrls.size - 1
        switchChannel(newIndex)
    }

    private fun updateStatus(status: String) {
        activity?.runOnUiThread {
            if (!isAdded || view == null) return@runOnUiThread
            statusText.text = status
            val color = when (status) {
                "LIVE", "Replay" -> 0xFF4CAF50.toInt()
                "Buffering", "Loading", "Retrying" -> 0xFFFF9800.toInt()
                "Paused" -> 0xFF2196F3.toInt()
                "Offline", "Error" -> 0xFFF44336.toInt()
                else -> 0xFF9E9E9E.toInt()
            }
            statusText.setTextColor(color)
            statusDotDrawable.setColor(color)
            if (statusIndicator.background !== statusDotDrawable) {
                statusIndicator.background = statusDotDrawable
            }
        }
    }

    private fun updateVideoInfoDisplay() {
        activity?.runOnUiThread {
            if (!isAdded || view == null) return@runOnUiThread
            val parts = mutableListOf<String>()
            if (videoWidth > 0 && videoHeight > 0) {
                parts.add("${videoWidth}x${videoHeight}")
            }
            if (frameRate > 0) {
                parts.add("${frameRate.toInt()}fps")
            }
            if (videoCodec.isNotEmpty()) {
                parts.add(
                    if (isHardwareDecoder) getString(R.string.hardware_decode)
                    else getString(R.string.software_decode)
                )
            }

            if (parts.isNotEmpty()) {
                videoInfoText.text = parts.joinToString(" · ")
                videoInfoText.visibility = View.VISIBLE
            } else {
                videoInfoText.visibility = View.GONE
            }

            if (showFps && frameRate > 0) {
                fpsText.text = "${frameRate.toInt()} FPS"
                fpsText.visibility = View.VISIBLE
            } else {
                fpsText.visibility = View.GONE
            }

            if (showVideoInfo && videoWidth > 0 && videoHeight > 0) {
                resolutionText.text = "${videoWidth}x${videoHeight}"
                resolutionText.visibility = View.VISIBLE
            } else {
                resolutionText.visibility = View.GONE
            }

            if (showUserAgent) {
                userAgentText.text = getShortUserAgent(userAgent)
                userAgentText.visibility = View.VISIBLE
            } else {
                userAgentText.visibility = View.GONE
            }
        }
    }

    private fun getShortUserAgent(ua: String): String {
        return when {
            ua.startsWith("Wget/") -> "Wget"
            ua.contains("Windows") -> "Windows"
            ua.contains("Macintosh") -> "Mac"
            ua.contains("Linux") -> "Linux"
            ua.contains("Android") -> "Android"
            ua.contains("iPhone") || ua.contains("iPad") -> "iOS"
            ua.startsWith("VLC/") -> "VLC"
            ua.startsWith("Lavf/") -> "FFmpeg"
            ua.contains("Chrome") && !ua.contains("Edge") -> "Chrome"
            ua.contains("Firefox") -> "Firefox"
            ua.contains("Safari") && !ua.contains("Chrome") -> "Safari"
            ua.contains("Edge") -> "Edge"
            else -> ua.take(10)
        }
    }

    private fun showLoading() {
        activity?.runOnUiThread {
            if (!isAdded || view == null) return@runOnUiThread
            loadingIndicator.visibility = View.VISIBLE
            errorText.visibility = View.GONE
        }
    }

    private fun hideLoading() {
        activity?.runOnUiThread {
            if (!isAdded || view == null) return@runOnUiThread
            loadingIndicator.visibility = View.GONE
            errorText.visibility = View.GONE
        }
    }

    private fun showError(message: String) {
        activity?.runOnUiThread {
            if (!isAdded || view == null) return@runOnUiThread
            loadingIndicator.visibility = View.GONE
            errorText.visibility = View.VISIBLE
            errorText.text = message
        }
    }

    private fun showControls() {
        controlsVisible = true
        topBar.visibility = View.VISIBLE
        bottomBar.visibility = View.VISIBLE
        topBar.animate().alpha(1f).setDuration(200).start()
        bottomBar.animate().alpha(1f).setDuration(200).start()
        scheduleHideControls()
        refreshEpgInfo(force = false)
    }

    private fun hideControls() {
        controlsVisible = false
        topBar.animate().alpha(0f).setDuration(200).withEndAction {
            if (!controlsVisible && isAdded && view != null) {
                topBar.visibility = View.GONE
            }
        }.start()
        bottomBar.animate().alpha(0f).setDuration(200).withEndAction {
            if (!controlsVisible && isAdded && view != null) {
                bottomBar.visibility = View.GONE
            }
        }.start()
    }

    private fun scheduleHideControls() {
        hideControlsRunnable?.let { handler.removeCallbacks(it) }
        hideControlsRunnable = Runnable {
            if (!categoryPanelVisible && !quickMenuVisible) {
                hideControls()
            }
        }
        handler.postDelayed(hideControlsRunnable!!, CONTROLS_HIDE_DELAY)
    }

    private fun startProgressUpdate() {
        progressUpdateRunnable?.let { handler.removeCallbacks(it) }
        progressUpdateRunnable = Runnable {
            updateProgress()
            handler.postDelayed(progressUpdateRunnable!!, PROGRESS_UPDATE_INTERVAL)
        }
        handler.post(progressUpdateRunnable!!)
    }

    private fun stopProgressUpdate() {
        progressUpdateRunnable?.let { handler.removeCallbacks(it) }
        progressUpdateRunnable = null
    }

    private fun updateProgressBarVisibility() {
        if (isDlnaMode) {
            progressContainer.visibility = View.VISIBLE
            helpText.visibility = View.GONE
            startProgressUpdate()
            return
        }

        val shouldShow = when (progressBarMode) {
            "never" -> false
            "always" -> true
            else -> isCurrentChannelSeekable()
        }

        if (shouldShow) {
            progressContainer.visibility = View.VISIBLE
            helpText.visibility = View.GONE
            startProgressUpdate()
        } else {
            progressContainer.visibility = View.GONE
            helpText.visibility = View.VISIBLE
            stopProgressUpdate()
        }
    }

    private fun updateProgress() {
        val p = player ?: return
        val position = p.currentPosition.coerceAtLeast(0L)
        val duration = p.duration
        if (duration != C.TIME_UNSET && duration > 0L) {
            val max = progressBar.max.coerceAtLeast(1)
            progressBar.progress = (position * max / duration).toInt().coerceIn(0, max)
            progressCurrent.text = formatTime(position)
            progressDuration.text = formatTime(duration)
        }
    }

    private fun formatTime(ms: Long): String {
        val totalSeconds = (ms / 1000).coerceAtLeast(0L)
        val hours = totalSeconds / 3600
        val minutes = (totalSeconds % 3600) / 60
        val seconds = totalSeconds % 60
        return if (hours > 0) {
            String.format(Locale.US, "%d:%02d:%02d", hours, minutes, seconds)
        } else {
            String.format(Locale.US, "%02d:%02d", minutes, seconds)
        }
    }

    private fun toggleFavorite() {
        if (currentIndex < 0 || isStandalonePlayback) return
        val mainActivity = activity as? MainActivity ?: return
        val targetIndex = currentIndex

        mainActivity.toggleFavorite(targetIndex) { newFavoriteStatus ->
            mainActivity.runOnUiThread {
                if (!isAdded || view == null || currentIndex != targetIndex) return@runOnUiThread
                if (newFavoriteStatus != null) {
                    isFavorite = newFavoriteStatus
                    TvPlayerSessionStore.setFavorite(targetIndex, newFavoriteStatus)
                    updateFavoriteIcon()
                    val message = if (newFavoriteStatus) {
                        getString(R.string.added_to_favorites)
                    } else {
                        getString(R.string.removed_from_favorites)
                    }
                    Toast.makeText(requireContext(), message, Toast.LENGTH_SHORT).show()
                } else {
                    Toast.makeText(requireContext(), getString(R.string.operation_failed), Toast.LENGTH_SHORT).show()
                }
            }
        }
    }

    private fun updateFavoriteIcon() {
        favoriteIcon.visibility = if (isFavorite) View.VISIBLE else View.GONE
    }

    private fun checkInitialFavoriteStatus() {
        if (currentIndex < 0 || isStandalonePlayback) return
        val mainActivity = activity as? MainActivity ?: return
        val targetIndex = currentIndex

        mainActivity.isFavorite(targetIndex) { favoriteStatus ->
            mainActivity.runOnUiThread {
                if (!isAdded || view == null || currentIndex != targetIndex) return@runOnUiThread
                isFavorite = favoriteStatus
                TvPlayerSessionStore.setFavorite(targetIndex, favoriteStatus)
                updateFavoriteIcon()
            }
        }
    }

    private fun closePlayer() {
        currentVerificationId++
        isAutoDetecting = false
        cancelNumberKeyInput()
        channelSwitchDebounceRunnable?.let { handler.removeCallbacks(it) }
        channelSwitchDebounceRunnable = null
        cancelPendingRecovery()
        try {
            volumeBoostController.release()
            playerView.player = null
            player?.stop()
            player?.release()
            player = null
        } catch (e: Exception) {
            Log.e(TAG, "Error releasing player", e)
        }
        onCloseListener?.invoke()
    }

    // DLNA control methods
    private var isDlnaMuted = false

    fun pause() {
        activity?.runOnUiThread { player?.pause() }
    }

    fun play() {
        activity?.runOnUiThread { player?.play() }
    }

    fun seekTo(positionMs: Long) {
        activity?.runOnUiThread { player?.seekTo(positionMs.coerceAtLeast(0L)) }
    }

    fun setVolume(volume: Int) {
        activity?.runOnUiThread {
            baseVolume = (volume / 100f).coerceIn(0f, 1f)
            if (volume > 0) {
                isDlnaMuted = false
            }
            val effectiveVol = if (isDlnaMuted) 0f else baseVolume
            volumeBoostController.apply(player, effectiveVol, volumeBoostDb)
        }
    }

    fun setMute(muted: Boolean) {
        activity?.runOnUiThread {
            isDlnaMuted = muted
            val effectiveVol = if (muted) 0f else baseVolume
            volumeBoostController.apply(player, effectiveVol, volumeBoostDb)
        }
    }

    fun getPlaybackState(): Map<String, Any?> {
        val p = player
        val rawPosition = p?.currentPosition ?: 0L
        val safePosition = if (rawPosition > 0L && rawPosition != C.TIME_UNSET) rawPosition else 0L
        val rawDuration = p?.duration ?: 0L
        val safeDuration = if (rawDuration > 0L && rawDuration != C.TIME_UNSET) rawDuration else 0L
        return mapOf(
            "isPlaying" to (p?.isPlaying ?: false),
            "position" to safePosition,
            "duration" to safeDuration,
            "muted" to isDlnaMuted,
            "fps" to frameRate,
            "state" to when (p?.playbackState) {
                Player.STATE_IDLE -> "idle"
                Player.STATE_BUFFERING -> "buffering"
                Player.STATE_READY -> if (p.isPlaying) "playing" else "paused"
                Player.STATE_ENDED -> "ended"
                else -> "unknown"
            }
        )
    }

    override fun onResume() {
        super.onResume()
        activity?.window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

        if (!hasPausedOnce) return
        hasPausedOnce = false

        player?.let { p ->
            if (p.playbackState == Player.STATE_IDLE || p.playbackState == Player.STATE_ENDED) {
                val sources = getCurrentSources()
                if (sources.isNotEmpty() && currentSourceIndex in sources.indices) {
                    playUrl(sources[currentSourceIndex], expectedVerificationId = currentVerificationId)
                }
            } else {
                p.playWhenReady = true
            }
        } ?: run {
            initializePlayer()
            val sources = getCurrentSources()
            if (sources.isNotEmpty() && currentSourceIndex in sources.indices) {
                playUrl(sources[currentSourceIndex], expectedVerificationId = currentVerificationId)
            }
        }
    }

    override fun onPause() {
        super.onPause()
        hasPausedOnce = true
        cancelBufferingTimeout()
        cancelStabilityConfirmation()
        player?.playWhenReady = false
    }

    override fun onDestroyView() {
        super.onDestroyView()
        currentVerificationId++
        isAutoDetecting = false
        handler.removeCallbacksAndMessages(null)
        hideControlsRunnable = null
        retryRunnable = null
        bufferingTimeoutRunnable = null
        stabilityRunnable = null
        leftKeyShortPressRunnable = null
        numberInputCommitRunnable = null
        channelSwitchDebounceRunnable = null
        epgRetryRunnable = null
        fpsUpdateRunnable = null
        clockUpdateRunnable = null
        progressUpdateRunnable = null
        networkSpeedUpdateRunnable = null

        volumeBoostController.release()
        playerView.player = null
        player?.release()
        player = null
        activity?.window?.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    data class CategoryItem(val name: String, val count: Int, val isFavorites: Boolean = false)
    data class ChannelItem(val index: Int, val name: String, val isPlaying: Boolean)
    data class QuickMenuItem(
        val title: String,
        val subtitle: String = "",
        val value: String = "",
        val selected: Boolean = false,
        val onClick: () -> Unit
    )

    class CategoryViewHolder(view: View) : RecyclerView.ViewHolder(view) {
        val nameText: TextView = view.findViewById(R.id.category_name)
        val countText: TextView = view.findViewById(R.id.category_count)
    }

    class ChannelViewHolder(view: View) : RecyclerView.ViewHolder(view) {
        val nameText: TextView = view.findViewById(R.id.channel_name)
        val playingIcon: ImageView = view.findViewById(R.id.playing_icon)
    }

    class QuickMenuViewHolder(view: View) : RecyclerView.ViewHolder(view) {
        val titleText: TextView = view.findViewById(R.id.menu_item_title)
        val subtitleText: TextView = view.findViewById(R.id.menu_item_subtitle)
        val valueText: TextView = view.findViewById(R.id.menu_item_value)
    }
}
