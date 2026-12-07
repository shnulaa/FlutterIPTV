import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'dart:math' as math;

import '../../../core/models/channel.dart';
import '../../../core/services/service_locator.dart';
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
  int _playRequest = 0;
  int? _openingRequest;
  int? _recoveringRequest;
  
  // 视频信息
  int videoWidth = 0;
  int videoHeight = 0;
  int bitrate = 0;
  double fps = 0;
  double networkSpeed = 0;
  
  ScreenPlayerState();
  
  Future<void> dispose({bool keepChannel = false}) async {
    _playRequest++;
    _openingRequest = null;
    final oldPlayer = player;
    player = null;
    videoController = null;
    if (!keepChannel) channel = null;
    isPlaying = false;
    isLoading = false;
    if (oldPlayer == null) return;
    try {
      await oldPlayer.dispose();
    } catch (error) {
      ServiceLocator.log.w('Could not release split-screen player: $error');
    }
  }
}

class MultiScreenProvider extends ChangeNotifier {
  MultiScreenProvider({Future<String> Function(String url)? resolveUrl})
      : _resolveUrl = resolveUrl ?? _resolveStreamUrl;

  final Future<String> Function(String url) _resolveUrl;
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

  List<ScreenPlayerState> get screens => _screens;
  int get activeScreenIndex => _activeScreenIndex;
  bool get isMultiScreenMode => _isMultiScreenMode;
  double get volume => _volume;
  ScreenPlayerState get activeScreen => _screens[_activeScreenIndex];

  // 获取指定屏幕的状态
  ScreenPlayerState getScreen(int index) {
    if (index >= 0 && index < 4) {
      return _screens[index];
    }
    return _screens[0];
  }
  
