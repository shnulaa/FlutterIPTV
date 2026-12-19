import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'dart:math' as math;

import '../../../core/models/channel.dart';
import '../../../core/services/service_locator.dart';
import '../../../core/utils/audio_normalizer.dart';
import '../../../core/utils/audio_track_selector.dart';
import '../../../core/utils/stream_reachability.dart';
import '../../../core/utils/stream_seekability_detector.dart';
import '../../../core/utils/windows_hwdec.dart';
import '../../settings/providers/settings_provider.dart';

/// 单个屏幕的播放器状态
class ScreenPlayerState {
  Player? player;
  VideoController? videoController;
  Channel? channel;
  bool isPlaying = false;
  bool isLoading = false;
  String? error;
  bool isSoftwareDecoding = false;
  bool softwareFallbackAttempted = false;
  Duration position = Duration.zero;
  Duration duration = Duration.zero;
  final StreamSeekabilityTracker seekability = StreamSeekabilityTracker();
  int _playRequest = 0;
  int? _openingRequest;
  int? _recoveringRequest;
  bool _pendingHistory = false;
  String? activeStreamUrl;
  
  // 视频信息
  int videoWidth = 0;
  int videoHeight = 0;
  int bitrate = 0;
  double fps = 0;
  double networkSpeed = 0;

  // 音轨状态
  List<AudioTrack> audioTracks = const [];
  AudioTrack selectedAudioTrack = AudioTrack.auto();
  String? activeAudioTrackId;
  bool userSelectedAudioTrack = false;
  bool audioTrackOverridden = false;
  bool autoSelectedHealthyAudioTrack = false;
  bool audioDecodeFallbackAttempted = false;

  ScreenPlayerState();

  void _resetMediaInfo() {
    activeStreamUrl = null;
    position = Duration.zero;
    duration = Duration.zero;
    seekability.reset(channel: channel);
    videoWidth = 0;
    videoHeight = 0;
    bitrate = 0;
    fps = 0;
    networkSpeed = 0;
    audioTracks = const [];
    selectedAudioTrack = AudioTrack.auto();
    activeAudioTrackId = null;
    userSelectedAudioTrack = false;
    autoSelectedHealthyAudioTrack = false;
    audioDecodeFallbackAttempted = false;
  }

  Future<void> dispose({bool keepChannel = false}) async {
    _playRequest++;
    _openingRequest = null;
    _pendingHistory = false;
    final oldPlayer = player;
    player = null;
    videoController = null;
    audioTrackOverridden = false;
    if (!keepChannel) channel = null;
    isPlaying = false;
    isLoading = false;
    _resetMediaInfo();
    if (oldPlayer == null) return;
    try {
      await oldPlayer.dispose();
    } catch (error) {
      ServiceLocator.log.w('Could not release split-screen player: $error');
    }
  }
}

class MultiScreenProvider extends ChangeNotifier {
  MultiScreenProvider({
    Future<String> Function(String url)? resolveUrl,
    Future<StreamReachabilityResult> Function(String url)? probeSocketUrl,
  })  : _resolveUrl = resolveUrl ?? _resolveStreamUrl,
        _probeSocketUrl = probeSocketUrl ?? StreamReachability.probeSocketUrl,
        _createTestPlayer = null;

  @visibleForTesting
  MultiScreenProvider.withPlayers({
    required Future<String> Function(String) resolveUrl,
    required Player Function(bool software) createPlayer,
    Future<StreamReachabilityResult> Function(String)? probeSocketUrl,
  })  : _resolveUrl = resolveUrl,
        _probeSocketUrl = probeSocketUrl ?? StreamReachability.probeSocketUrl,
        _createTestPlayer = createPlayer;

  final Future<String> Function(String url) _resolveUrl;
  final Future<StreamReachabilityResult> Function(String url) _probeSocketUrl;
  final Player Function(bool software)? _createTestPlayer;
  bool _disposed = false;

