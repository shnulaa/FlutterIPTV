package com.flutteriptv.flutter_iptv

/**
 * Reserve decoder slots before preparing a tile. The four ExoPlayer threads
 * can query codecs concurrently and repeatedly, including during track selection.
 * A query must never allocate a slot or steal one from an already playing tile.
 */
internal class MultiScreenDecoderPool(private val size: Int) {
    private val slots = IntArray(size) { -1 }
    private val softwareRetry = BooleanArray(size)
    private val ultraHd = BooleanArray(size)

    @Synchronized
    fun hasMultipleStreams(): Boolean = slots.count { it >= 0 } > 1

    @Synchronized
    fun begin(index: Int) {
        release(index)
        slots[index] = (0 until size).first { it !in slots }
    }

    @Synchronized
    fun release(index: Int) {
        slots[index] = -1
        softwareRetry[index] = false
        ultraHd[index] = false
    }

    @Synchronized
    fun setVideoSize(index: Int, width: Int, height: Int) {
        ultraHd[index] = width > 1920 || height > 1080
    }

    @Synchronized
    fun preferSoftware(index: Int, maxInstances: Int): Boolean {
        if (softwareRetry[index]) return true
        val slot = slots[index]
        if (slot < 0 || maxInstances <= 0) return false
        // On two-instance TV decoders, a 4K stream can occupy both HD slots.
        val reserved = if (maxInstances == 2 && slots.indices.any {
                slots[it] == 0 && ultraHd[it] && !softwareRetry[it]
            }) 1 else 0
        return slot >= maxInstances - reserved
    }

    @Synchronized
    fun retryInSoftware(index: Int): Boolean {
        if (slots[index] < 0 || softwareRetry[index]) return false
        softwareRetry[index] = true
        return true
    }
}
