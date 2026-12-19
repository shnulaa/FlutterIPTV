import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'dart:io';
import 'dart:async';
import 'dart:math' as math;

import '../../../core/models/channel.dart';
import '../../../core/platform/platform_detector.dart';
import '../../../core/services/service_locator.dart';
import '../../../core/services/channel_test_service.dart';
import '../../../core/services/log_service.dart';
import '../../../core/utils/audio_normalizer.dart';
import '../../../core/utils/audio_track_selector.dart';
import '../../../core/utils/stream_reachability.dart';
import '../../../core/utils/stream_seekability_detector.dart';
import '../../../core/utils/windows_hwdec.dart';
import '../../settings/providers/settings_provider.dart';

enum PlayerState {
  idle,
  loading,
  playing,
  paused,
  error,
  buffering,
}

/// Unified player provider that uses:
/// - Native Android Activity (via MethodChannel) on Android TV for best 4K performance
/// - media_kit on all other platforms (Windows, Android phone/tablet, etc.)
class PlayerProvider extends ChangeNotifier {
  // media_kit player (for all platforms except Android TV)
  Player? _mediaKitPlayer;
  VideoController? _videoController;
  Object? _playbackPage;

  void attachPlaybackPage(Object page) => _playbackPage = page;

  bool ownsPlaybackPage(Object page) => identical(_playbackPage, page);

  bool detachPlaybackPage(Object page) {
    if (!ownsPlaybackPage(page)) return false;
    _playbackPage = null;
    return true;
  }

  // Common state
  Channel? _currentChannel;
  PlayerState _state = PlayerState.idle;
  String? _error;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  double _volume = 1.0;
  bool _isMuted = false;
  double _playbackSpeed = 1.0;
  bool _isFullscreen = false;
  bool _controlsVisible = true;
  int _volumeBoostDb = 0;
  bool _volumeNormalization = false;
  late final WindowsLoudnessController _windowsLoudness =
      WindowsLoudnessController(
    isActive: () =>
        !_isDisposed && isPlaying && !_isMuted && _mediaKitPlayer != null,
    getAppliedLinearScale: _computeEffectiveLinearScale,
    onGainChanged: (_) => _applyVolume(),
  );

  int _retryCount = 0;
  static const int _maxRetries = 2;
  final Future<String> Function(String) _resolveUrl;
  final Future<StreamReachabilityResult> Function(String) _probeSocketUrl;
  int _playbackRequest = 0;
  int? _streamRequest;
  String? _requestedUrl;
  String? _activeStreamUrl;
  Future<void> _pendingStop = Future<void>.value();
  Timer? _retryTimer;
  Timer? _startupTimer;
  Timer? _fallbackTimer;
  Timer? _stablePlaybackTimer;
  bool _isSoftwareDecoding = false;
  bool _allowSoftwareFallback = true;
  String _bufferStrength = 'fast';
  bool _isDisposed = false;
  String _videoOutput = 'auto';
  String _vo = 'unknown';
  String _configuredVo = 'auto';
  bool _isCatchupPlayback = false;
  final StreamSeekabilityTracker _seekability = StreamSeekabilityTracker();
  List<AudioTrack> _audioTracks = const [];
  AudioTrack _selectedAudioTrack = AudioTrack.auto();
  String? _activeAudioTrackId;
  bool _userSelectedAudioTrack = false;
  bool _audioTrackOverridden = false;
  bool _autoSelectedHealthyAudioTrack = false;
  bool _audioDecodeFallbackAttempted = false;

  // On Android TV, we use native player via Activity, so don't init any Flutter player
  // On Android phone/tablet and other platforms, use media_kit
  bool get _useNativePlayer => Platform.isAndroid && PlatformDetector.isTV;

  // Getters
  Player? get player => _mediaKitPlayer;
  VideoController? get videoController => _videoController;

  Channel? get currentChannel => _currentChannel;
  PlayerState get state => _state;
  String? get error => _error;
  Duration get position => _position;
  Duration get duration => _duration;
  double get volume => _volume;
  bool get isMuted => _isMuted;
  double get playbackSpeed => _playbackSpeed;
  bool get isFullscreen => _isFullscreen;
  bool get controlsVisible => _controlsVisible;
  bool get volumeNormalization => _volumeNormalization;
  List<AudioTrack> get audioTracks => List.unmodifiable(_audioTracks);
  AudioTrack get selectedAudioTrack => _selectedAudioTrack;
  String? get activeAudioTrackId => _activeAudioTrackId;
  bool get isAutoSelectedHealthyAudioTrack => _autoSelectedHealthyAudioTrack;

  AudioTrack? get activeAudioTrack {
    if (_audioTracks.isEmpty) return null;
    final targetId = AudioTrackSelector.isRealTrack(_selectedAudioTrack)
        ? _selectedAudioTrack.id
        : _activeAudioTrackId;
    if (targetId != null && targetId.isNotEmpty) {
      for (final track in _audioTracks) {
        if (track.id == targetId) return track;
      }
    }
    return AudioTrackSelector.defaultActiveTrack(_audioTracks);
  }

  bool get isPlaying => _state == PlayerState.playing;
  bool get isLoading =>
      _state == PlayerState.loading || _state == PlayerState.buffering;
  bool get hasError => _state == PlayerState.error && _error != null;

  /// Create Media object with custom User-Agent header
  Media _createMedia(String url) {
    final userAgent =
        ServiceLocator.settings?.userAgent ?? SettingsProvider.defaultUserAgent;
    ServiceLocator.log.d('PlayerProvider: 创建Media对象 User-Agent: $userAgent');
    return Media(url, httpHeaders: {'User-Agent': userAgent});
  }

  /// Check if current content is seekable (VOD or replay)
  bool get isSeekable => _seekability.isSeekable;

  /// Check if should show progress bar based on settings and content
  bool shouldShowProgressBar(String progressBarMode) =>
      _seekability.shouldShowProgressBar(progressBarMode);

  /// Check if current content is live stream
  bool get isLiveStream => !isSeekable;