  static Future<String> _resolveStreamUrl(String url) =>
      ServiceLocator.redirectCache.resolveRealPlayUrl(url);
  // 4个屏幕的播放器状态
  final List<ScreenPlayerState> _screens = List.generate(4, (_) => ScreenPlayerState());
  int _activeScreenIndex = 0;
  bool _isMultiScreenMode = false;
  String _videoOutput = 'auto';
  String _windowsHwdecMode = 'auto-safe';
  bool _allowSoftwareFallback = true;
  String _decodingMode = 'auto';
  String _bufferStrength = 'fast';
  
  // 音量设置
  double _volume = 1.0;
  int _volumeBoostDb = 0;
  bool _volumeNormalization = false;
  late final WindowsLoudnessController _windowsLoudness =
      WindowsLoudnessController(
    isActive: () =>
        !_disposed && activeScreen.isPlaying && activeScreen.player != null,
    getAppliedLinearScale: _getEffectiveLinearScale,
    onGainChanged: (_) => _applyVolumeToActiveScreen(),
  );

  List<ScreenPlayerState> get screens => _screens;
  int get activeScreenIndex => _activeScreenIndex;
  bool get isMultiScreenMode => _isMultiScreenMode;
  double get volume => _volume;
  bool get volumeNormalization => _volumeNormalization;
  ScreenPlayerState get activeScreen => _screens[_activeScreenIndex];

  // 获取指定屏幕的状态
  ScreenPlayerState getScreen(int index) {
    if (index >= 0 && index < 4) {
      return _screens[index];
    }
    return _screens[0];
  }

  // 设置音量、音量增强和音量平衡
  void setVolumeSettings(
    double volume,
    int volumeBoostDb, {
    bool? volumeNormalization,
  }) {
    _volume = volume;
    _volumeBoostDb = volumeBoostDb;
    _volumeNormalization = volumeNormalization ??
        (ServiceLocator.prefs.getBool('volume_normalization') ?? false);
    _windowsLoudness.setEnabled(_volumeNormalization);
    _applyVolumeToActiveScreen();
  }

  /// Enable or disable real-time loudness normalization on the active split-screen player.
  void setVolumeNormalization(bool enabled) {
    if (_volumeNormalization == enabled) return;
    _volumeNormalization = enabled;
    _windowsLoudness.setEnabled(enabled);
    _applyVolumeToActiveScreen();
    notifyListeners();
  }

  void updatePlaybackConfig({
    required String videoOutput,
    required String windowsHwdecMode,
    required bool allowSoftwareFallback,
    required String decodingMode,
    required String bufferStrength,
  }) {
    _videoOutput = videoOutput;
    _windowsHwdecMode = windowsHwdecMode;
    _allowSoftwareFallback = allowSoftwareFallback;
    _decodingMode = decodingMode;
    _bufferStrength = bufferStrength;
  }

  Future<void> reinitializePlayers({
    required String videoOutput,
    required String windowsHwdecMode,
    required bool allowSoftwareFallback,
    required String decodingMode,
    required String bufferStrength,
  }) async {
    updatePlaybackConfig(
      videoOutput: videoOutput,
      windowsHwdecMode: windowsHwdecMode,
      allowSoftwareFallback: allowSoftwareFallback,
      decodingMode: decodingMode,
      bufferStrength: bufferStrength,
    );

    final screens = List.of(_screens);
    await Future.wait([
      for (var index = 0; index < screens.length; index++)
        _reinitializeScreen(index, screens[index]),
    ]);
  }

  Future<void> _reinitializeScreen(int index, ScreenPlayerState screen) async {
    final cleanup = screen.dispose(keepChannel: true);
    final request = screen._playRequest;
    await cleanup;
    final channel = screen.channel;
    if (_isCurrent(index, screen, request) && channel != null) {
      await playChannelOnScreen(index, channel, skipHistory: true);
    }
  }
  
  // 计算有效音量线性倍率（包含增强与声音平衡）
  double _getEffectiveLinearScale() {
    final boostFactor =
        _volumeBoostDb == 0 ? 1.0 : math.pow(10, _volumeBoostDb / 20).toDouble();
    final normGain = _volumeNormalization ? _windowsLoudness.currentGain : 1.0;
    return (_volume * boostFactor * normGain).clamp(0.0, 3.0);
  }

