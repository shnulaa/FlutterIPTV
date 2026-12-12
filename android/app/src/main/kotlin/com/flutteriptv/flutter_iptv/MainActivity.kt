package com.flutteriptv.flutter_iptv

import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.media.audiofx.DynamicsProcessing
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.view.KeyEvent
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import androidx.activity.OnBackPressedCallback
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterFragmentActivity() {
    private val TAG = "MainActivity"
    private val CHANNEL = "com.flutteriptv/platform"
    private val PLAYER_CHANNEL = "com.flutteriptv/native_player"
    private val INSTALL_CHANNEL = "com.flutteriptv/install"
    private val LOG_CHANNEL = "com.flutteriptv/native_log"

    private var playerFragment: NativePlayerFragment? = null
    private var multiScreenFragment: MultiScreenPlayerFragment? = null
    private var playerContainer: FrameLayout? = null
    private var playerMethodChannel: MethodChannel? = null
    private var activePlayerSessionId: Long = 0L
    private var multicastLock: WifiManager.MulticastLock? = null
    private var mobileDynamicsProcessing: DynamicsProcessing? = null

    private lateinit var backPressedCallback: OnBackPressedCallback

    // 记住分屏状态（用于单屏 <-> 分屏快速切换）
    data class ScreenState(
        var channelIndex: Int = -1,
        var channelName: String = "",
        var channelUrl: String = "",
        var currentSourceIndex: Int = 0
    )

    private var savedMultiScreenStates = Array(4) { ScreenState() }
    private var savedActiveScreenIndex = 0
    private var savedFocusedScreenIndex = 0

    // 标记是否是从分屏退出到单频道播放（这种情况下单频道退出时不应覆盖分屏状态）
    private var isFromMultiScreen: Boolean = false
    private var playbackResumeSessionId: Long? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        Log.d(TAG, "configureFlutterEngine called")

        // Initialize Native Logger
        val logChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, LOG_CHANNEL)
        NativeLogger.init(logChannel)
        logChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "setLogLevel" -> {
                    val level = call.argument<String>("level") ?: "off"
                    NativeLogger.setLogLevel(level)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        // Platform detection channel
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "isTV" -> result.success(isAndroidTV())
                "getDeviceType" -> result.success(getDeviceType())
                "getLaunchOnBoot" -> result.success(TvBootReceiver.isEnabled(this))
                "setLaunchOnBoot" -> {
                    val enabled = call.argument<Boolean>("enabled")
                    if (enabled == null) {
                        result.error("INVALID_ARGUMENT", "Expected an enabled value", null)
                    } else {
                        try {
                            TvBootReceiver.setEnabled(this, enabled)
                            result.success(true)
                        } catch (error: RuntimeException) {
                            result.error("BOOT_SETTING_FAILED", error.message, null)
                        }
                    }
                }
                "getCpuAbi" -> result.success(Build.SUPPORTED_ABIS.firstOrNull() ?: "armeabi-v7a")
                "setKeepScreenOn" -> {
                    val enable = call.argument<Boolean>("enable") ?: true
                    runOnUiThread {
                        if (enable) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        }
                    }
                    Log.d(TAG, "setKeepScreenOn: $enable")
                    result.success(true)
                }
                "setMulticastLock" -> {
                    val enable = call.argument<Boolean>("enable") ?: false
                    val ok = setMulticastLock(enable)
                    result.success(ok)
                }
                else -> result.notImplemented()
            }
        }

        // APK install channel
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, INSTALL_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "installApk" -> {
                    val filePath = call.argument<String>("filePath")
                    if (filePath != null) {
                        try {
                            installApk(filePath)
                            result.success(true)
                        } catch (e: Exception) {
                            Log.e(TAG, "Failed to install APK", e)
                            result.error("INSTALL_ERROR", e.message, null)
                        }
                    } else {
                        result.error("INVALID_PATH", "APK file path is required", null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        // Native player channel
        playerMethodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PLAYER_CHANNEL)
        playerMethodChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "launchPlayer" -> {
                    val url = call.argument<String>("url")
                    val name = call.argument<String>("name") ?: ""
                    val index = call.argument<Int>("index") ?: 0
                    val urls = call.argument<List<String>>("urls")
                    val names = call.argument<List<String>>("names")
                    val groups = call.argument<List<String>>("groups")
                    @Suppress("UNCHECKED_CAST")
                    val sources = call.argument<List<List<String>>>("sources")
                    val logos = call.argument<List<String>>("logos")
                    val fallbackLogos = call.argument<List<String>>("fallbackLogos")
                    val epgIds = call.argument<List<String>>("epgIds")
                    val isSeekable = call.argument<List<Boolean>>("isSeekable")
                    val favoriteIndexes = call.argument<List<Int>>("favoriteIndexes")
                    val isDlnaMode = call.argument<Boolean>("isDlnaMode") ?: false
                    val isCatchup = call.argument<Boolean>("isCatchup") ?: false
                    val showProgrammeTimeline = call.argument<Boolean>("showProgrammeTimeline") ?: false
                    val standalone = isDlnaMode || isCatchup
                    val bufferStrength = call.argument<String>("bufferStrength") ?: "fast"
                    val showFps = call.argument<Boolean>("showFps") ?: true
                    val showClock = call.argument<Boolean>("showClock") ?: true
                    val showNetworkSpeed = call.argument<Boolean>("showNetworkSpeed") ?: true
                    val showVideoInfo = call.argument<Boolean>("showVideoInfo") ?: true
                    val progressBarMode = call.argument<String>("progressBarMode") ?: "auto"
                    val seekStepSeconds = call.argument<Int>("seekStepSeconds") ?: 10
                    val showChannelName = call.argument<Boolean>("showChannelName") ?: false
                    val userAgent = call.argument<String>("userAgent") ?: TvPlayerCore.DEFAULT_USER_AGENT
                    val showUserAgent = call.argument<Boolean>("showUserAgent") ?: false
                    val volumeBoostDb = call.argument<Int>("volumeBoostDb") ?: 0
                    val volumeNormalization = call.argument<Boolean>("volumeNormalization") ?: false
                    val decodingMode = call.argument<String>("decodingMode") ?: "auto"
                    val allowSoftwareFallback = call.argument<Boolean>("allowSoftwareFallback") ?: true
                    val initialSourceIndex = call.argument<Int>("initialSourceIndex") ?: 0
                    val sessionId = call.argument<Number>("sessionId")?.toLong() ?: (activePlayerSessionId + 1L)

                    // Persist settings and catalog in memory store (avoids Fragment Bundle 1MB Binder limit)
                    if (!standalone) {
                        TvPlayerSessionStore.updateCatalog(
                            urls = urls,
                            names = names,
                            groups = groups,
                            sources = sources,
                            logos = logos,
                            epgIds = epgIds,
                            isSeekable = isSeekable,
                            fallbackLogos = fallbackLogos
                        )
                        TvPlayerSessionStore.updateFavorites(favoriteIndexes)
                    }
                    TvPlayerSessionStore.bufferStrength = bufferStrength
                    TvPlayerSessionStore.showFps = showFps
                    TvPlayerSessionStore.showClock = showClock
                    TvPlayerSessionStore.showNetworkSpeed = showNetworkSpeed
                    TvPlayerSessionStore.showVideoInfo = showVideoInfo
                    TvPlayerSessionStore.progressBarMode = progressBarMode
                    TvPlayerSessionStore.seekStepSeconds = seekStepSeconds
                    TvPlayerSessionStore.showChannelName = showChannelName
                    TvPlayerSessionStore.userAgent = userAgent
                    TvPlayerSessionStore.showUserAgent = showUserAgent
                    TvPlayerSessionStore.volumeBoostDb = volumeBoostDb
                    TvPlayerSessionStore.volumeNormalization = volumeNormalization
                    TvPlayerSessionStore.decodingMode = decodingMode
                    TvPlayerSessionStore.allowSoftwareFallback = allowSoftwareFallback

                    if (url != null) {
                        Log.d(
                            TAG,
                            "Launching native player fragment: $name (index=$index/${urls?.size ?: 0}, isDlna=$isDlnaMode, buffer=$bufferStrength, decode=$decodingMode, fallback=$allowSoftwareFallback, boost=${volumeBoostDb}dB)"
                        )
                        try {
                            playbackResumeSessionId = sessionId.takeUnless { standalone }
                            isFromMultiScreen = false
                            showPlayerFragment(
                                url = url,
                                name = name,
                                index = index,
                                isDlnaMode = isDlnaMode,
                                isCatchup = isCatchup,
                                showProgrammeTimeline = showProgrammeTimeline,
                                initialSourceIndex = initialSourceIndex,
                                sessionId = sessionId
                            )
                            result.success(true)
                        } catch (e: Exception) {
                            Log.e(TAG, "Failed to launch player", e)
                            result.error("LAUNCH_ERROR", e.message, null)
                        }
                    } else {
                        result.error("INVALID_URL", "Video URL is required", null)
                    }
                }
                "closePlayer" -> {
                    hidePlayerFragment()
                    result.success(true)
                }
                "isNativePlayerAvailable" -> {
                    result.success(isAndroidTV())
                }
                "pause" -> {
                    playerFragment?.pause()
                    result.success(true)
                }
                "play" -> {
                    playerFragment?.play()
                    result.success(true)
                }
                "seekTo" -> {
                    val position = call.argument<Number>("position")?.toLong() ?: 0L
                    Log.d(TAG, "DLNA seekTo: position=$position, playerFragment=${playerFragment != null}")
                    playerFragment?.seekTo(position)
                    result.success(true)
                }
                "setVolume" -> {
                    val volume = call.argument<Int>("volume") ?: 100
                    playerFragment?.setVolume(volume)
                    result.success(true)
                }
                "setMute" -> {
                    val muted = call.argument<Boolean>("muted") ?: false
                    playerFragment?.setMute(muted)
                    result.success(true)
                }
                "getPlaybackState" -> {
                    val state = playerFragment?.getPlaybackState()
                    result.success(state)
                }
                "launchMultiScreen" -> {
                    val urls = call.argument<List<String>>("urls")
                    val names = call.argument<List<String>>("names")
                    val groups = call.argument<List<String>>("groups")
                    @Suppress("UNCHECKED_CAST")
                    val sources = call.argument<List<List<String>>>("sources")
                    val logos = call.argument<List<String>>("logos")
                    val fallbackLogos = call.argument<List<String>>("fallbackLogos")
                    val favoriteIndexes = call.argument<List<Int>>("favoriteIndexes")
                    val initialChannelIndex = call.argument<Int>("initialChannelIndex") ?: 0
                    val volumeBoostDb = call.argument<Int>("volumeBoostDb") ?: 0
                    val volumeNormalization = call.argument<Boolean>("volumeNormalization") ?: false
                    val defaultScreenPosition = call.argument<Int>("defaultScreenPosition") ?: 1
                    val restoreActiveIndex = call.argument<Int>("restoreActiveIndex") ?: -1
                    @Suppress("UNCHECKED_CAST")
                    val restoreScreenChannels = call.argument<List<Int?>>("restoreScreenChannels")
                    val restoreScreenSourceIndexes = call.argument<List<Int>>("restoreScreenSourceIndexes")
                    val showChannelName = call.argument<Boolean>("showChannelName") ?: false
                    val userAgent = call.argument<String>("userAgent") ?: TvPlayerCore.DEFAULT_USER_AGENT
                    val bufferStrength = call.argument<String>("bufferStrength") ?: TvPlayerSessionStore.bufferStrength
                    val decodingMode = call.argument<String>("decodingMode") ?: TvPlayerSessionStore.decodingMode
                    val allowSoftwareFallback = call.argument<Boolean>("allowSoftwareFallback")
                        ?: TvPlayerSessionStore.allowSoftwareFallback

                    if (urls != null && names != null && groups != null) {
                        TvPlayerSessionStore.updateCatalog(
                            urls = urls,
                            names = names,
                            groups = groups,
                            sources = sources,
                            logos = logos,
                            fallbackLogos = fallbackLogos
                        )
                        if (favoriteIndexes != null) {
                            TvPlayerSessionStore.updateFavorites(favoriteIndexes)
                        }
                        TvPlayerSessionStore.volumeBoostDb = volumeBoostDb
                        TvPlayerSessionStore.volumeNormalization = volumeNormalization
                        TvPlayerSessionStore.defaultScreenPosition = defaultScreenPosition
                        TvPlayerSessionStore.showChannelName = showChannelName
                        TvPlayerSessionStore.userAgent = userAgent
                        TvPlayerSessionStore.bufferStrength = bufferStrength
                        TvPlayerSessionStore.decodingMode = decodingMode
                        TvPlayerSessionStore.allowSoftwareFallback = allowSoftwareFallback

                        Log.d(
                            TAG,
                            "Launching multi-screen player with ${urls.size} channels, initial=$initialChannelIndex, boost=${volumeBoostDb}dB, buffer=$bufferStrength, decode=$decodingMode, restoreActive=$restoreActiveIndex"
                        )
                        try {
                            playbackResumeSessionId = call.argument<Number>("sessionId")?.toLong()
                            showMultiScreenFragment(
                                initialChannelIndex = initialChannelIndex,
                                restoreFromLocal = false,
                                restoreActiveIndex = restoreActiveIndex,
                                restoreScreenChannels = restoreScreenChannels,
                                restoreScreenSourceIndexes = restoreScreenSourceIndexes,
                                initialSourceIndex = 0
                            )
                            result.success(true)
                        } catch (e: Exception) {
                            Log.e(TAG, "Failed to launch multi-screen player", e)
                            result.error("LAUNCH_ERROR", e.message, null)
                        }
                    } else {
                        result.error("INVALID_DATA", "Channel data is required", null)
                    }
                }
                "closeMultiScreen" -> {
                    hideMultiScreenFragment()
                    result.success(true)
                }
                "setMobileVolumeNormalization" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    val ok = setMobileVolumeNormalization(enabled)
                    result.success(ok)
                }
                else -> result.notImplemented()
            }
        }
    }

    fun requestEpgInfo(channelName: String, epgId: String, callback: (Map<String, Any?>?) -> Unit) {
        runOnUiThread {
            playerMethodChannel?.invokeMethod(
                "getEpgInfo",
                mapOf("channelName" to channelName, "epgId" to epgId),
                object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        @Suppress("UNCHECKED_CAST")
                        callback(result as? Map<String, Any?>)
                    }

                    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                        Log.e(TAG, "EPG request error: $errorMessage")
                        callback(null)
                    }

                    override fun notImplemented() {
                        Log.e(TAG, "EPG request method not implemented on Flutter side")
                        callback(null)
                    }
                }
            )
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Log.d(TAG, "onCreate called")

        playerContainer = FrameLayout(this).apply {
            id = View.generateViewId()
            visibility = View.GONE
            setBackgroundColor(0xFF000000.toInt())
        }

        addContentView(
            playerContainer,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        )

        backPressedCallback = object : OnBackPressedCallback(false) {
            override fun handleOnBackPressed() {
                Log.d(
                    TAG,
                    "OnBackPressedCallback triggered, multiScreen=${multiScreenFragment != null}, player=${playerFragment != null}"
                )
                if (multiScreenFragment != null) {
                    multiScreenFragment?.handleBackKey()
                } else {
                    playerFragment?.handleBackKey()
                }
            }
        }
        onBackPressedDispatcher.addCallback(this, backPressedCallback)
    }

    @Suppress("DEPRECATION")
    private fun enterImmersiveFullscreen() {
        window.setFlags(
            WindowManager.LayoutParams.FLAG_FULLSCREEN,
            WindowManager.LayoutParams.FLAG_FULLSCREEN
        )
        window.decorView.systemUiVisibility = (
            View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                or View.SYSTEM_UI_FLAG_FULLSCREEN
                or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                or View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
        )
    }

    @Suppress("DEPRECATION")
    private fun exitImmersiveFullscreen() {
        window.clearFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN)
        window.decorView.systemUiVisibility = View.SYSTEM_UI_FLAG_VISIBLE
    }

    private fun showPlayerFragment(
        url: String,
        name: String,
        index: Int,
        isDlnaMode: Boolean = false,
        isCatchup: Boolean = false,
        showProgrammeTimeline: Boolean = false,
        initialSourceIndex: Int = 0,
        sessionId: Long = activePlayerSessionId + 1L
    ) {
        Log.d(
            TAG,
            "showPlayerFragment name=$name, index=$index, isDlnaMode=$isDlnaMode, sessionId=$sessionId, sourceIndex=$initialSourceIndex, buffer=${TvPlayerSessionStore.bufferStrength}, decode=${TvPlayerSessionStore.decodingMode}"
        )

        // Detach previous fragment's close callback so replacing directly (e.g. DLNA next episode) never fires stale close
        playerFragment?.onCloseListener = null
        activePlayerSessionId = sessionId

        backPressedCallback.isEnabled = true
        enterImmersiveFullscreen()
        playerContainer?.visibility = View.VISIBLE

        val resumeSessionId = playbackResumeSessionId
        playerFragment = NativePlayerFragment.newInstance(
            videoUrl = url,
            channelName = name,
            channelIndex = index,
            isDlnaMode = isDlnaMode,
            isCatchup = isCatchup,
            initialSourceIndex = initialSourceIndex
        ).apply {
            onPlaybackConfirmed = { channelIndex ->
                if (resumeSessionId != null && playerFragment === this && !isFromMultiScreen) {
                    playerMethodChannel?.invokeMethod(
                        "savePlaybackResume",
                        mapOf("sessionId" to resumeSessionId, "channelIndex" to channelIndex)
                    )
                }
            }
            onCloseListener = {
                runOnUiThread {
                    hidePlayerFragment(expectedSessionId = sessionId)
                }
            }
            if (showProgrammeTimeline && !isDlnaMode && !isCatchup) {
                onOpenProgrammeTimeline = { channelIndex, sourceIndex ->
                    hidePlayerFragment(
                        expectedSessionId = sessionId,
                        programmeChannelIndex = channelIndex,
                        programmeSourceIndex = sourceIndex
                    )
                }
            }
            onEnterMultiScreen = { channelIndex, sourceIndex ->
                runOnUiThread {
                    if (!isCatchup && TvPlayerSessionStore.urls.isNotEmpty() && TvPlayerSessionStore.names.isNotEmpty()) {
                        hidePlayerFragment(expectedSessionId = sessionId)
                        showMultiScreenFragment(
                            initialChannelIndex = channelIndex,
                            restoreFromLocal = true,
                            initialSourceIndex = sourceIndex
                        )
                    }
                }
            }
        }

        supportFragmentManager.beginTransaction()
            .replace(playerContainer!!.id, playerFragment!!)
            .commitAllowingStateLoss()
    }

    private fun hidePlayerFragment(
        expectedSessionId: Long? = null,
        programmeChannelIndex: Int? = null,
        programmeSourceIndex: Int? = null
    ) {
        if (expectedSessionId != null && expectedSessionId != activePlayerSessionId) {
            Log.d(TAG, "hidePlayerFragment: ignoring stale session $expectedSessionId (active=$activePlayerSessionId)")
            return
        }
        val fragmentToHide = playerFragment ?: return
        val closingSessionId = activePlayerSessionId
        Log.d(TAG, "hidePlayerFragment: sessionId=$closingSessionId, isFromMultiScreen=$isFromMultiScreen")

        backPressedCallback.isEnabled = false

        fragmentToHide.onCloseListener = null
        fragmentToHide.onOpenProgrammeTimeline = null
        supportFragmentManager.beginTransaction()
            .remove(fragmentToHide)
            .commitAllowingStateLoss()
        playerFragment = null
        playerContainer?.visibility = View.GONE

        exitImmersiveFullscreen()

        playerMethodChannel?.invokeMethod(
            "onPlayerClosed",
            mapOf(
                "sessionId" to closingSessionId,
                "programmeChannelIndex" to programmeChannelIndex,
                "programmeSourceIndex" to programmeSourceIndex
            )
        )

        isFromMultiScreen = false
    }

    private fun showMultiScreenFragment(
        initialChannelIndex: Int = 0,
        restoreFromLocal: Boolean = false,
        restoreActiveIndex: Int = -1,
        restoreScreenChannels: List<Int?>? = null,
        restoreScreenSourceIndexes: List<Int>? = null,
        initialSourceIndex: Int = 0
    ) {
        val urls = TvPlayerSessionStore.urls
        val names = TvPlayerSessionStore.names
        val shouldRestoreFromFlutter = restoreActiveIndex >= 0 && restoreScreenChannels != null

        Log.d(
            TAG,
            "showMultiScreenFragment channels=${urls.size}, initial=$initialChannelIndex, sourceIndex=$initialSourceIndex, restoreFromLocal=$restoreFromLocal, restoreFromFlutter=$shouldRestoreFromFlutter"
        )

        backPressedCallback.isEnabled = true
        enterImmersiveFullscreen()
        playerContainer?.visibility = View.VISIBLE

        val savedStatesArrayList: ArrayList<ArrayList<String>>?
        val finalRestoreActiveIndex: Int
        val finalRestoreFocusedIndex: Int

        if (shouldRestoreFromFlutter && restoreScreenChannels != null) {
            savedStatesArrayList = ArrayList(restoreScreenChannels.mapIndexed { screenIdx, channelIndex ->
                if (channelIndex != null && channelIndex in urls.indices) {
                    val savedSrcIdx = restoreScreenSourceIndexes?.getOrNull(screenIdx)?.coerceAtLeast(0) ?: 0
                    arrayListOf(
                        channelIndex.toString(),
                        names.getOrElse(channelIndex) { "" },
                        urls.getOrElse(channelIndex) { "" },
                        savedSrcIdx.toString()
                    )
                } else {
                    arrayListOf("-1", "", "", "0")
                }
            })
            finalRestoreActiveIndex = restoreActiveIndex
            finalRestoreFocusedIndex = restoreActiveIndex
        } else if (restoreFromLocal) {
            savedStatesArrayList = ArrayList(savedMultiScreenStates.map {
                arrayListOf(
                    it.channelIndex.toString(),
                    it.channelName,
                    it.channelUrl,
                    it.currentSourceIndex.toString()
                )
            })
            finalRestoreActiveIndex = savedActiveScreenIndex
            finalRestoreFocusedIndex = savedFocusedScreenIndex
        } else {
            savedStatesArrayList = null
            finalRestoreActiveIndex = -1
            finalRestoreFocusedIndex = -1
        }

        val resumeSessionId = playbackResumeSessionId
        multiScreenFragment = MultiScreenPlayerFragment.newInstance(
            initialChannelIndex = initialChannelIndex,
            initialSourceIndex = initialSourceIndex,
            restoreActiveIndex = finalRestoreActiveIndex,
            restoreFocusedIndex = finalRestoreFocusedIndex,
            restoreScreenStates = savedStatesArrayList,
            overrideActiveWithInitial = restoreFromLocal
        ).apply {
            onResumeStateChanged = {
                if (resumeSessionId != null && multiScreenFragment === this) {
                    val screens = getResumeScreens()
                    playerMethodChannel?.invokeMethod(
                        "savePlaybackResume",
                        mapOf(
                            "sessionId" to resumeSessionId,
                            "screenStates" to screens.map { it?.first },
                            "sourceIndexes" to screens.map { it?.second ?: 0 },
                            "activeIndex" to getActiveScreenIndex()
                        )
                    )
                }
            }
            onCloseListener = {
                runOnUiThread {
                    hideMultiScreenFragment()
                }
            }
            onExitToNormalPlayer = { channelIndex, sourceIndex ->
                runOnUiThread {
                    saveMultiScreenState()

                    playerMethodChannel?.invokeMethod("onMultiScreenClosed", null)

                    isFromMultiScreen = true

                    val allUrls = TvPlayerSessionStore.urls
                    val allNames = TvPlayerSessionStore.names
                    if (channelIndex in allUrls.indices) {
                        val channelSources = TvPlayerSessionStore.getSourcesForChannel(channelIndex)
                        val url = if (channelSources.isNotEmpty()) {
                            channelSources[sourceIndex.coerceIn(0, channelSources.size - 1)]
                        } else {
                            allUrls[channelIndex]
                        }
                        val name = allNames.getOrElse(channelIndex) { "" }

                        hideMultiScreenFragment(notifyFlutter = false)

                        // All preferences (bufferStrength, OSD toggles, UA, decodingMode, volumeBoostDb, epgIds, isSeekable)
                        // are automatically preserved in TvPlayerSessionStore!
                        showPlayerFragment(
                            url = url,
                            name = name,
                            index = channelIndex,
                            isDlnaMode = false,
                            initialSourceIndex = sourceIndex
                        )
                    } else {
                        hideMultiScreenFragment(notifyFlutter = false)
                    }
                }
            }
        }

        supportFragmentManager.beginTransaction()
            .replace(playerContainer!!.id, multiScreenFragment!!)
            .commitAllowingStateLoss()
    }

    private fun saveMultiScreenState() {
        multiScreenFragment?.let { fragment ->
            for (i in 0..3) {
                val state = fragment.getScreenState(i)
                savedMultiScreenStates[i] = ScreenState(
                    channelIndex = state?.channelIndex ?: -1,
                    channelName = state?.channelName ?: "",
                    channelUrl = state?.channelUrl ?: "",
                    currentSourceIndex = state?.currentSourceIndex ?: 0
                )
            }
            savedActiveScreenIndex = fragment.getActiveScreenIndex()
            savedFocusedScreenIndex = fragment.getFocusedScreenIndex()
            Log.d(TAG, "Saved multi-screen state: active=$savedActiveScreenIndex, focused=$savedFocusedScreenIndex")
        }
    }

    private fun hideMultiScreenFragment(notifyFlutter: Boolean = true) {
        val fragmentToHide = multiScreenFragment ?: return
        Log.d(TAG, "hideMultiScreenFragment: notifyFlutter=$notifyFlutter")

        backPressedCallback.isEnabled = false

        supportFragmentManager.beginTransaction()
            .remove(fragmentToHide)
            .commitAllowingStateLoss()
        multiScreenFragment = null
        if (playerFragment == null) {
            playerContainer?.visibility = View.GONE
            exitImmersiveFullscreen()
        }

        if (notifyFlutter) {
            playerMethodChannel?.invokeMethod("onMultiScreenClosed", null)
        }
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent?): Boolean {
        if (multiScreenFragment != null && playerContainer?.visibility == View.VISIBLE) {
            if (keyCode == KeyEvent.KEYCODE_BACK || keyCode == KeyEvent.KEYCODE_ESCAPE) {
                multiScreenFragment?.handleBackKey()
                return true
            }
            if (event != null) {
                val handled = multiScreenFragment?.view?.dispatchKeyEvent(event) ?: false
                if (handled) return true
            }
        }

        if (playerFragment != null && playerContainer?.visibility == View.VISIBLE) {
            if (keyCode == KeyEvent.KEYCODE_BACK || keyCode == KeyEvent.KEYCODE_ESCAPE) {
                playerFragment?.handleBackKey()
                return true
            }
            if (keyCode == KeyEvent.KEYCODE_MENU) {
                playerFragment?.toggleQuickMenu()
                return true
            }
        }

        return super.onKeyDown(keyCode, event)
    }

    override fun onKeyUp(keyCode: Int, event: KeyEvent?): Boolean {
        if (multiScreenFragment != null && playerContainer?.visibility == View.VISIBLE && event != null) {
            if (keyCode != KeyEvent.KEYCODE_BACK && keyCode != KeyEvent.KEYCODE_ESCAPE) {
                val handled = multiScreenFragment?.view?.dispatchKeyEvent(event) ?: false
                if (handled) return true
            }
        }
        return super.onKeyUp(keyCode, event)
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        if (multiScreenFragment != null && playerContainer?.visibility == View.VISIBLE) {
            multiScreenFragment?.handleBackKey()
            return
        }

        if (playerFragment != null && playerContainer?.visibility == View.VISIBLE) {
            playerFragment?.handleBackKey()
            return
        }

        super.onBackPressed()
    }

    private fun isAndroidTV(): Boolean {
        val uiModeManager = getSystemService(UI_MODE_SERVICE) as android.app.UiModeManager
        return uiModeManager.currentModeType == Configuration.UI_MODE_TYPE_TELEVISION
    }

    private fun getDeviceType(): String {
        return when {
            isAndroidTV() -> "tv"
            isTablet() -> "tablet"
            else -> "phone"
        }
    }

    private fun isTablet(): Boolean {
        val screenLayout = resources.configuration.screenLayout
        val screenSize = screenLayout and Configuration.SCREENLAYOUT_SIZE_MASK
        return screenSize >= Configuration.SCREENLAYOUT_SIZE_LARGE
    }

    fun getEpgInfo(channelName: String, callback: (Map<String, Any?>?) -> Unit) {
        requestEpgInfo(channelName, "", callback)
    }

    fun toggleFavorite(channelIndex: Int, callback: (Boolean?) -> Unit) {
        if (playerMethodChannel == null) {
            callback(null)
            return
        }
        runOnUiThread {
            playerMethodChannel?.invokeMethod(
                "toggleFavorite",
                mapOf("channelIndex" to channelIndex),
                object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        callback(result as? Boolean)
                    }

                    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                        Log.e(TAG, "toggleFavorite error: $errorCode - $errorMessage")
                        callback(null)
                    }

                    override fun notImplemented() {
                        callback(null)
                    }
                }
            )
        }
    }

    fun isFavorite(channelIndex: Int, callback: (Boolean) -> Unit) {
        runOnUiThread {
            playerMethodChannel?.invokeMethod(
                "isFavorite",
                mapOf("channelIndex" to channelIndex),
                object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        callback(result as? Boolean ?: false)
                    }

                    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                        Log.e(TAG, "isFavorite error: $errorCode - $errorMessage")
                        callback(false)
                    }

                    override fun notImplemented() {
                        callback(false)
                    }
                }
            )
        }
    }

    fun addWatchHistory(channelIndex: Int) {
        runOnUiThread {
            playerMethodChannel?.invokeMethod(
                "addWatchHistory",
                mapOf("channelIndex" to channelIndex),
                object : MethodChannel.Result {
                    override fun success(result: Any?) {}
                    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                        Log.e(TAG, "addWatchHistory error: $errorCode - $errorMessage")
                    }

                    override fun notImplemented() {}
                }
            )
        }
    }

    private fun installApk(filePath: String) {
        Log.d(TAG, "Installing APK: $filePath")
        val file = File(filePath)
        if (!file.exists()) {
            throw Exception("APK file not found: $filePath")
        }

        val intent = Intent(Intent.ACTION_VIEW)
        intent.flags = Intent.FLAG_ACTIVITY_NEW_TASK

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            val uri = FileProvider.getUriForFile(
                this,
                "${packageName}.fileprovider",
                file
            )
            intent.setDataAndType(uri, "application/vnd.android.package-archive")
            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        } else {
            intent.setDataAndType(Uri.fromFile(file), "application/vnd.android.package-archive")
        }

        startActivity(intent)
    }

    private fun setMulticastLock(enable: Boolean): Boolean {
        return try {
            if (enable) {
                if (multicastLock == null) {
                    val wifiManager = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                    multicastLock = wifiManager?.createMulticastLock("LotusIPTV_DLNA")?.apply {
                        setReferenceCounted(false)
                    }
                }
                if (multicastLock?.isHeld == false) {
                    multicastLock?.acquire()
                    Log.d(TAG, "DLNA MulticastLock acquired")
                }
                multicastLock?.isHeld == true
            } else {
                if (multicastLock?.isHeld == true) {
                    multicastLock?.release()
                    Log.d(TAG, "DLNA MulticastLock released")
                }
                true
            }
        } catch (e: Exception) {
            Log.w(TAG, "setMulticastLock($enable) failed: ${e.message}")
            false
        }
    }

    private fun setMobileVolumeNormalization(enabled: Boolean): Boolean {
        if (isAndroidTV()) return true
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return false
        return try {
            if (!enabled) {
                mobileDynamicsProcessing?.enabled = false
                mobileDynamicsProcessing?.release()
                mobileDynamicsProcessing = null
                true
            } else {
                if (mobileDynamicsProcessing == null) {
                    val mbc = DynamicsProcessing.Mbc(
                        /* inUse = */ true,
                        /* enabled = */ true,
                        /* bandCount = */ 1
                    ).apply {
                        setBand(
                            0,
                            DynamicsProcessing.MbcBand(
                                /* enabled = */ true,
                                /* cutoffFrequency = */ 20_000f,
                                /* attackTime = */ 35f,
                                /* releaseTime = */ 400f,
                                /* ratio = */ 3.0f,
                                /* threshold = */ -22f,
                                /* kneeWidth = */ 6f,
                                /* noiseGateThreshold = */ -50f,
                                /* expanderRatio = */ 1.0f,
                                /* preGain = */ 4f,
                                /* postGain = */ 2f
                            )
                        )
                    }
                    val limiter = DynamicsProcessing.Limiter(
                        /* inUse = */ true,
                        /* enabled = */ true,
                        /* linkGroup = */ 0,
                        /* attackTime = */ 2f,
                        /* releaseTime = */ 80f,
                        /* ratio = */ 10f,
                        /* threshold = */ -1.5f,
                        /* postGain = */ 0f
                    )
                    val config = DynamicsProcessing.Config.Builder(
                        DynamicsProcessing.VARIANT_FAVOR_FREQUENCY_RESOLUTION,
                        /* channelCount = */ 2,
                        /* preEqInUse = */ false,
                        /* preEqBandCount = */ 0,
                        /* mbcInUse = */ true,
                        /* mbcBandCount = */ 1,
                        /* postEqInUse = */ false,
                        /* postEqBandCount = */ 0,
                        /* limiterInUse = */ true
                    )
                        .setMbcAllChannelsTo(mbc)
                        .setLimiterAllChannelsTo(limiter)
                        .build()
                    mobileDynamicsProcessing = DynamicsProcessing(0, 0, config)
                }
                mobileDynamicsProcessing?.enabled = true
                true
            }
        } catch (e: Exception) {
            Log.w(TAG, "setMobileVolumeNormalization($enabled) unavailable: ${e.message}")
            try {
                mobileDynamicsProcessing?.release()
            } catch (_: Exception) {}
            mobileDynamicsProcessing = null
            false
        }
    }

    override fun onDestroy() {
        setMobileVolumeNormalization(false)
        setMulticastLock(false)
        super.onDestroy()
    }
}
