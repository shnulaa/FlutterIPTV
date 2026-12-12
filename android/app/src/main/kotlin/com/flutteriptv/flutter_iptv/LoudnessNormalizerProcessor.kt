package com.flutteriptv.flutter_iptv

import androidx.media3.common.C
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.BaseAudioProcessor
import java.nio.ByteBuffer
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.sqrt

/**
 * Lightweight real-time loudness normalizer (AGC + soft limiter) for ExoPlayer's
 * PCM audio pipeline on Android TV (supports both 16-bit PCM and 32-bit float PCM,
 * covering hardware MediaCodec and Jellyfin FFmpeg decoders).
 *
 * - Fast attack (~0.35s) when content gets louder, slow release (~3s) when quieter,
 *   so channel switches/ad breaks settle quickly without audible "pumping".
 * - Coupled multi-channel gain (preserves stereo/surround imaging), clamped to -9 dB..+12 dB.
 * - Noise gate: never boosts near-silence (avoids hiss amplification).
 * - Soft-knee limiter prevents clipping after boosting.
 * - Zero per-buffer allocations (reuses BaseAudioProcessor's direct output buffer).
 *
 * When [enabled] is false, PCM passes through untouched (gain 1.0), so the
 * switch can be flipped at runtime without reconfiguring the audio sink.
 */
class LoudnessNormalizerProcessor(initialEnabled: Boolean) : BaseAudioProcessor() {

    @Volatile
    var enabled: Boolean = initialEnabled

    private var sampleRate = 48_000
    private var channelCount = 2
    private var encoding = C.ENCODING_PCM_16BIT

    // Smoothed mean-square loudness envelope (normalized to [0, 1] full scale).
    private var envelopeMs = TARGET_MS
    private var currentGain = 1.0
    private var fastAdaptRemainingFrames = 0L

    override fun onConfigure(inputAudioFormat: AudioProcessor.AudioFormat): AudioProcessor.AudioFormat {
        val supported = inputAudioFormat.encoding == C.ENCODING_PCM_16BIT ||
            inputAudioFormat.encoding == C.ENCODING_PCM_FLOAT
        if (!supported || inputAudioFormat.channelCount <= 0) {
            // Unsupported encoding (e.g. passthrough bitstream): bypass cleanly.
            return AudioProcessor.AudioFormat.NOT_SET
        }
        sampleRate = inputAudioFormat.sampleRate.coerceAtLeast(8_000)
        channelCount = inputAudioFormat.channelCount
        encoding = inputAudioFormat.encoding
        return inputAudioFormat
    }

    override fun queueInput(inputBuffer: ByteBuffer) {
        val start = inputBuffer.position()
        val end = inputBuffer.limit()
        val size = end - start
        if (size <= 0) return

        val output = replaceOutputBuffer(size)

        if (!enabled) {
            output.put(inputBuffer)
            output.flip()
            currentGain = 1.0
            return
        }

        val bytesPerSample = if (encoding == C.ENCODING_PCM_FLOAT) 4 else 2
        val bytesPerFrame = bytesPerSample * channelCount
        val frameCount = size / bytesPerFrame
        if (frameCount <= 0) {
            output.put(inputBuffer)
            output.flip()
            return
        }

        val sampleEnd = start + frameCount * bytesPerFrame

        // 1) Measure block mean-square (coupled across channels).
        var sumSquares = 0.0
        var i = start
        if (encoding == C.ENCODING_PCM_FLOAT) {
            while (i < sampleEnd) {
                val s = inputBuffer.getFloat(i).toDouble()
                sumSquares += s * s
                i += 4
            }
        } else {
            while (i < sampleEnd) {
                val s = inputBuffer.getShort(i) / 32768.0
                sumSquares += s * s
                i += 2
            }
        }
        val blockMs = sumSquares / (frameCount * channelCount)

        // 2) Update envelope with attack/release time constants.
        val blockSeconds = frameCount.toDouble() / sampleRate
        val fastAdapt = fastAdaptRemainingFrames > 0
        val tau = when {
            blockMs > envelopeMs -> if (fastAdapt) ATTACK_FAST_SEC else ATTACK_SEC
            else -> if (fastAdapt) RELEASE_FAST_SEC else RELEASE_SEC
        }
        if (blockMs > GATE_MS || blockMs > envelopeMs) {
            val alpha = 1.0 - exp(-blockSeconds / tau)
            envelopeMs += (blockMs - envelopeMs) * alpha
        }
        if (fastAdapt) fastAdaptRemainingFrames -= frameCount

        // 3) Compute target gain (never boost near-silence).
        val envRms = sqrt(envelopeMs.coerceAtLeast(1e-12))
        var targetGain = (TARGET_RMS / envRms).coerceIn(MIN_GAIN, MAX_GAIN)
        if (envelopeMs < GATE_MS) targetGain = targetGain.coerceAtMost(1.0)

        // 4) Apply gain with per-frame linear interpolation + soft-knee limiter.
        val startGain = currentGain
        val gainStep = (targetGain - startGain) / frameCount
        var gain = startGain
        i = start
        var frame = 0
        if (encoding == C.ENCODING_PCM_FLOAT) {
            while (frame < frameCount) {
                gain += gainStep
                var ch = 0
                while (ch < channelCount) {
                    val y = inputBuffer.getFloat(i).toDouble() * gain
                    output.putFloat(softLimitNormalized(y).toFloat())
                    i += 4
                    ch++
                }
                frame++
            }
        } else {
            while (frame < frameCount) {
                gain += gainStep
                var ch = 0
                while (ch < channelCount) {
                    val y = (inputBuffer.getShort(i) / 32768.0) * gain
                    val limited = (softLimitNormalized(y) * 32767.0).toInt().coerceIn(-32768, 32767)
                    output.putShort(limited.toShort())
                    i += 2
                    ch++
                }
                frame++
            }
        }
        currentGain = targetGain

        // Copy any trailing partial-frame bytes untouched.
        while (i < end) {
            output.put(inputBuffer.get(i))
            i++
        }

        inputBuffer.position(end)
        output.flip()
    }

    override fun onFlush() {
        // Stream discontinuity (seek / channel switch): adapt quickly for ~1.5s.
        fastAdaptRemainingFrames = (sampleRate * FAST_ADAPT_SEC).toLong()
    }

    override fun onReset() {
        envelopeMs = TARGET_MS
        currentGain = 1.0
        fastAdaptRemainingFrames = 0L
    }

    private fun softLimitNormalized(sample: Double): Double {
        val magnitude = abs(sample)
        if (magnitude <= KNEE_NORM) {
            return sample
        }
        val over = magnitude - KNEE_NORM
        val range = CEILING_NORM - KNEE_NORM
        val limited = KNEE_NORM + range * (over / (over + range))
        return if (sample < 0) -limited else limited
    }

    companion object {
        private const val CEILING_NORM = 0.99
        private const val KNEE_NORM = 0.80

        // Target ~-16 dBFS RMS (comfortable broadcast loudness).
        private const val TARGET_RMS = 0.158
        private const val TARGET_MS = TARGET_RMS * TARGET_RMS

        // Below ~-50 dBFS RMS: treat as silence, do not boost.
        private const val GATE_MS = 0.00316 * 0.00316

        private const val MIN_GAIN = 0.355 // -9 dB
        private const val MAX_GAIN = 3.98 // +12 dB

        private const val ATTACK_SEC = 0.35
        private const val RELEASE_SEC = 3.0
        private const val ATTACK_FAST_SEC = 0.15
        private const val RELEASE_FAST_SEC = 0.6
        private const val FAST_ADAPT_SEC = 1.5
    }
}