  // 计算有效音量（0..300）
  double _getEffectiveVolume() => _getEffectiveLinearScale() * 100.0;

  // 应用音量到活动屏幕
  void _applyVolumeToActiveScreen() {
    final screen = _screens[_activeScreenIndex];
    if (screen.player != null) {
      screen.player!.setVolume(_getEffectiveVolume());
    }
  }

  // 设置活动屏幕
  void setActiveScreen(int index) {
    if (index >= 0 && index < 4 && _activeScreenIndex != index) {
      final previousIndex = _activeScreenIndex;
      // 静音之前的活动屏幕
      final oldScreen = _screens[previousIndex];
      if (oldScreen.player != null) {
        oldScreen.player!.setVolume(0);
      }

      _activeScreenIndex = index;
      _windowsLoudness.onStreamChanged();

      // 取消静音新的活动屏幕（使用有效音量，包含音量增强）
      final newScreen = _screens[_activeScreenIndex];
      if (newScreen.player != null) {
        newScreen.player!.setVolume(_getEffectiveVolume());
      }

      ServiceLocator.log.d('MultiScreenProvider: Active screen changed to $index');
      notifyListeners();
    }
  }

  // 启用/禁用分屏模式
  void setMultiScreenMode(bool enabled) {
    _isMultiScreenMode = enabled;
    if (!enabled) {
      // 禁用分屏模式时，停止所有非活动屏幕的播放
      for (int i = 0; i < 4; i++) {
        if (i != _activeScreenIndex) {
          stopScreen(i);
        }
      }
    }
    notifyListeners();
  }

  Future<void> playChannelOnScreen(
    int screenIndex,
    Channel channel, {
    bool skipHistory = false,
  }) {
    if (_disposed || screenIndex < 0 || screenIndex >= _screens.length) {
      return Future.value();
    }
    return _playChannel(screenIndex, _screens[screenIndex], channel,
        skipHistory: skipHistory);
  }

  bool _isCurrent(int index, ScreenPlayerState screen, int request) =>
      !_disposed && identical(_screens[index], screen) &&
      request == screen._playRequest;

  Future<void> _playChannel(
    int index,
    ScreenPlayerState screen,
    Channel channel, {
    required bool skipHistory,
    bool useSoftwareDecoding = false,
  }) async {
    final oldChannel = screen.channel;
    final playUrl = channel.currentUrl;
    final sameChannel = oldChannel != null && _matchesChannel(oldChannel, channel);
    if (!useSoftwareDecoding &&
        screen.isPlaying &&
        sameChannel &&
        oldChannel.currentUrl == playUrl) {
      return;
    }

    final restorePreferredDecoder = !sameChannel &&
        screen.isSoftwareDecoding &&
        _decodingMode != 'software';

    final request = ++screen._playRequest;
    screen._openingRequest = null;
    screen.isPlaying = false;
    screen.isLoading = true;
    screen.error = null;
    screen.channel = channel;
    screen._pendingHistory = !skipHistory || (sameChannel && screen._pendingHistory);
    screen._resetMediaInfo();
    if (index == _activeScreenIndex) {
      _windowsLoudness.onStreamChanged();
    }
    notifyListeners();
    if (!_isCurrent(index, screen, request)) return;
    try {
      final oldPlayer = screen.player;
      if (oldPlayer != null) {
        if (useSoftwareDecoding || restorePreferredDecoder) {
          screen.player = null;
          screen.videoController = null;
          screen.audioTrackOverridden = false;
          await oldPlayer.dispose();
        } else {
          await oldPlayer.stop().timeout(
            const Duration(seconds: 2),
            onTimeout: () {},
          );
        }
      }
      if (!_isCurrent(index, screen, request)) return;
      final resolvedUrl = await _resolveUrl(playUrl);
      if (!_isCurrent(index, screen, request)) return;

      if (StreamReachability.isSocketStreamUrl(resolvedUrl)) {
        final reach = await _probeSocketUrl(resolvedUrl);
        if (!_isCurrent(index, screen, request)) return;
        if (!reach.reachable) {
          ServiceLocator.log.w(
            'MultiScreen[$index]: 流主机不可达 (${reach.elapsedMs}ms): $resolvedUrl -> ${reach.error}',
            tag: 'MultiScreenProvider',
          );
          await _recoverPlayback(
            index,
            screen,
            request,
            '无法连接服务器: ${reach.error ?? "网络不可达"}',
          );
          return;
        }
      }

      final player = screen.player ??
          _createPlayerForScreen(index, useSoftwareDecoding: useSoftwareDecoding);
      _applyVolumeToScreen(index);
      screen._openingRequest = request;
      screen.activeStreamUrl = resolvedUrl;
      screen.seekability.reset(channel: channel, url: resolvedUrl);
      if (screen.audioTrackOverridden) {
        screen.audioTrackOverridden = false;
        try {
          await player.setAudioTrack(AudioTrack.auto());
        } catch (_) {}
        if (!_isCurrent(index, screen, request)) return;
      }
      await StreamReachability.configureMpvDemuxerOptions(player, resolvedUrl);
      if (!_isCurrent(index, screen, request)) return;
      final userAgent =
          ServiceLocator.settings?.userAgent ?? SettingsProvider.defaultUserAgent;
      await player.open(Media(resolvedUrl, httpHeaders: {'User-Agent': userAgent}));
      if (!_isCurrent(index, screen, request)) return;
      unawaited(_refreshScreenMpvSeekability(index, screen, player, request));

      _applyVolumeToScreen(index);
      screen.isLoading = player.state.buffering;
      _recordHistoryIfReady(screen);
      notifyListeners();
    } catch (error) {
      await _recoverPlayback(index, screen, request, error.toString());
    }
  }

