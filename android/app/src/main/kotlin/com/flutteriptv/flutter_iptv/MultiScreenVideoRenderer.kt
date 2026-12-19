package com.flutteriptv.flutter_iptv

import androidx.media3.common.C
import androidx.media3.exoplayer.video.MediaCodecVideoRenderer

/** Skip stale software-decoder input at a complete keyframe, without flushing the codec. */
internal class MultiScreenVideoRenderer(
    builder: Builder,
    private val pool: MultiScreenDecoderPool
) : MediaCodecVideoRenderer(builder) {
    override fun shouldForceRenderOutputBuffer(earlyUs: Long, elapsedSinceLastRenderUs: Long): Boolean {
        // Avoid the default 100 ms gaps between late preview frames. For
        // larger delays let Media3 resynchronize at the next keyframe.
        if (earlyUs >= -1_000_000L && codecInfo?.softwareOnly == true && pool.hasMultipleStreams()) {
            return earlyUs < -30_000L && elapsedSinceLastRenderUs > 40_000L
        }
        return super.shouldForceRenderOutputBuffer(earlyUs, elapsedSinceLastRenderUs)
    }

    override fun render(positionUs: Long, elapsedRealtimeUs: Long) {
        if (codecInfo?.softwareOnly == true && pool.hasMultipleStreams() &&
            readingPositionUs != C.TIME_END_OF_SOURCE && readingPositionUs < positionUs
        ) {
            // skipSource only advances to a buffered sync sample. The codec
            // can still present its queued frames while the next GOP starts.
            decoderCounters.skippedInputBufferCount += skipSource(positionUs + 300_000L)
        }
        super.render(positionUs, elapsedRealtimeUs)
    }
}