  // 清除错误状态（用于显示错误后防止重复显示）
  void clearError() {
    _error = null;
    _errorDisplayed = true; // 标记错误已被显示，防止重复触发
    // 重置状态为 idle，避免 hasError 一直为 true
    if (_state == PlayerState.error) {
      _state = PlayerState.idle;
    }
    notifyListeners();
  }

  bool _errorDisplayed = false; // 标记错误是否已被显示

  void _setError(String error, {bool allowRetry = true}) {
    // Live streams may reject seeks, and partial audio decode warnings are non-fatal.
    if (error.contains('seekable') ||
        error.contains('Cannot seek') ||
        error.contains('seek in this stream') ||
        error.contains('Error decoding audio') ||
        error.contains('audio decoder') ||
        error.contains('Audio decoding') ||
        error.contains('Audio filter') ||
        error.contains('audio filter')) {
      return;
    }
    if (_retryTimer != null || _errorDisplayed || _state == PlayerState.error) {
      return;
    }
    _startupTimer?.cancel();

    final channel = _currentChannel;
    if (allowRetry && channel != null && _retryCount < _maxRetries) {
      final request = _playbackRequest;
      _retryCount++;
      _retryTimer = Timer(const Duration(milliseconds: 500), () {
        if (!_isCurrent(request)) return;
        final retry = _beginPlayback();
        notifyListeners();
        unawaited(_openForRequest(retry, channel.currentUrl));
      });
      return;
    }

    if (channel != null &&
        channel.currentSourceIndex + 1 < channel.sourceCount) {
      final request = _beginPlayback();
      unawaited(_playNextAvailableSource(request, channel));
      return;
    }

    final hadOpenStream = _streamRequest != null;
    _streamRequest = null;
    _activeStreamUrl = null;
    _state = PlayerState.error;
    _error = error;
    _fallbackTimer?.cancel();
    _stablePlaybackTimer?.cancel();
    if (hadOpenStream && _mediaKitPlayer != null) {
      _pendingStop = _stopMedia(_mediaKitPlayer!);
    }
    _windowsLoudness.syncPlaybackActive();
    notifyListeners();
  }

  Future<void> _playNextAvailableSource(int request, Channel channel) async {
    final index = await _findAvailableSource(
      request,
      channel,
      startIndex: channel.currentSourceIndex + 1,
    );
    if (!_isCurrent(request)) return;
    if (index == null) {
      _setError('所有 ${channel.sourceCount} 个源都不可用');
      return;
    }
    _retryCount = 0;
    await _openForRequest(request, channel.currentUrl);
  }

  String _hwdecMode = 'unknown';
  String _videoCodec = '';
  double _fps = 0;

  // 保存初始化时的 hwdec 配置
  String _configuredHwdec = 'unknown';

  // FPS 显示
  double _currentFps = 0;

  // 视频信息
  int _videoWidth = 0;
  int _videoHeight = 0;
  double _downloadSpeed = 0; // bytes per second

  double get currentFps => _currentFps;
  int get videoWidth => _videoWidth;
  int get videoHeight => _videoHeight;
  double get downloadSpeed => _downloadSpeed;

  String get videoInfo {
    if (_videoWidth == 0 || _videoHeight == 0) return '';
    final parts = <String>['${_videoWidth}x$_videoHeight'];
    if (_videoCodec.isNotEmpty) parts.add(_videoCodec);
    if (_fps > 0) parts.add('${_fps.toStringAsFixed(1)} fps');
    final hwdecInfo = _formatHwdecInfo();
    if (hwdecInfo.isNotEmpty) {
      parts.add('hwdec: $hwdecInfo');
    }
    final voInfo = _formatVoInfo();
    if (voInfo.isNotEmpty) {
      parts.add('vo: $voInfo');
    }
    return parts.join(' | ');
  }

  double get progress {
    if (_duration.inMilliseconds == 0) return 0;
    return _position.inMilliseconds / _duration.inMilliseconds;
  }

  PlayerProvider()
      : _resolveUrl =
            ((url) => ServiceLocator.redirectCache.resolveRealPlayUrl(url)),
        _probeSocketUrl = StreamReachability.probeSocketUrl,
        _createTestSoftwarePlayer = null {
    if (!_useNativePlayer) _initMediaKitPlayer();
  }

  @visibleForTesting
  PlayerProvider.withPlayer(
    Player player, {
    required Future<String> Function(String) resolveUrl,
    Future<StreamReachabilityResult> Function(String)? probeSocketUrl,
    Player Function()? createSoftwarePlayer,
  })  : _resolveUrl = resolveUrl,
        _probeSocketUrl = probeSocketUrl ?? StreamReachability.probeSocketUrl,
        _createTestSoftwarePlayer = createSoftwarePlayer {
    _mediaKitPlayer = player;
    _setupMediaKitListeners(player);
  }

  final Player Function()? _createTestSoftwarePlayer;

  /// 预热播放器 - 在应用启动时调用,提前初始化播放器资源
  /// 这样首次进入播放页面时就不会卡顿
  Future<void> warmup() async {
    if (_useNativePlayer) {
      return; // 原生播放器不需要预热
    }

    if (_mediaKitPlayer == null) {
      ServiceLocator.log
          .d('PlayerProvider: 预热播放器 - 初始化 media_kit', tag: 'PlayerProvider');
      _initMediaKitPlayer();
    }

    // 使用空 Media 预热会触发错误回调，可能导致首次播放黑屏/蓝屏
    // 目前只做实例初始化，不做无效流程预加载
  }