  void _listenToScreen(int index, ScreenPlayerState screen, Player player) {
    bool isCurrentPlayer() => identical(screen.player, player) &&
        _isCurrent(index, screen, screen._openingRequest ?? -1);

    player.stream.playing.listen((playing) {
      if (!isCurrentPlayer()) return;
      screen.isPlaying = playing;
      if (playing) _applyVolumeToScreen(index);
      if (index == _activeScreenIndex) {
        _windowsLoudness.syncPlaybackActive();
      }
      _recordHistoryIfReady(screen);
      notifyListeners();
    });
    player.stream.width.listen((width) {
      if (!isCurrentPlayer() || screen.videoWidth == (width ?? 0)) return;
      screen.videoWidth = width ?? 0;
      _recordHistoryIfReady(screen);
      notifyListeners();
    });
    player.stream.height.listen((height) {
      if (!isCurrentPlayer() || screen.videoHeight == (height ?? 0)) return;
      screen.videoHeight = height ?? 0;
      _recordHistoryIfReady(screen);
      notifyListeners();
    });
    player.stream.position.listen((position) {
      if (!isCurrentPlayer()) return;
      final previous = screen.position;
      screen.position = position;
      _recordHistoryIfReady(screen);
      if (index == _activeScreenIndex && position.inSeconds != previous.inSeconds) {
        notifyListeners();
      }
    });
    player.stream.duration.listen((duration) {
      if (!isCurrentPlayer() || duration == screen.duration) return;
      final secondChanged = duration.inSeconds != screen.duration.inSeconds;
      screen.duration = duration;
      final changed = screen.seekability.onDurationChanged(duration);
      if (duration > Duration.zero && screen.seekability.mpvSeekable == null) {
        unawaited(_refreshScreenMpvSeekability(
            index, screen, player, screen._playRequest));
      }
      if (changed ||
          (index == _activeScreenIndex && (!Platform.isWindows || secondChanged))) {
        notifyListeners();
      }
    });
    unawaited(_observeScreenMpvSeekability(screen, player, isCurrentPlayer));
    player.stream.track.listen((track) {
      if (!isCurrentPlayer()) return;
      final nextSelected = track.audio;
      final nextActiveId = AudioTrackSelector.isRealTrack(nextSelected)
          ? nextSelected.id
          : AudioTrackSelector.defaultActiveTrack(screen.audioTracks)?.id;
      if (nextSelected != screen.selectedAudioTrack ||
          nextActiveId != screen.activeAudioTrackId) {
        screen.selectedAudioTrack = nextSelected;
        screen.activeAudioTrackId = nextActiveId;
        notifyListeners();
      }
    });
    player.stream.tracks.listen((tracks) {
      if (!isCurrentPlayer()) return;
      final nextAudioTracks = AudioTrackSelector.realTracks(tracks.audio);
      final tracksChanged =
          AudioTrackSelector.trackListsDiffer(screen.audioTracks, nextAudioTracks);
      screen.audioTracks = nextAudioTracks;

      final nextActiveId = AudioTrackSelector.isRealTrack(screen.selectedAudioTrack) &&
              nextAudioTracks.any((t) => t.id == screen.selectedAudioTrack.id)
          ? screen.selectedAudioTrack.id
          : AudioTrackSelector.defaultActiveTrack(nextAudioTracks)?.id;
      final activeChanged = nextActiveId != screen.activeAudioTrackId;
      screen.activeAudioTrackId = nextActiveId;

      if (!screen.userSelectedAudioTrack && !screen.autoSelectedHealthyAudioTrack) {
        final preferred = AudioTrackSelector.selectPreferredTrack(
          nextAudioTracks,
          currentTrack: screen.selectedAudioTrack,
          activeTrackId: screen.activeAudioTrackId,
        );
        if (preferred != null) {
          screen.autoSelectedHealthyAudioTrack = true;
          ServiceLocator.log.i(
            'MultiScreen[$index]: 检测到异常默认音轨，自动切换到音轨 ${preferred.id} (${AudioTrackSelector.formatTrackDetails(preferred)})',
            tag: 'MultiScreenProvider',
          );
          unawaited(setAudioTrackForScreen(index, preferred, userInitiated: false));
        }
      }

      if (tracksChanged || activeChanged) {
        notifyListeners();
      }
    });
    player.stream.error.listen((error) {
      if (error.isEmpty || !isCurrentPlayer()) return;
      if (StreamReachability.isStaleForeignHostError(
        error,
        screen.activeStreamUrl,
      )) {
        return;
      }
      if (AudioTrackSelector.isAudioDecodeError(error)) {
        if (!screen.userSelectedAudioTrack &&
            !screen.audioDecodeFallbackAttempted) {
          final fallback = AudioTrackSelector.selectFallbackAfterDecodeError(
            screen.audioTracks,
            failedTrackId: screen.activeAudioTrackId,
          );
          if (fallback != null) {
            screen.audioDecodeFallbackAttempted = true;
            screen.autoSelectedHealthyAudioTrack = true;
            unawaited(
              setAudioTrackForScreen(index, fallback, userInitiated: false),
            );
          }
        }
        return;
      }
      unawaited(_recoverPlayback(index, screen, screen._playRequest, error));
    });
    player.stream.buffering.listen((buffering) {
      if (!isCurrentPlayer() || screen.isLoading == buffering) return;
      screen.isLoading = buffering;
      notifyListeners();
    });
  }

