import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import '../platform/platform_detector.dart';
import '../services/service_locator.dart';

/// Closed-loop real-time loudness gain tracker for Windows WASAPI peak metering.
///
/// Recovers the raw (pre-volume) source peak by dividing the measured process
/// peak by the linear scale currently applied to `libmpv`, smooths it with
/// asymmetric attack/release time constants, ignores near-silence so background
/// noise is never amplified, and outputs a smooth normalization multiplier.
class LoudnessGainTracker {
  /// Target peak envelope (~0.38 corresponds to comfortable broadcast loudness
  /// around -16..-18 dBFS RMS, cleanly balancing hot -12 dB and quiet -21 dB feeds).
  static const double targetPeak = 0.38;

  /// Below this raw peak (~-36 dBFS), hold gain instead of boosting silence/hiss.
  static const double silenceThreshold = 0.015;

  /// Normalization multiplier bounds: -8 dB .. +8.3 dB.
  static const double minGain = 0.40;
  static const double maxGain = 2.60;

  static const double _attackSec = 0.45;
  static const double _releaseSec = 3.2;
  static const double _attackFastSec = 0.20;
  static const double _releaseFastSec = 0.80;
  static const double _fastAdaptWindowSec = 2.0;

  double _envelope = targetPeak;
  double _currentGain = 1.0;
  double _fastAdaptRemainingSec = 0.0;

  double get currentGain => _currentGain;
  double get envelope => _envelope;

  void reset({bool fastAdapt = true}) {
    _envelope = targetPeak;
    _currentGain = 1.0;
    _fastAdaptRemainingSec = fastAdapt ? _fastAdaptWindowSec : 0.0;
  }

  /// Feeds a newly measured process output peak (`[0.0, 1.0]`, or `< 0` if
  /// unavailable) along with the linear volume scale currently applied to mpv
  /// (`mpvVolume / 100.0`), and returns the updated smooth gain multiplier.
  double update({
    required double measuredPeak,
    required double appliedLinearScale,
    required double dtSeconds,
  }) {
    if (measuredPeak < 0.0 || appliedLinearScale <= 0.02 || dtSeconds <= 0.0) {
      return _currentGain;
    }

    final rawPeak = (measuredPeak / appliedLinearScale).clamp(0.0, 2.0);
    if (rawPeak < silenceThreshold) {
      return _currentGain;
    }

    final fast = _fastAdaptRemainingSec > 0.0;
    final tau = rawPeak > _envelope
        ? (fast ? _attackFastSec : _attackSec)
        : (fast ? _releaseFastSec : _releaseSec);
    final alpha = 1.0 - math.exp(-dtSeconds / tau);
    _envelope += (rawPeak - _envelope) * alpha;
    if (fast) {
      _fastAdaptRemainingSec = math.max(0.0, _fastAdaptRemainingSec - dtSeconds);
    }

    var desiredGain =
        (targetPeak / _envelope.clamp(silenceThreshold, 2.0)).clamp(
      minGain,
      maxGain,
    );

    // Clipping guard: if WASAPI output is approaching 0 dBFS, pull down fast.
    if (measuredPeak >= 0.94) {
      desiredGain = math.max(minGain, math.min(desiredGain, _currentGain * 0.90));
    }

    final gainTau = desiredGain < _currentGain ? 0.18 : 0.40;
    final gainAlpha = 1.0 - math.exp(-dtSeconds / gainTau);
    _currentGain =
        (_currentGain + (desiredGain - _currentGain) * gainAlpha).clamp(
      minGain,
      maxGain,
    );
    return _currentGain;
  }
}

/// Periodic Windows WASAPI loudness controller for a `media_kit` player owner.
class WindowsLoudnessController {
  WindowsLoudnessController({
    required this.isActive,
    required this.getAppliedLinearScale,
    required this.onGainChanged,
    Future<double> Function()? readPeak,
    this.pollInterval = const Duration(milliseconds: 60),
  }) : _readPeak = readPeak ?? AudioNormalizer.readWindowsProcessAudioPeak;

  final bool Function() isActive;
  final double Function() getAppliedLinearScale;
  final void Function(double gain) onGainChanged;
  final Future<double> Function() _readPeak;
  final Duration pollInterval;

  final LoudnessGainTracker tracker = LoudnessGainTracker();
  Timer? _timer;
  bool _enabled = false;
  bool _polling = false;
  bool _disposed = false;
  double _lastReportedGain = 1.0;

  bool get enabled => _enabled;
  double get currentGain => _enabled ? tracker.currentGain : 1.0;

  void setEnabled(bool enabled) {
    if (_disposed) return;
    _enabled = enabled;
    if (!enabled) {
      _stopTimer();
      tracker.reset(fastAdapt: false);
      if ((_lastReportedGain - 1.0).abs() > 0.001) {
        _lastReportedGain = 1.0;
        onGainChanged(1.0);
      }
      return;
    }

    tracker.reset(fastAdapt: true);
    _lastReportedGain = 1.0;
    syncPlaybackActive();
  }

