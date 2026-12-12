package com.flutteriptv.flutter_iptv

import androidx.media3.ui.AspectRatioFrameLayout
import java.util.Collections

/**
 * In-memory store for TV native player session catalog and user settings.
 * Avoids putting large channel lists into Fragment argument Bundles
 * (preventing Android TransactionTooLargeException) and keeps user preferences
 * consistent when switching between single-screen and multi-screen modes.
 */
object TvPlayerSessionStore {
    @Volatile var urls: List<String> = emptyList()
    @Volatile var names: List<String> = emptyList()
    @Volatile var groups: List<String> = emptyList()
    @Volatile var sources: List<List<String>> = emptyList()
    @Volatile var logos: List<String> = emptyList()
    @Volatile var fallbackLogos: List<String> = emptyList()
    @Volatile var epgIds: List<String> = emptyList()
    @Volatile var isSeekable: List<Boolean> = emptyList()
    val favoriteIndexes: MutableSet<Int> = Collections.synchronizedSet(LinkedHashSet())

    @Volatile var bufferStrength: String = "fast"
    @Volatile var showFps: Boolean = true
    @Volatile var showClock: Boolean = true
    @Volatile var showNetworkSpeed: Boolean = true
    @Volatile var showVideoInfo: Boolean = true
    @Volatile var progressBarMode: String = "auto"
    @Volatile var seekStepSeconds: Int = 10
    @Volatile var showChannelName: Boolean = false
    @Volatile var userAgent: String = "Wget/1.21.3"
    @Volatile var showUserAgent: Boolean = false
    @Volatile var volumeBoostDb: Int = 0
    @Volatile var volumeNormalization: Boolean = false
    @Volatile var decodingMode: String = "auto"
    @Volatile var allowSoftwareFallback: Boolean = true
    @Volatile var defaultScreenPosition: Int = 1
    @Volatile var aspectResizeMode: Int = AspectRatioFrameLayout.RESIZE_MODE_FIT

    fun updateCatalog(
        urls: List<String>?,
        names: List<String>?,
        groups: List<String>?,
        sources: List<List<String>>?,
        logos: List<String>?,
        epgIds: List<String>? = null,
        isSeekable: List<Boolean>? = null,
        fallbackLogos: List<String>? = null
    ) {
        if (urls != null) this.urls = ArrayList(urls)
        if (names != null) this.names = ArrayList(names)
        if (groups != null) this.groups = ArrayList(groups)
        if (sources != null) this.sources = sources.map { ArrayList(it) }
        if (logos != null) this.logos = ArrayList(logos)
        if (fallbackLogos != null) this.fallbackLogos = ArrayList(fallbackLogos)
        if (epgIds != null) this.epgIds = ArrayList(epgIds)
        if (isSeekable != null) this.isSeekable = ArrayList(isSeekable)
    }

    fun updateFavorites(indices: List<Int>?) {
        synchronized(favoriteIndexes) {
            favoriteIndexes.clear()
            if (indices != null) {
                favoriteIndexes.addAll(indices)
            }
        }
    }

    fun setFavorite(index: Int, isFavorite: Boolean) {
        synchronized(favoriteIndexes) {
            if (isFavorite) {
                favoriteIndexes.add(index)
            } else {
                favoriteIndexes.remove(index)
            }
        }
    }

    fun getFavoriteSnapshot(): List<Int> {
        synchronized(favoriteIndexes) {
            return favoriteIndexes.toList().sorted()
        }
    }

    fun getSourcesForChannel(index: Int): List<String> {
        val allSources = sources
        if (index in allSources.indices && allSources[index].isNotEmpty()) {
            return allSources[index]
        }
        val allUrls = urls
        if (index in allUrls.indices) {
            return listOf(allUrls[index])
        }
        return emptyList()
    }
}