  void _initMediaKitPlayer(
      {bool useSoftwareDecoding = false, String bufferStrength = 'fast'}) {
    MediaKit.ensureInitialized();
    _mediaKitPlayer?.dispose();
    _pendingStop = Future<void>.value();
    _audioTrackOverridden = false;
    _bufferStrength = bufferStrength;
    // Load decoding settings (overridden by explicit useSoftwareDecoding)
    final prefs = ServiceLocator.prefs;
    final decodingMode = prefs.getString('decoding_mode') ?? 'auto';
    _allowSoftwareFallback = prefs.getBool('allow_software_fallback') ?? true;
    _videoOutput = prefs.getString('video_output') ?? 'auto';
    final effectiveSoftware = useSoftwareDecoding || decodingMode == 'software';
    _isSoftwareDecoding = effectiveSoftware;

    ServiceLocator.log.i('========== 初始化播放器 ==========', tag: 'PlayerProvider');
    ServiceLocator.log
        .i('平台: ${Platform.operatingSystem}', tag: 'PlayerProvider');
    ServiceLocator.log.i('软解码模式: $useSoftwareDecoding', tag: 'PlayerProvider');
    ServiceLocator.log.i('缓冲强度: $bufferStrength', tag: 'PlayerProvider');

    // 根据缓冲强度设置缓冲区大小
    final bufferSize = switch (bufferStrength) {
      'fast' => 32 * 1024 * 1024, // 32MB - 快速启动
      'balanced' => 64 * 1024 * 1024, // 64MB - 平衡模式
      'stable' => 128 * 1024 * 1024, // 128MB - 稳定优先
      _ => 32 * 1024 * 1024,
    };

    String? vo;
    switch (_videoOutput) {
      case 'gpu':
        vo = 'gpu';
        break;
      case 'libmpv':
        vo = 'libmpv';
        break;
      case 'auto':
      default:
        vo = null;
        break;
    }
    _configuredVo = _videoOutput;

    _mediaKitPlayer = Player(
      configuration: PlayerConfiguration(
        bufferSize: bufferSize,
        vo: vo,
        // 设置网络超时（可选）
        // timeout: 3 秒连接最长超时
        // 根据日志级别启用 mpv 日志
        logLevel: ServiceLocator.log.currentLevel == LogLevel.debug
            ? MPVLogLevel.debug
            : (ServiceLocator.log.currentLevel == LogLevel.off
                ? MPVLogLevel.error
                : MPVLogLevel.info),
      ),
    );

    String? hwdecMode;
    if (Platform.isAndroid) {
      hwdecMode = effectiveSoftware ? 'no' : 'mediacodec';
    } else if (Platform.isWindows) {
      hwdecMode = windowsHwdec(
        prefs.getString('windows_hwdec_mode') ?? 'auto-safe',
        software: effectiveSoftware,
      );
    }

    _configuredHwdec = hwdecMode?.split(',').first ?? 'default';
    ServiceLocator.log.i('硬件解码模式: ${hwdecMode ?? "默认"}', tag: 'PlayerProvider');
    ServiceLocator.log.i('硬件加速: ${!effectiveSoftware}', tag: 'PlayerProvider');

    VideoControllerConfiguration config = VideoControllerConfiguration(
      hwdec: hwdecMode,
      enableHardwareAcceleration: !effectiveSoftware,
    );

    // 默认显示为配置值，后续可被实际运行时覆盖
    _hwdecMode = effectiveSoftware ? 'no' : _configuredHwdec;
    _vo = vo ?? 'auto';

    _videoController = VideoController(_mediaKitPlayer!, configuration: config);
    _setupMediaKitListeners(_mediaKitPlayer!);
    unawaited(AudioNormalizer.configurePlayerHeadroom(_mediaKitPlayer));
    _volumeNormalization = prefs.getBool('volume_normalization') ?? false;
    _applyVolumeNormalization();

    ServiceLocator.log.i('播放器初始化完成', tag: 'PlayerProvider');
  }