  Future<void> _observeScreenMpvSeekability(
    ScreenPlayerState screen,
    Player player,
    bool Function() isCurrentPlayer,
  ) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    try {
      await platform.observeProperty('seekable', (value) async {
        if (!isCurrentPlayer()) return;
        if (screen.seekability.onMpvSeekableChanged(
          StreamSeekabilityDetector.parseMpvBool(value),
        )) {
          notifyListeners();
        }
      });
    } catch (_) {}
    try {
      await platform.observeProperty('partially-seekable', (value) async {
        if (!isCurrentPlayer()) return;
        if (screen.seekability.onMpvPartiallySeekableChanged(
          StreamSeekabilityDetector.parseMpvBool(value),
        )) {
          notifyListeners();
        }
      });
    } catch (_) {}
  }

  Future<void> _refreshScreenMpvSeekability(
    int index,
    ScreenPlayerState screen,
    Player player,
    int request,
  ) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    try {
      final seekableRaw = await platform.getProperty('seekable');
      final partialRaw = await platform.getProperty('partially-seekable');
      if (!_isCurrent(index, screen, request) || !identical(screen.player, player)) {
        return;
      }
      final c1 = screen.seekability.onMpvSeekableChanged(
        StreamSeekabilityDetector.parseMpvBool(seekableRaw),
      );
      final c2 = screen.seekability.onMpvPartiallySeekableChanged(
        StreamSeekabilityDetector.parseMpvBool(partialRaw),
      );
      if (c1 || c2) notifyListeners();
    } catch (_) {}
  }

  void _recordHistoryIfReady(ScreenPlayerState screen) {
    if (!screen._pendingHistory ||
        !screen.isPlaying ||
        (screen.position == Duration.zero &&
            (screen.videoWidth == 0 || screen.videoHeight == 0))) {
      return;
    }
    screen._pendingHistory = false;
    final channel = screen.channel!;
    final id = channel.id;
    if (id != null) {
      unawaited(ServiceLocator.watchHistory.addWatchHistory(id, channel.playlistId));
    }
  }

  Player _createPlayerForScreen(int screenIndex, {required bool useSoftwareDecoding}) {
    final screen = _screens[screenIndex];
    final effectiveSoftware = useSoftwareDecoding || _decodingMode == 'software';

    final bufferSize = switch (_bufferStrength) {
      'fast' => 32 * 1024 * 1024,
      'balanced' => 64 * 1024 * 1024,
      'stable' => 128 * 1024 * 1024,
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

    final createTestPlayer = _createTestPlayer;
    final player = createTestPlayer?.call(effectiveSoftware) ?? Player(
      configuration: PlayerConfiguration(
        bufferSize: bufferSize,
        vo: vo,
      ),
    );
    screen.player = player;

    if (createTestPlayer == null) {
      final hwdecMode = Platform.isWindows
          ? windowsHwdec(_windowsHwdecMode, software: effectiveSoftware)
          : effectiveSoftware
              ? 'no'
              : _windowsHwdecMode;
      screen.videoController = VideoController(
        player,
        configuration: VideoControllerConfiguration(
          hwdec: hwdecMode,
          enableHardwareAcceleration: !effectiveSoftware,
        ),
      );
    }
    screen.isSoftwareDecoding = effectiveSoftware;
    screen.softwareFallbackAttempted = effectiveSoftware;
    _listenToScreen(screenIndex, screen, player);
    unawaited(AudioNormalizer.configurePlayerHeadroom(player));
    return player;
  }

  bool _shouldTrySoftwareFallback(String error, ScreenPlayerState screen) {
    if (_decodingMode == 'software') return false;
    if (!_allowSoftwareFallback) return false;
    if (screen.softwareFallbackAttempted || screen.isSoftwareDecoding) return false;
    final lower = error.toLowerCase();
    return lower.contains('codec') ||
        lower.contains('decoder') ||
        lower.contains('hwdec') ||
        lower.contains('hardware');
  }

  Future<void> _recoverPlayback(
    int index,
    ScreenPlayerState screen,
    int request,
    String error,
  ) async {
    if (!_isCurrent(index, screen, request) ||
        screen._recoveringRequest == request) {
      return;
    }
    screen._recoveringRequest = request;
    final channel = screen.channel;
    if (channel == null) return;

    if (_shouldTrySoftwareFallback(error, screen)) {
      screen.softwareFallbackAttempted = true;
      await _playChannel(index, screen, channel,
          skipHistory: true, useSoftwareDecoding: true);
    } else if (channel.currentSourceIndex + 1 < channel.sourceCount) {
      await _playChannel(
        index,
        screen,
        channel.copyWith(currentSourceIndex: channel.currentSourceIndex + 1),
        skipHistory: true,
        useSoftwareDecoding: screen.player == null && screen.isSoftwareDecoding,
      );
    } else {
      final activePlayer = screen.player;
      final hadOpenStream = screen._openingRequest != null;
      screen._openingRequest = null;
      screen.activeStreamUrl = null;
      screen.error = error;
      screen.isPlaying = false;
      screen.isLoading = false;
      if (hadOpenStream && activePlayer != null) {
        unawaited(activePlayer.stop().catchError((_) {}));
      }
      notifyListeners();
    }
  }
  
  // 应用音量到指定屏幕
  void _applyVolumeToScreen(int screenIndex) {
    final screen = _screens[screenIndex];
    if (screen.player != null) {
      final targetVolume = screenIndex == _activeScreenIndex ? _getEffectiveVolume() : 0.0;
      ServiceLocator.log.d('MultiScreenProvider: _applyVolumeToScreen - screen=$screenIndex, active=$_activeScreenIndex, volume=$targetVolume');
      screen.player!.setVolume(targetVolume);
    }
  }
  
  // 重新应用音量到所有屏幕（用于恢复播放后确保音量正确）
  Future<void> reapplyVolumeToAllScreens() async {
    ServiceLocator.log.d('MultiScreenProvider: reapplyVolumeToAllScreens - activeScreen=$_activeScreenIndex');
    for (int i = 0; i < 4; i++) {
      _applyVolumeToScreen(i);
    }
    // 再次延迟应用，确保播放器完全就绪
    await Future.delayed(const Duration(milliseconds: 200));
    for (int i = 0; i < 4; i++) {
      _applyVolumeToScreen(i);
    }
  }

  void stopScreen(int screenIndex) => clearScreen(screenIndex);

  void clearScreen(int screenIndex) {
    if (_disposed || screenIndex < 0 || screenIndex >= _screens.length) return;
    final screen = _screens[screenIndex];
    _screens[screenIndex] = ScreenPlayerState();
    unawaited(screen.dispose());
    if (screenIndex == _activeScreenIndex) {
      final playing = _screens.indexWhere((candidate) => candidate.isPlaying);
      final next = playing >= 0
          ? playing
          : _screens.indexWhere((candidate) => candidate.channel != null);
      if (next >= 0) {
        setActiveScreen(next);
        return;
      }
      _windowsLoudness.syncPlaybackActive();
    }
    notifyListeners();
  }

  Future<void> clearAllScreens() async {
    if (_disposed) return;
    final oldScreens = List.of(_screens);
    for (var index = 0; index < _screens.length; index++) {
      _screens[index] = ScreenPlayerState();
    }
    _activeScreenIndex = 0;
    _windowsLoudness.syncPlaybackActive();
    notifyListeners();
    await Future.wait(oldScreens.map((screen) => screen.dispose()));
  }

  void pauseAllScreens() {
    for (final screen in _screens) {
      unawaited(screen.dispose(keepChannel: true));
    }
    _windowsLoudness.syncPlaybackActive();
    notifyListeners();
  }

  Future<void> resumeAllScreens({Channel? activeChannel}) async {
    final channels = _screens.map((screen) => screen.channel).toList();
    if (activeChannel != null) channels[_activeScreenIndex] = activeChannel;
    await Future.wait([
      for (var index = 0; index < channels.length; index++)
        if (channels[index] case final Channel channel)
          playChannelOnScreen(index, channel,
              skipHistory: index != _activeScreenIndex || activeChannel == null),
    ]);
  }

  // 检查是否有任何屏幕在播放
  bool get hasAnyChannel {
    return _screens.any((screen) => screen.channel != null);
  }

  // 获取活动屏幕的频道
  Channel? get activeChannel {
    return _screens[_activeScreenIndex].channel;
  }

  // 在默认位置播放频道
  void playChannelAtDefaultPosition(Channel channel, int defaultPosition) {
    final screenIndex = (defaultPosition - 1).clamp(0, 3);
    ServiceLocator.log.d('MultiScreenProvider: playChannelAtDefaultPosition - channel=${channel.name}, position=$defaultPosition, screenIndex=$screenIndex');
    setActiveScreen(screenIndex);
    playChannelOnScreen(screenIndex, channel);
  }

  // 切换到下一个频道（在活动屏幕）
  void playNextOnActiveScreen(List<Channel> channels) =>
      _moveChannel(channels, 1);

  // 切换到上一个频道（在活动屏幕）
  void playPreviousOnActiveScreen(List<Channel> channels) =>
      _moveChannel(channels, -1);

  void _moveChannel(List<Channel> channels, int delta) {
    final current = activeChannel;
    if (current == null) return;
    final index = channels.indexWhere((candidate) => _matchesChannel(current, candidate));
    if (index >= 0) {
      playChannelOnScreen(_activeScreenIndex, channels[(index + delta) % channels.length]);
    }
  }

  bool _matchesChannel(Channel expected, Channel candidate) =>
      expected.playlistId == candidate.playlistId &&
      (expected.id != null
          ? expected.id == candidate.id
          : expected.name == candidate.name && expected.url == candidate.url);

  bool shouldShowProgressBarForScreen(
    ScreenPlayerState screen,
    String progressBarMode,
  ) {
    if (screen.channel == null) return false;
    return screen.seekability.shouldShowProgressBar(progressBarMode);
  }

  bool shouldShowProgressBarForActiveScreen(String progressBarMode) =>
      shouldShowProgressBarForScreen(activeScreen, progressBarMode);

  void seekActiveScreen(Duration position) {
    final screen = activeScreen;
    if (screen.player == null) return;
    screen.player!.seek(position);
  }

  Future<void> togglePlayPauseOnActiveScreen() async {
    final index = _activeScreenIndex;
    final screen = activeScreen;
    final player = screen.player;
    if (player == null) return;
    final request = screen._playRequest;
    await player.playOrPause();
    if (_isCurrent(index, screen, request) && identical(screen.player, player)) {
      screen.isPlaying = player.state.playing;
      notifyListeners();
    }
  }

  void setVolume(double volume) {
    _volume = volume.clamp(0.0, 1.0).toDouble();
    _applyVolumeToActiveScreen();
    notifyListeners();
  }

  Future<void> setAudioTrackForScreen(
    int screenIndex,
    AudioTrack track, {
    bool userInitiated = true,
  }) async {
    if (_disposed || screenIndex < 0 || screenIndex >= _screens.length) return;
    final screen = _screens[screenIndex];
    final player = screen.player;
    if (player == null) return;
    if (userInitiated) {
      screen.userSelectedAudioTrack = true;
      screen.autoSelectedHealthyAudioTrack = false;
    }
    screen.selectedAudioTrack = track;
    screen.audioTrackOverridden = track.id != 'auto';
    screen.activeAudioTrackId = AudioTrackSelector.isRealTrack(track)
        ? track.id
        : AudioTrackSelector.defaultActiveTrack(screen.audioTracks)?.id;
    notifyListeners();
    try {
      await player.setAudioTrack(track);
    } catch (error) {
      ServiceLocator.log.w(
        'MultiScreen[$screenIndex]: Could not switch audio track (${track.id}): $error',
        tag: 'MultiScreenProvider',
      );
    }
  }

  void switchToNextSourceOnActiveScreen() {
    final screen = activeScreen;
    final channel = screen.channel;
    if (channel == null || !channel.hasMultipleSources) return;
    final newIndex = (channel.currentSourceIndex + 1) % channel.sourceCount;
    final nextChannel = channel.copyWith(currentSourceIndex: newIndex);
    playChannelOnScreen(_activeScreenIndex, nextChannel, skipHistory: true);
  }

  void switchToPreviousSourceOnActiveScreen() {
    final screen = activeScreen;
    final channel = screen.channel;
    if (channel == null || !channel.hasMultipleSources) return;
    final newIndex =
        (channel.currentSourceIndex - 1 + channel.sourceCount) %
            channel.sourceCount;
    final prevChannel = channel.copyWith(currentSourceIndex: newIndex);
    playChannelOnScreen(_activeScreenIndex, prevChannel, skipHistory: true);
  }

  @override
  void dispose() {
    _disposed = true;
    _windowsLoudness.dispose();
    for (final screen in _screens) {
      unawaited(screen.dispose());
    }
    super.dispose();
  }
}