  /// Starts or stops the polling timer based on whether normalization is
  /// enabled AND playback is currently active (zero polling while idle/paused).
  void syncPlaybackActive() {
    if (_disposed) return;
    if (_enabled && isActive()) {
      _startPollingIfSupported();
    } else {
      _stopTimer();
    }
  }

  /// Resets gain & enables fast channel-switch adaptation.
  void onStreamChanged() {
    if (_disposed) return;
    tracker.reset(fastAdapt: true);
    if ((_lastReportedGain - 1.0).abs() > 0.001) {
      _lastReportedGain = 1.0;
      onGainChanged(1.0);
    }
    syncPlaybackActive();
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  void _startPollingIfSupported() {
    if (_timer != null) return;
    final hasCustomReader =
        !identical(_readPeak, AudioNormalizer.readWindowsProcessAudioPeak);
    if (!hasCustomReader && (kIsWeb || !Platform.isWindows)) return;
    _timer = Timer.periodic(pollInterval, (_) => unawaited(_pollOnce()));
  }

  @visibleForTesting
  Future<void> pollOnceForTesting() => _pollOnce();

  Future<void> _pollOnce() async {
    if (_disposed || !_enabled || _polling) return;
    if (!isActive()) return;
    final appliedScale = getAppliedLinearScale();
    if (appliedScale <= 0.02) return;

    _polling = true;
    try {
      final peak = await _readPeak();
      if (_disposed || !_enabled || !isActive()) return;
      final nextGain = tracker.update(
        measuredPeak: peak,
        appliedLinearScale: appliedScale,
        dtSeconds: pollInterval.inMilliseconds / 1000.0,
      );
      if ((nextGain - _lastReportedGain).abs() >= 0.015) {
        _lastReportedGain = nextGain;
        onGainChanged(nextGain);
      }
    } catch (_) {
      // Never interrupt playback if the OS audio meter is temporarily unavailable.
    } finally {
      _polling = false;
    }
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
  }
}

/// Platform coordinator for loudness normalization on `media_kit` platforms.
///
/// Note: `media_kit`'s prebuilt `libmpv` binaries for Windows and Android are
/// compiled without FFmpeg `libavfilter` audio filters (`dynaudnorm` is absent
/// and setting `af=lavfi=[dynaudnorm=...]` triggers "Audio filter initialized
/// failed!"). Therefore:
/// - **Windows**: uses WASAPI per-process `IAudioMeterInformation` closed-loop
///   AGC via [WindowsLoudnessController] + `libmpv` `volume-max=300`.
/// - **Android Mobile**: uses Android's native `DynamicsProcessing` audio effect
///   (API 28+) via `MainActivity`.
/// - **Android TV**: uses ExoPlayer's `LoudnessNormalizerProcessor` directly in
///   the native PCM audio pipeline.
class AudioNormalizer {
  const AudioNormalizer._();

  static const MethodChannel _windowChannel =
      MethodChannel('com.flutteriptv/window');
  static const MethodChannel _nativePlayerChannel =
      MethodChannel('com.flutteriptv/native_player');

  /// Maximum mpv volume percentage (`volume-max`) so positive boost and
  /// loudness normalization lift have clean headroom above mpv's 130% default.
  static const int mpvVolumeMax = 300;

  /// Raises `volume-max` on a `media_kit` [Player] without touching `af`.
  static Future<void> configurePlayerHeadroom(Player? player) async {
    final platform = player?.platform;
    if (platform is! NativePlayer) return;
    try {
      await platform.setProperty('volume-max', '$mpvVolumeMax');
    } catch (error) {
      ServiceLocator.log.w(
        'AudioNormalizer: Failed to set volume-max: $error',
        tag: 'AudioNormalizer',
      );
    }
  }

  /// Reads the active process audio peak `[0.0, 1.0]` from Windows WASAPI.
  /// Returns `-1.0` when unavailable or on non-Windows platforms.
  static Future<double> readWindowsProcessAudioPeak() async {
    if (kIsWeb || !Platform.isWindows) return -1.0;
    try {
      final value =
          await _windowChannel.invokeMethod<double>('getProcessAudioPeak');
      return value ?? -1.0;
    } catch (_) {
      return -1.0;
    }
  }

  /// Toggles native Android `DynamicsProcessing` loudness normalization for
  /// Android phone/tablet (`media_kit`). No-op on Android TV and non-Android.
  static Future<void> setAndroidMobileNormalization(bool enabled) async {
    if (kIsWeb || !Platform.isAndroid || PlatformDetector.isTV) return;
    try {
      await _nativePlayerChannel.invokeMethod<bool>(
        'setMobileVolumeNormalization',
        {'enabled': enabled},
      );
    } catch (error) {
      ServiceLocator.log.w(
        'AudioNormalizer: Android mobile normalization error: $error',
        tag: 'AudioNormalizer',
      );
    }
  }
}