  void _setupMediaKitListeners(Player player) {
    bool acceptsEvents() =>
        !_isDisposed &&
        identical(_mediaKitPlayer, player) &&
        _streamRequest == _playbackRequest &&
        !_errorDisplayed &&
        _state != PlayerState.error &&
        _retryTimer == null;

    ServiceLocator.log.d('设置播放器监听器', tag: 'PlayerProvider');

    // On Windows, use the active decoder even when diagnostic logging is off.
    final platform = player.platform;
    if (Platform.isWindows && platform is NativePlayer) {
      unawaited(_observeVideoOutput(platform, acceptsEvents));
    }

    // Parse mpv diagnostics only when logging is enabled.
    if (ServiceLocator.log.currentLevel != LogLevel.off) {
      player.stream.log.listen((log) {
        if (!acceptsEvents()) return;
        final previousHwdec = _hwdecMode;
        final previousVo = _vo;
        final message = log.text.toLowerCase();
        ServiceLocator.log.d('MPV log: ${log.text}', tag: 'PlayerProvider');

        // 检测并记录解码信息
        if (message.contains('using hardware decoding') ||
            message.contains('hwdec') ||
            message.contains('d3d11va') ||
            message.contains('nvdec') ||
            message.contains('dxva2') ||
            message.contains('qsv')) {
          ServiceLocator.log.i('硬件解码信息: ${log.text}', tag: 'PlayerProvider');
          if (!Platform.isWindows) _updateHwdecFromLog(message);
        }

        // 记录 GPU 设备信息
        if (message.contains('gpu') ||
            message.contains('nvidia') ||
            message.contains('intel') ||
            message.contains('amd') ||
            message.contains('adapter') ||
            message.contains('device')) {
          ServiceLocator.log.i('GPU 信息: ${log.text}', tag: 'PlayerProvider');
        }

        // 视频输出设备和解码方式是独立的。
        if (message.contains('vo/gpu') ||
            message.contains('opengl') ||
            message.contains('d3d11') ||
            message.contains('vulkan') ||
            message.contains('video output') ||
            message.contains('vo:')) {
          ServiceLocator.log.i('视频输出: ${log.text}', tag: 'PlayerProvider');
          if (!Platform.isWindows) _updateVoFromLog(message);
        }

        // // 检测到解码选项
        if (message.contains('decoder') || message.contains('codec')) {
          ServiceLocator.log.d('检测解码方式 ${log.text}', tag: 'PlayerProvider');
        }

        // 记录错误和警告
        if (log.level == MPVLogLevel.error.name) {
          ServiceLocator.log.e('MPV错误: ${log.text}', tag: 'PlayerProvider');
        } else if (log.level == MPVLogLevel.warn.name) {
          ServiceLocator.log.w('MPV警告: ${log.text}', tag: 'PlayerProvider');
        }
        if (previousHwdec != _hwdecMode || previousVo != _vo) {
          notifyListeners();
        }
      });
    }

    player.stream.playing.listen((_) {
      if (acceptsEvents() && _syncPlayerState(player)) notifyListeners();
    });
    player.stream.buffering.listen((_) {
      if (acceptsEvents() && _syncPlayerState(player)) notifyListeners();
    });
    player.stream.position.listen((position) {
      if (!acceptsEvents() || position == _position) return;
      final advancing = position > _position;
      final secondChanged = position.inSeconds != _position.inSeconds;
      _position = position;
      final stateChanged = _syncPlayerState(player);
      if (advancing && isPlaying) {
        _scheduleStablePlayback();
        _scheduleNoVideoFallback(player);
      }
      // Keep sub-second timing for playback checks. The UI displays seconds.
      if (!Platform.isWindows || stateChanged || secondChanged || !isPlaying) {
        notifyListeners();
      }
    });
    player.stream.completed.listen((completed) {
      if (completed && acceptsEvents() && _currentChannel?.isLive == true) {
        _setError('Live stream ended');
      }
    });
    player.stream.duration.listen((duration) {
      if (!acceptsEvents() || duration == _duration) return;
      final secondChanged = duration.inSeconds != _duration.inSeconds;
      _duration = duration;
      final seekabilityChanged = _seekability.onDurationChanged(duration);
      if (duration > Duration.zero && _seekability.mpvSeekable == null) {
        unawaited(_refreshMpvSeekability(player, _playbackRequest));
      }
      if (!Platform.isWindows || secondChanged || seekabilityChanged) {
        notifyListeners();
      }
    });
    unawaited(_observeMpvSeekability(player, acceptsEvents));
    player.stream.track.listen((track) {
      if (!acceptsEvents()) return;
      final nextSelected = track.audio;
      final nextActiveId = AudioTrackSelector.isRealTrack(nextSelected)
          ? nextSelected.id
          : AudioTrackSelector.defaultActiveTrack(_audioTracks)?.id;
      if (nextSelected != _selectedAudioTrack ||
          nextActiveId != _activeAudioTrackId) {
        _selectedAudioTrack = nextSelected;
        _activeAudioTrackId = nextActiveId;
        notifyListeners();
      }
    });
    player.stream.tracks.listen((tracks) {
      if (!acceptsEvents()) return;
      final previousCodec = _videoCodec;
      final previousFps = _fps;
      for (final track in tracks.video) {
        _videoCodec = track.codec ?? _videoCodec;
        _fps = track.fps ?? _fps;
      }
      final nextAudioTracks = AudioTrackSelector.realTracks(tracks.audio);
      final audioTracksChanged =
          AudioTrackSelector.trackListsDiffer(_audioTracks, nextAudioTracks);
      _audioTracks = nextAudioTracks;

      final nextActiveId = AudioTrackSelector.isRealTrack(_selectedAudioTrack) &&
              nextAudioTracks.any((t) => t.id == _selectedAudioTrack.id)
          ? _selectedAudioTrack.id
          : AudioTrackSelector.defaultActiveTrack(nextAudioTracks)?.id;
      final activeAudioChanged = nextActiveId != _activeAudioTrackId;
      _activeAudioTrackId = nextActiveId;

      if (!_userSelectedAudioTrack && !_autoSelectedHealthyAudioTrack) {
        final preferred = AudioTrackSelector.selectPreferredTrack(
          nextAudioTracks,
          currentTrack: _selectedAudioTrack,
          activeTrackId: _activeAudioTrackId,
        );
        if (preferred != null) {
          _autoSelectedHealthyAudioTrack = true;
          ServiceLocator.log.i(
            '检测到异常默认音轨，自动切换到音轨 ${preferred.id} (${AudioTrackSelector.formatTrackDetails(preferred)})',
            tag: 'PlayerProvider',
          );
          unawaited(setAudioTrack(preferred, userInitiated: false));
        }
      }

      if (_refreshDebugInfo(player) ||
          previousCodec != _videoCodec ||
          previousFps != _fps ||
          audioTracksChanged ||
          activeAudioChanged) {
        notifyListeners();
      }
    });
    player.stream.error.listen((error) {
      if (!acceptsEvents() || error.isEmpty) return;
      if (StreamReachability.isStaleForeignHostError(error, _activeStreamUrl)) {
        ServiceLocator.log.d(
          '忽略旧流延迟错误 (active=$_activeStreamUrl): $error',
          tag: 'PlayerProvider',
        );
        return;
      }
      ServiceLocator.log.e('播放器错误: $error', tag: 'PlayerProvider');
      if (AudioTrackSelector.isAudioDecodeError(error)) {
        if (!_userSelectedAudioTrack && !_audioDecodeFallbackAttempted) {
          final fallback = AudioTrackSelector.selectFallbackAfterDecodeError(
            _audioTracks,
            failedTrackId: _activeAudioTrackId,
          );
          if (fallback != null) {
            _audioDecodeFallbackAttempted = true;
            _autoSelectedHealthyAudioTrack = true;
            ServiceLocator.log.w(
              '音频解码异常，自动回退切换到音轨 ${fallback.id} (${AudioTrackSelector.formatTrackDetails(fallback)})',
              tag: 'PlayerProvider',
            );
            unawaited(setAudioTrack(fallback, userInitiated: false));
          }
        }
        return;
      }
      if (_shouldTrySoftwareFallback(error)) {
        _attemptSoftwareFallback();
      } else {
        _setError(error);
      }
    });
    player.stream.width.listen((_) {
      if (acceptsEvents() &&
          (_syncPlayerState(player) || _refreshDebugInfo(player))) {
        notifyListeners();
      }
    });
    player.stream.height.listen((_) {
      if (acceptsEvents() &&
          (_syncPlayerState(player) || _refreshDebugInfo(player))) {
        notifyListeners();
      }
    });
  }

  Future<void> _observeVideoOutput(
    NativePlayer platform,
    bool Function() acceptsEvents,
  ) async {
    for (final property in ['hwdec-current', 'current-vo']) {
      try {
        await platform.observeProperty(property, (value) async {
          if (!acceptsEvents() || value.isEmpty) return;
          if (property == 'hwdec-current') {
            if (value == _hwdecMode) return;
            _hwdecMode = value;
          } else {
            if (value == _vo) return;
            _vo = value;
          }
          notifyListeners();
        });
      } catch (_) {
        // Diagnostic properties are optional and cannot block playback.
      }
    }
  }

