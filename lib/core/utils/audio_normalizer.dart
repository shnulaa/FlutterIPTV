import 'package:media_kit/media_kit.dart';

import '../services/service_locator.dart';

/// Real-time loudness normalization helper for `media_kit` (`libmpv`) platforms
/// (Windows, Linux, macOS, and Android Mobile).
///
/// Uses FFmpeg's `dynaudnorm` audio filter via libmpv's `af` property so
/// channels with wide loudness differences (e.g. -12 dB vs -21 dB) play at a
/// consistent comfortable level without clipping or noticeable CPU overhead.
class AudioNormalizer {
  const AudioNormalizer._();

  /// Tuned `libmpv` audio filter graph:
  /// - `f=200`: 200ms analysis frame
  /// - `g=15`: 15-frame (~3s) Gaussian smoothing window (avoids pumping)
  /// - `p=0.92`: peak ceiling ~-0.7 dBFS (prevents digital clipping)
  /// - `m=6.0`: max gain capped at ~+15.5 dB
  /// - `r=0.25`: target RMS ~-12..-16 dBFS broadcast comfort zone
  /// - `n=1`: coupled channel gain (preserves stereo imaging)
  /// - `c=1`: DC bias correction
  /// - `b=1`: alternative boundary mode for smooth stream startup
  /// - `s=8.0`: gentle soft compression on transient peaks
  static const String mpvAudioFilter =
      'lavfi=[dynaudnorm=f=200:g=15:p=0.92:m=6.0:r=0.25:n=1:c=1:b=1:s=8.0]';

  /// Returns the mpv `af` property value for the given [enabled] state.
  static String mpvFilterValue(bool enabled) => enabled ? mpvAudioFilter : '';

  /// Applies or clears the normalization audio filter on a `media_kit` [Player].
  /// Safe to call at runtime (hot-toggle without restarting playback) and a
  /// no-op for fake/non-native test players.
  static Future<void> applyToPlayer(Player? player, bool enabled) async {
    final platform = player?.platform;
    if (platform is! NativePlayer) return;
    try {
      await platform.setProperty('af', mpvFilterValue(enabled));
    } catch (error) {
      ServiceLocator.log.w(
        'AudioNormalizer: Failed to set mpv af (enabled=$enabled): $error',
        tag: 'AudioNormalizer',
      );
    }
  }
}
