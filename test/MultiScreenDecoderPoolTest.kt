package com.flutteriptv.flutter_iptv

// JVM regression tests. Compile with MultiScreenDecoderPool.kt and run main.
fun main() {
    val pool = MultiScreenDecoderPool(4)
    val order = listOf(3, 0, 2, 1)
    order.forEach(pool::begin)
    fun choices(limit: Int) = order.map { pool.preferSoftware(it, limit) }
    check(choices(2) == listOf(false, false, true, true))
    check(choices(1) == listOf(false, true, true, true))
    check(choices(4).none { it })
    check(choices(-1).none { it })

    // Repeated MediaCodecSelector calls must not consume extra slots.
    repeat(20) { check(choices(2) == listOf(false, false, true, true)) }
    pool.setVideoSize(3, 3840, 2160)
    check(choices(2) == listOf(false, true, true, true))
    pool.setVideoSize(3, 1920, 1080)
    check(choices(2) == listOf(false, false, true, true))

    // Retrying one tile cannot change the decoder used by another.
    check(pool.retryInSoftware(0))
    check(!pool.retryInSoftware(0))
    check(choices(4) == listOf(false, true, false, false))
    pool.release(0)
    check(!pool.retryInSoftware(0))
    pool.begin(2)
    check(!pool.preferSoftware(2, 2))
    pool.begin(0)
    check(pool.preferSoftware(0, 2))
    check(!pool.preferSoftware(0, 4))
    order.forEach(pool::release)
    check(choices(1).none { it })
    check(!pool.hasMultipleStreams())
    pool.begin(2)
    check(!pool.hasMultipleStreams())
    pool.begin(3)
    check(pool.hasMultipleStreams())
}