  Future<void> _observeMpvSeekability(
    Player player,
    bool Function() acceptsEvents,
  ) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    try {
      await platform.observeProperty('seekable', (value) async {
        if (!acceptsEvents()) return;
        if (_seekability.onMpvSeekableChanged(
          StreamSeekabilityDetector.parseMpvBool(value),
        )) {
          notifyListeners();
        }
      });
    } catch (_) {}
    try {
      await platform.observeProperty('partially-seekable', (value) async {
        if (!acceptsEvents()) return;
        if (_seekability.onMpvPartiallySeekableChanged(
          StreamSeekabilityDetector.parseMpvBool(value),
        )) {
          notifyListeners();
        }
      });
    } catch (_) {}
  }

  Future<void> _refreshMpvSeekability(Player player, int request) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    try {
      final seekableRaw = await platform.getProperty('seekable');
      final partialRaw = await platform.getProperty('partially-seekable');
      if (!_isCurrent(request) || !identical(_mediaKitPlayer, player)) return;
      final c1 = _seekability.onMpvSeekableChanged(
        StreamSeekabilityDetector.parseMpvBool(seekableRaw),
      );
      final c2 = _seekability.onMpvPartiallySeekableChanged(
        StreamSeekabilityDetector.parseMpvBool(partialRaw),
      );
      if (c1 || c2) notifyListeners();
    } catch (_) {}
  }

  Future<void> _refreshMpvActiveAudioTrackId(Player player, int request) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    try {
      final aidRaw = (await platform.getProperty('aid')).trim();
      if (!_isCurrent(request) || !identical(_mediaKitPlayer, player)) return;
      if (_selectedAudioTrack.id != 'auto') return;
      if (aidRaw.isNotEmpty &&
          aidRaw != 'auto' &&
          aidRaw != 'no' &&
          aidRaw != _activeAudioTrackId &&
          _audioTracks.any((t) => t.id == aidRaw)) {
        _activeAudioTrackId = aidRaw;
        notifyListeners();
      }
    } catch (_) {}
  }

  bool _syncPlayerState(Player player) {
    final state = player.state;
    final nextState = state.buffering
        ? PlayerState.buffering
        : state.playing
            ? (_hasVideoDimensions(player) || _position > Duration.zero
                ? PlayerState.playing
                : PlayerState.loading)
            : PlayerState.paused;
    if (nextState == _state ||
        (_state == PlayerState.loading && nextState == PlayerState.paused)) {
      return false;
    }

    _state = nextState;
    if (nextState == PlayerState.playing) _startupTimer?.cancel();
    _refreshDebugInfo(player);
    if (nextState != PlayerState.playing) {
      _stablePlaybackTimer?.cancel();
      _fallbackTimer?.cancel();
    }
    _windowsLoudness.syncPlaybackActive();
    return true;
  }

  void _scheduleStablePlayback() {
    if (_retryCount == 0 || (_stablePlaybackTimer?.isActive ?? false)) return;
    final request = _playbackRequest;
    final start = _position;
    _stablePlaybackTimer = Timer(const Duration(seconds: 3), () {
      if (_isCurrent(request) && _retryTimer == null && _position > start) {
        _retryCount = 0;
      }
    });
  }

  bool _refreshDebugInfo(Player player) {
    final width = player.state.width ?? 0;
    final height = player.state.height ?? 0;
    final fps = isPlaying ? _fps : 0.0;
    var downloadSpeed = 0.0;
    if (isPlaying && width > 0 && height > 0) {
      // media_kit does not expose download speed. Estimate it from video parameters.
      final pixels = width * height;
      final compressionFactor = switch (pixels) {
        >= (3840 * 2160) => 0.04,
        >= (1920 * 1080) => 0.06,
        >= (1280 * 720) => 0.08,
        _ => 0.10,
      };
      downloadSpeed = pixels * (fps > 0 ? fps : 25.0) * compressionFactor / 8;
    }
    final changed = width != _videoWidth ||
        height != _videoHeight ||
        fps != _currentFps ||
        downloadSpeed != _downloadSpeed;
    _videoWidth = width;
    _videoHeight = height;
    _currentFps = fps;
    _downloadSpeed = downloadSpeed;
    return changed;
  }

  void _updateHwdecFromLog(String lowerMessage) {
    String? detected;

    // e.g. "Using hardware decoding (d3d11va-copy)"
    final hwdecMatch = RegExp(r'using hardware decoding\s*\(([^)]+)\)')
        .firstMatch(lowerMessage);
    if (hwdecMatch != null) {
      detected = hwdecMatch.group(1);
    }

    // e.g. "hwdec=auto", "hwdec: d3d11va"
    final hwdecKeyMatch = RegExp(r'hwdec(?:-current)?\s*[:=]\s*([\w\-]+)')
        .firstMatch(lowerMessage);
    if (detected == null && hwdecKeyMatch != null) {
      detected = hwdecKeyMatch.group(1);
    }

    if (detected == null && lowerMessage.contains('software decoding')) {
      detected = 'no';
    }

    if (detected != null && detected.isNotEmpty && detected != _hwdecMode) {
      _hwdecMode = detected;
    }
  }

  void _updateVoFromLog(String lowerMessage) {
    String? detected;

    // e.g. "VO: [gpu] 1920x1080"
    final voMatch =
        RegExp(r'vo:\s*\[?([a-z0-9_\-]+)\]?').firstMatch(lowerMessage);
    if (voMatch != null) {
      detected = voMatch.group(1);
    }

    // e.g. "Using video output driver: gpu"
    final driverMatch = RegExp(r'video output driver:\s*([a-z0-9_\-]+)')
        .firstMatch(lowerMessage);
    if (detected == null && driverMatch != null) {
      detected = driverMatch.group(1);
    }

    if (detected != null && detected.isNotEmpty && detected != _vo) {
      _vo = detected;
    }
  }

  String _formatHwdecInfo() {
    final configured = _configuredHwdec.trim();
    final actual = _hwdecMode.trim();
    if (configured.isEmpty || configured == 'unknown') {
      return actual == 'unknown' ? '' : actual;
    }
    if (actual.isEmpty || actual == 'unknown' || actual == configured) {
      return configured;
    }
    return '$configured -> $actual';
  }

  String _formatVoInfo() {
    final configured = _configuredVo.trim();
    final actual = _vo.trim();
    if (configured.isEmpty || configured == 'unknown') {
      return actual == 'unknown' ? '' : actual;
    }
    if (actual.isEmpty || actual == 'unknown' || actual == configured) {
      return configured;
    }
    return '$configured -> $actual';
  }

  bool _shouldTrySoftwareFallback(String error) {
    final lowerError = error.toLowerCase();
    if (!_allowSoftwareFallback || _isSoftwareDecoding) return false;
    return (lowerError.contains('codec') ||
            lowerError.contains('decoder') ||
            lowerError.contains('hwdec') ||
            lowerError.contains('mediacodec')) &&
        _retryCount < _maxRetries;
  }

  void _attemptSoftwareFallback() {
    final url = _requestedUrl;
    if (!_allowSoftwareFallback || _isSoftwareDecoding || url == null) return;
    final request = _beginPlayback(stopPrevious: false);
    final createSoftwarePlayer = _createTestSoftwarePlayer;
    if (createSoftwarePlayer == null) {
      _initMediaKitPlayer(
          useSoftwareDecoding: true, bufferStrength: _bufferStrength);
    } else {
      final previous = _mediaKitPlayer!;
      final player = createSoftwarePlayer();
      _mediaKitPlayer = player;
      _audioTrackOverridden = false;
      _isSoftwareDecoding = true;
      _setupMediaKitListeners(player);
      unawaited(previous.dispose());
    }
    loadVolumeSettings();
    notifyListeners();
    unawaited(_openForRequest(request, url));
  }

  bool _isCurrent(int request) => !_isDisposed && request == _playbackRequest;

  void _invalidatePlayback() {
    _playbackRequest++;
    _streamRequest = null;
    _activeStreamUrl = null;
    _retryTimer?.cancel();
    _retryTimer = null;
    _startupTimer?.cancel();
    _fallbackTimer?.cancel();
    _stablePlaybackTimer?.cancel();
  }

  int _beginPlayback({bool stopPrevious = true}) {
    final hadOpenStream = _streamRequest != null;
    _invalidatePlayback();
    if (hadOpenStream && stopPrevious) {
      _pendingStop = _stopMedia(_mediaKitPlayer!);
    }
    _state = PlayerState.loading;
    _error = null;
    _errorDisplayed = false;
    _position = Duration.zero;
    _duration = Duration.zero;
    _videoWidth = 0;
    _videoHeight = 0;
    _videoCodec = '';
    _fps = 0;
    _currentFps = 0;
    _downloadSpeed = 0;
    _audioTracks = const [];
    _selectedAudioTrack = AudioTrack.auto();
    _activeAudioTrackId = null;
    _userSelectedAudioTrack = false;
    _autoSelectedHealthyAudioTrack = false;
    _audioDecodeFallbackAttempted = false;
    _windowsLoudness.onStreamChanged();
    return _playbackRequest;
  }

  Future<void> _stopMedia(Player player) async {
    try {
      await player.stop();
    } catch (error) {
      ServiceLocator.log
          .w('Could not stop playback: $error', tag: 'PlayerProvider');
    }
  }

  Future<bool> _openForRequest(int request, String url) async {
    if (!_isCurrent(request)) return false;
    if (_useNativePlayer) return true;
    final player = _mediaKitPlayer!;
    _requestedUrl = url;
    _startupTimer = Timer(const Duration(seconds: 15), () {
      if (_isCurrent(request) && isLoading) {
        _setError('Playback startup timed out');
      }
    });

    bool canOpen() => _isCurrent(request) &&
        _retryTimer == null &&
        !_errorDisplayed &&
        _state != PlayerState.error;

    try {
      final realUrl = await _resolveUrl(url);
      if (!canOpen()) return false;

      if (StreamReachability.isSocketStreamUrl(realUrl)) {
        final reach = await _probeSocketUrl(realUrl);
        if (!canOpen()) return false;
        if (!reach.reachable) {
          ServiceLocator.log.w(
            '流主机不可达 (${reach.elapsedMs}ms): $realUrl -> ${reach.error}',
            tag: 'PlayerProvider',
          );
          _setError(
            '无法连接服务器: ${reach.error ?? "网络不可达"}',
            allowRetry: false,
          );
          return false;
        }
      }

      await _pendingStop.timeout(
        const Duration(seconds: 2),
        onTimeout: () {
          ServiceLocator.log.w(
            '停止旧播放超时，继续打开新流',
            tag: 'PlayerProvider',
          );
        },
      );
      if (!canOpen()) return false;

      _streamRequest = request;
      _activeStreamUrl = realUrl;
      _seekability.reset(
        channel: _currentChannel,
        url: realUrl,
        isCatchup: _isCatchupPlayback,
      );
      if (_audioTrackOverridden) {
        _audioTrackOverridden = false;
        try {
          await player.setAudioTrack(AudioTrack.auto());
        } catch (_) {}
        if (!canOpen()) return false;
      }
      await StreamReachability.configureMpvDemuxerOptions(player, realUrl);
      if (!canOpen()) return false;
      await player.open(_createMedia(realUrl));
      if (!canOpen()) return false;
      unawaited(_refreshMpvSeekability(player, request));
      unawaited(_refreshMpvActiveAudioTrackId(player, request));

      if (_playbackSpeed != player.state.rate) {
        await player.setRate(_playbackSpeed);
        if (!canOpen()) return false;
      }
      if (_syncPlayerState(player)) notifyListeners();
      return _isCurrent(request);
    } catch (error) {
      if (_isCurrent(request)) _setError('Failed to play: $error');
      return false;
    }
  }

  // ============ Public API ============

  Future<void> playChannel(Channel channel,
      {bool preserveCurrentSource = false}) async {
    final request = _beginPlayback();
    _currentChannel = channel;
    _isCatchupPlayback = false;
    _requestedUrl = null;
    _retryCount = 0;
    _seekability.reset(channel: channel);
    loadVolumeSettings();
    notifyListeners();
    if (!_isCurrent(request)) return;

    if (channel.hasMultipleSources && !preserveCurrentSource) {
      final index = await _findAvailableSource(request, channel);
      if (!_isCurrent(request)) return;
      if (index == null) {
        _setError('所有 ${channel.sourceCount} 个源均不可用');
        return;
      }
    } else if (channel.hasMultipleSources) {
      channel.currentSourceIndex =
          channel.currentSourceIndex.clamp(0, channel.sourceCount - 1);
    }

    final opened = await _openForRequest(request, channel.currentUrl);
    if (!opened || !_isCurrent(request)) return;
    final channelId = channel.id;
    if (channelId != null) {
      try {
        await ServiceLocator.watchHistory
            .addWatchHistory(channelId, channel.playlistId);
      } catch (error) {
        ServiceLocator.log
            .w('Could not save watch history: $error', tag: 'PlayerProvider');
      }
    }
  }

  Future<void> reinitializePlayer({required String bufferStrength}) async {
    if (_useNativePlayer) return;
    final channel = _currentChannel;
    final url = _requestedUrl;
    _invalidatePlayback();
    _initMediaKitPlayer(bufferStrength: bufferStrength);
    if (channel != null) {
      await playChannel(channel, preserveCurrentSource: true);
    } else if (url != null) {
      await playUrl(url);
    } else {
      _state = PlayerState.idle;
      notifyListeners();
    }
  }

  /// Finds an available source in playlist order, starting at [startIndex].
  Future<int?> _findAvailableSource(
    int request,
    Channel channel, {
    int startIndex = 0,
  }) async {
    final testService = ChannelTestService();
    for (var index = startIndex; index < channel.sourceCount; index++) {
      channel.currentSourceIndex = index;
      notifyListeners();
      if (!_isCurrent(request)) return null;
      final result = await _testSource(testService, channel);
      if (!_isCurrent(request)) return null;
      if (result.isAvailable) return index;
    }
    return null;
  }

  Future<ChannelTestResult> _testSource(
    ChannelTestService testService,
    Channel channel,
  ) {
    final url = channel.currentUrl;
    return testService.testChannel(
      channel.copyWith(url: url, sources: [url], currentSourceIndex: 0),
    );
  }

  Future<void> playUrl(
    String url, {
    String? name,
    bool isCatchup = false,
  }) async {
    if (_useNativePlayer) return;
    final request = _beginPlayback();
    _currentChannel = null;
    _isCatchupPlayback = isCatchup;
    _requestedUrl = url;
    _retryCount = 0;
    _seekability.reset(url: url, isCatchup: isCatchup);
    loadVolumeSettings();
    notifyListeners();
    await _openForRequest(request, url);
  }

  Future<void> retryCurrentPlayback() async {
    final channel = _currentChannel;
    final url = _requestedUrl;
    if (channel != null) {
      await playChannel(channel, preserveCurrentSource: true);
    } else if (url != null) {
      await playUrl(url, isCatchup: _isCatchupPlayback);
    }
  }

  void togglePlayPause() {
    if (_useNativePlayer) return; // TV 端由原生播放器处理
    _mediaKitPlayer?.playOrPause();
  }

  void pause() {
    if (_useNativePlayer) return; // TV 端由原生播放器处理
    _mediaKitPlayer?.pause();
  }

  void play() {
    if (_useNativePlayer) return; // TV 端由原生播放器处理
    _mediaKitPlayer?.play();
  }

  Future<void> stop({bool silent = false}) async {
    _beginPlayback();
    _retryCount = 0;
    _state = PlayerState.idle;
    _currentChannel = null;
    _isCatchupPlayback = false;
    _requestedUrl = null;
    _seekability.reset();
    if (!silent) notifyListeners();
    await _pendingStop.timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
  }

  void seek(Duration position) {
    if (_useNativePlayer) return; // TV 端由原生播放器处理
    _mediaKitPlayer?.seek(position);
  }

  void seekForward(int seconds) {
    seek(_position + Duration(seconds: seconds));
  }

  void seekBackward(int seconds) {
    final newPos = _position - Duration(seconds: seconds);
    seek(newPos.isNegative ? Duration.zero : newPos);
  }

  void setVolume(double volume) {
    _volume = volume.clamp(0.0, 1.0);
    _applyVolume();
    if (_volume > 0) _isMuted = false;
    notifyListeners();
  }

  double _volumeBeforeMute = 1.0; // 淇濆瓨闈欓煶鍓嶇殑音抽噺

  void toggleMute() {
    if (!_isMuted) {
      // 静音前保存当前音量
      _volumeBeforeMute = _volume > 0 ? _volume : 1.0;
    }
    _isMuted = !_isMuted;
    if (!_isMuted && _volume == 0) {
      // 取消静音时如果音量为0，恢复到之前的音量
      _volume = _volumeBeforeMute;
    }
    _applyVolume();
    _windowsLoudness.syncPlaybackActive();
    notifyListeners();
  }

  /// Apply volume boost from settings (in dB)
  void setVolumeBoost(int db) {
    _volumeBoostDb = db.clamp(-20, 20);
    _applyVolume();
    notifyListeners();
  }

  /// Enable or disable real-time loudness normalization.
  void setVolumeNormalization(bool enabled) {
    if (_volumeNormalization == enabled) return;
    _volumeNormalization = enabled;
    _applyVolumeNormalization();
    notifyListeners();
  }

  /// Load volume settings from preferences
  void loadVolumeSettings() {
    final prefs = ServiceLocator.prefs;
    _volumeBoostDb = prefs.getInt('volume_boost') ?? 0;
    _volumeNormalization = prefs.getBool('volume_normalization') ?? false;
    _applyVolumeNormalization();
  }

  void _applyVolumeNormalization() {
    if (_useNativePlayer) return;
    _windowsLoudness.setEnabled(_volumeNormalization);
    unawaited(
      AudioNormalizer.setAndroidMobileNormalization(_volumeNormalization),
    );
    _applyVolume();
  }

  double _computeEffectiveLinearScale() {
    if (_isMuted) return 0.0;
    // Convert dB to linear multiplier: multiplier = 10^(dB/20)
    final multiplier = math.pow(10, _volumeBoostDb / 20.0).toDouble();
    final normGain = _volumeNormalization ? _windowsLoudness.currentGain : 1.0;
    return (_volume * multiplier * normGain).clamp(0.0, 3.0);
  }

  /// Calculate and apply the effective volume with boost & loudness normalization
  void _applyVolume() {
    if (_useNativePlayer) return; // TV 端由原生播放器处理

    final effectiveVolume = _computeEffectiveLinearScale();
    // media_kit uses 0-100 scale, with volume-max raised to 300 for boost/normalization
    _mediaKitPlayer?.setVolume(effectiveVolume * 100);
  }

  void setPlaybackSpeed(double speed) {
    if (_useNativePlayer) return; // TV 端由原生播放器处理
    _playbackSpeed = speed;
    _mediaKitPlayer?.setRate(speed);
    notifyListeners();
  }

  /// Switch audio track on media_kit platforms (Windows, mobile, desktop).
  Future<void> setAudioTrack(
    AudioTrack track, {
    bool userInitiated = true,
  }) async {
    if (_useNativePlayer) return;
    final player = _mediaKitPlayer;
    if (player == null) return;
    final request = _playbackRequest;
    if (userInitiated) {
      _userSelectedAudioTrack = true;
      _autoSelectedHealthyAudioTrack = false;
    }
    _selectedAudioTrack = track;
    _audioTrackOverridden = track.id != 'auto';
    _activeAudioTrackId = AudioTrackSelector.isRealTrack(track)
        ? track.id
        : AudioTrackSelector.defaultActiveTrack(_audioTracks)?.id;
    notifyListeners();
    try {
      await player.setAudioTrack(track);
      if (track.id == 'auto' && _isCurrent(request)) {
        unawaited(_refreshMpvActiveAudioTrackId(player, request));
      }
    } catch (error) {
      ServiceLocator.log.w(
        'Could not switch audio track (${track.id}): $error',
        tag: 'PlayerProvider',
      );
    }
  }

  void toggleFullscreen() {
    _isFullscreen = !_isFullscreen;
    notifyListeners();
  }

  void setFullscreen(bool fullscreen) {
    _isFullscreen = fullscreen;
    notifyListeners();
  }

  void setControlsVisible(bool visible) {
    _controlsVisible = visible;
    notifyListeners();
  }

  void toggleControls() {
    _controlsVisible = !_controlsVisible;
    notifyListeners();
  }

  void playNext(List<Channel> channels) {
    if (_currentChannel == null || channels.isEmpty) return;
    final idx = channels.indexWhere((c) => c.id == _currentChannel!.id);
    if (idx == -1 || idx >= channels.length - 1) return;
    playChannel(channels[idx + 1]);
  }

  void playPrevious(List<Channel> channels) {
    if (_currentChannel == null || channels.isEmpty) return;
    final idx = channels.indexWhere((c) => c.id == _currentChannel!.id);
    if (idx <= 0) return;
    playChannel(channels[idx - 1]);
  }

  /// Switch sources manually, wrapping around the playlist.
  void switchToNextSource() => _switchSource(1);

  void switchToPreviousSource() => _switchSource(-1);

  void _switchSource(int offset) {
    final channel = _currentChannel;
    if (channel == null || !channel.hasMultipleSources) return;
    final request = _beginPlayback();
    _retryCount = 0;
    channel.currentSourceIndex =
        (channel.currentSourceIndex + offset) % channel.sourceCount;
    notifyListeners();
    unawaited(_playManualSource(request, channel));
  }

  Future<void> _playManualSource(int request, Channel channel) async {
    if (!_isCurrent(request)) return;
    final result = await _testSource(ChannelTestService(), channel);
    if (!_isCurrent(request)) return;
    if (!result.isAvailable) {
      _setError('源不可用: ${result.error}');
      return;
    }
    await _openForRequest(request, channel.currentUrl);
  }

  /// Get current source index (1-based for display)
  int get currentSourceIndex => (_currentChannel?.currentSourceIndex ?? 0) + 1;

  /// Get total source count
  int get sourceCount => _currentChannel?.sourceCount ?? 1;

  /// Set current channel without starting playback (for native player coordination)
  void setCurrentChannelOnly(Channel channel) {
    _currentChannel = channel;
    notifyListeners();
  }

  @override
  void dispose() {
    _isDisposed = true;
    _windowsLoudness.dispose();
    if (_volumeNormalization) {
      unawaited(AudioNormalizer.setAndroidMobileNormalization(false));
    }
    _invalidatePlayback();
    _mediaKitPlayer?.dispose();
    super.dispose();
  }

  bool _hasVideoDimensions(Player player) =>
      (player.state.width ?? 0) > 0 && (player.state.height ?? 0) > 0;

  bool _hasVideoTrack(Player player) => player.state.tracks.video.any(
        (track) =>
            track.id != 'auto' && track.id != 'no' && track.albumart != true,
      );

  void _scheduleNoVideoFallback(Player player) {
    if (!Platform.isWindows ||
        _isSoftwareDecoding ||
        !_allowSoftwareFallback ||
        (_fallbackTimer?.isActive ?? false) ||
        _hasVideoDimensions(player) ||
        !_hasVideoTrack(player)) {
      return;
    }
    final request = _playbackRequest;
    final start = _position;
    _fallbackTimer = Timer(const Duration(seconds: 3), () {
      if (_isCurrent(request) &&
          _retryTimer == null &&
          isPlaying &&
          _position > start &&
          _hasVideoTrack(player) &&
          !_hasVideoDimensions(player)) {
        ServiceLocator.log.w(
            'Playback has audio but no video, trying software decoding',
            tag: 'PlayerProvider');
        _attemptSoftwareFallback();
      }
    });
  }
}