  // 设置音量和音量增强
  void setVolumeSettings(double volume, int volumeBoostDb) {
    _volume = volume;
    _volumeBoostDb = volumeBoostDb;
    _applyVolumeToActiveScreen();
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
  
  // 计算有效音量（包含增强）
  double _getEffectiveVolume() {
    if (_volumeBoostDb == 0) {
      return _volume * 100;
    }
    // 将 dB 转换为线性增益
    final boostFactor = math.pow(10, _volumeBoostDb / 20);
    return (_volume * boostFactor * 100).clamp(0, 200);
  }
  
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
      // 静音之前的活动屏幕
      final oldScreen = _screens[_activeScreenIndex];
      if (oldScreen.player != null) {
        oldScreen.player!.setVolume(0);
      }
      
      _activeScreenIndex = index;
      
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
    if (!useSoftwareDecoding && screen.isPlaying && oldChannel != null &&
        oldChannel.id == channel.id && oldChannel.currentUrl == playUrl) return;

    final request = ++screen._playRequest;
    screen._openingRequest = null;
    screen.isPlaying = false;
    screen.isLoading = true;
    screen.error = null;
    screen.channel = channel;
    screen.position = Duration.zero;
    screen.duration = Duration.zero;
    notifyListeners();
    if (!_isCurrent(index, screen, request)) return;
    final id = channel.id;
    if (!skipHistory && id != null) {
      unawaited(ServiceLocator.watchHistory.addWatchHistory(id, channel.playlistId));
    }

    try {
      final oldPlayer = screen.player;
      if (oldPlayer != null) {
        if (useSoftwareDecoding) {
          screen.isSoftwareDecoding = true;
          screen.player = null;
          screen.videoController = null;
          await oldPlayer.dispose();
        } else {
          await oldPlayer.stop();
        }
      }
      if (!_isCurrent(index, screen, request)) return;
      final resolvedUrl = await _resolveUrl(playUrl);
      if (!_isCurrent(index, screen, request)) return;

      final player = screen.player ??
          _createPlayerForScreen(index, useSoftwareDecoding: useSoftwareDecoding);
      _applyVolumeToScreen(index);
      screen._openingRequest = request;
      final userAgent =
          ServiceLocator.settings?.userAgent ?? SettingsProvider.defaultUserAgent;
      await player.open(Media(resolvedUrl, httpHeaders: {'User-Agent': userAgent}));
      if (!_isCurrent(index, screen, request)) return;

      _applyVolumeToScreen(index);
      screen.isLoading = player.state.buffering;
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
      notifyListeners();
    });
    player.stream.width.listen((width) {
      if (!isCurrentPlayer() || screen.videoWidth == (width ?? 0)) return;
      screen.videoWidth = width ?? 0;
      notifyListeners();
    });
    player.stream.height.listen((height) {
      if (!isCurrentPlayer() || screen.videoHeight == (height ?? 0)) return;
      screen.videoHeight = height ?? 0;
      notifyListeners();
    });
    player.stream.position.listen((position) {
      if (!isCurrentPlayer()) return;
      final previous = screen.position;
      screen.position = position;
      if (index == _activeScreenIndex && position.inSeconds != previous.inSeconds) {
        notifyListeners();
      }
    });
    player.stream.duration.listen((duration) {
      if (!isCurrentPlayer()) return;
      screen.duration = duration;
      if (index == _activeScreenIndex) notifyListeners();
    });
    player.stream.error.listen((error) {
      if (error.isEmpty || !isCurrentPlayer()) return;
      unawaited(_recoverPlayback(index, screen, screen._playRequest, error));
    });
    player.stream.buffering.listen((buffering) {
      if (!isCurrentPlayer() || screen.isLoading == buffering) return;
      screen.isLoading = buffering;
      notifyListeners();
    });
  }

  Player _createPlayerForScreen(int screenIndex, {required bool useSoftwareDecoding}) {
    final screen = _screens[screenIndex];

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

    final player = Player(
      configuration: PlayerConfiguration(
        bufferSize: bufferSize,
        vo: vo,
      ),
    );
    screen.player = player;

    final effectiveSoftware = useSoftwareDecoding || _decodingMode == 'software';
    String? hwdecMode;
    if (effectiveSoftware) {
      hwdecMode = 'no';
    } else {
      switch (_windowsHwdecMode) {
        case 'auto-copy':
          hwdecMode = 'auto-copy';
          break;
        case 'd3d11va':
          hwdecMode = 'd3d11va';
          break;
        case 'dxva2':
          hwdecMode = 'dxva2';
          break;
        case 'auto-safe':
        default:
          hwdecMode = 'auto-safe';
          break;
      }
    }

    screen.videoController = VideoController(
      player,
      configuration: VideoControllerConfiguration(
        hwdec: hwdecMode,
        enableHardwareAcceleration: !effectiveSoftware,
      ),
    );
    screen.isSoftwareDecoding = effectiveSoftware;
    screen.softwareFallbackAttempted = effectiveSoftware;
    _listenToScreen(screenIndex, screen, player);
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
        screen._recoveringRequest == request) return;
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
      screen.error = error;
      screen.isLoading = false;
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
    notifyListeners();
  }

  Future<void> clearAllScreens() async {
    if (_disposed) return;
    final oldScreens = List.of(_screens);
    for (var index = 0; index < _screens.length; index++) {
      _screens[index] = ScreenPlayerState();
    }
    _activeScreenIndex = 0;
    notifyListeners();
    await Future.wait(oldScreens.map((screen) => screen.dispose()));
  }

  void pauseAllScreens() {
    for (final screen in _screens) {
      unawaited(screen.dispose(keepChannel: true));
    }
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
  void playNextOnActiveScreen(List<Channel> channels) {
    final currentChannel = _screens[_activeScreenIndex].channel;
    if (currentChannel == null || channels.isEmpty) return;
    
    // 使用 id 或 name 进行比较，而不是 url（因为同一频道可能有多个源）
    final currentIndex = channels.indexWhere((c) => c.id == currentChannel.id || c.name == currentChannel.name);
    if (currentIndex == -1) return;
    
    final nextIndex = (currentIndex + 1) % channels.length;
    playChannelOnScreen(_activeScreenIndex, channels[nextIndex]);
  }

  // 切换到上一个频道（在活动屏幕）
  void playPreviousOnActiveScreen(List<Channel> channels) {
    final currentChannel = _screens[_activeScreenIndex].channel;
    if (currentChannel == null || channels.isEmpty) return;
    
    // 使用 id 或 name 进行比较，而不是 url（因为同一频道可能有多个源）
    final currentIndex = channels.indexWhere((c) => c.id == currentChannel.id || c.name == currentChannel.name);
    if (currentIndex == -1) return;
    
    final prevIndex = (currentIndex - 1 + channels.length) % channels.length;
    playChannelOnScreen(_activeScreenIndex, channels[prevIndex]);
  }

  bool shouldShowProgressBarForActiveScreen(String progressBarMode) {
    final screen = activeScreen;
    final durationSeconds = screen.duration.inSeconds;
    if (progressBarMode == 'never') return false;
    if (progressBarMode == 'always') return durationSeconds > 0;
    return screen.channel?.isSeekable == true &&
        durationSeconds > 0 &&
        durationSeconds <= 86400;
  }

  void seekActiveScreen(Duration position) {
    final screen = activeScreen;
    if (screen.player == null) return;
    screen.player!.seek(position);
  }

  Future<void> togglePlayPauseOnActiveScreen() async {
    final screen = activeScreen;
    final player = screen.player;
    if (player == null) return;
    if (screen.isPlaying) {
      await player.pause();
      screen.isPlaying = false;
    } else {
      await player.play();
      screen.isPlaying = true;
    }
    notifyListeners();
  }

  void setVolume(double volume) {
    _volume = volume.clamp(0.0, 1.0).toDouble();
    _applyVolumeToActiveScreen();
    notifyListeners();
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
    for (final screen in _screens) {
      unawaited(screen.dispose());
    }
    super.dispose();
  }
}
