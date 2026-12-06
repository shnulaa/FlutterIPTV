import 'package:flutter/services.dart';
import 'platform_detector.dart';
import '../services/epg_service.dart';
import '../../features/favorites/providers/favorites_provider.dart';
import '../../features/channels/providers/channel_provider.dart';
import '../../features/settings/providers/settings_provider.dart';
import '../services/service_locator.dart';

/// Service to launch native Android player via MethodChannel
class NativePlayerChannel {
  static const _channel = MethodChannel('com.flutteriptv/native_player');
  static bool _initialized = false;
  static Function? _onPlayerClosedCallback;
  static Function? _onMultiScreenClosedCallback;
  static int _playerSessionSeq = 0;
  static int _activePlayerSessionId = 0;
  static FavoritesProvider? _favoritesProvider;
  static ChannelProvider? _channelProvider;
  static SettingsProvider? _settingsProvider;

  /// Set providers for favorite functionality
  static void setProviders(
      FavoritesProvider favoritesProvider, ChannelProvider channelProvider,
      [SettingsProvider? settingsProvider]) {
    _favoritesProvider = favoritesProvider;
    _channelProvider = channelProvider;
    _settingsProvider = settingsProvider;
  }

  /// Initialize the channel
  static void init() {
    if (_initialized) return;
    _initialized = true;

    // Listen for player closed event from native
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onPlayerClosed') {
        final closedSessionId = call.arguments is Map
            ? (call.arguments['sessionId'] as num?)?.toInt()
            : null;
        ServiceLocator.log.d(
            'NativePlayerChannel: Player closed from native (sessionId=$closedSessionId, active=$_activePlayerSessionId)');
        // Ignore stale close callbacks from an older session (e.g. DLNA switching episodes rapidly)
        if (closedSessionId != null &&
            _activePlayerSessionId > 0 &&
            closedSessionId != _activePlayerSessionId) {
          return null;
        }
        // 保存单频道播放状态
        _saveSingleChannelState(call.arguments);
        final callback = _onPlayerClosedCallback;
        _onPlayerClosedCallback = null;
        callback?.call();
      } else if (call.method == 'onMultiScreenClosed') {
        ServiceLocator.log.d('NativePlayerChannel: Multi-screen closed from native');
        // 保存分屏状态
        _saveMultiScreenState(call.arguments);
        _onMultiScreenClosedCallback?.call();
        _onMultiScreenClosedCallback = null;
      } else if (call.method == 'getEpgInfo') {
        // Native player requests EPG info for a channel
        final channelName = call.arguments['channelName'] as String?;
        final epgId = call.arguments['epgId'] as String?;
        return _getEpgInfo(epgId, channelName);
      } else if (call.method == 'toggleFavorite') {
        // Native player requests to toggle favorite
        final channelIndex = call.arguments['channelIndex'] as int?;
        return _toggleFavorite(channelIndex);
      } else if (call.method == 'isFavorite') {
        // Native player requests to check if channel is favorite
        final channelIndex = call.arguments['channelIndex'] as int?;
        return _isFavorite(channelIndex);
      } else if (call.method == 'addWatchHistory') {
        // Native player requests to add watch history
        final channelIndex = call.arguments['channelIndex'] as int?;
        return _addWatchHistory(channelIndex);
      } else if (call.method == 'getFavoriteIndexes') {
        return _getFavoriteIndexes();
      }
    });
  }

  static List<int> _getFavoriteIndexes() {
    if (_favoritesProvider == null || _channelProvider == null) return const [];
    final channels = _channelProvider!.allChannels;
    final result = <int>[];
    for (int i = 0; i < channels.length; i++) {
      final id = channels[i].id;
      if (id != null && _favoritesProvider!.isFavorite(id)) {
        result.add(i);
      }
    }
    return result;
  }

  /// Resolves built-in local fallback logo asset paths (`assets/icons/img/*.webp`) for each channel
  /// so native Android TV multi-screen selector can render crisp logos instantly even when M3U logoUrl is empty or unreachable.
  static List<String> _resolveFallbackLogos(
    List<String>? urls,
    List<String>? names,
    List<String>? explicitFallbackLogos,
  ) {
    if (explicitFallbackLogos != null && explicitFallbackLogos.isNotEmpty) {
      return explicitFallbackLogos;
    }
    if (_channelProvider == null) return const [];
    final allChannels = _channelProvider!.allChannels;
    if (allChannels.isEmpty) return const [];

    String resolveChannelFallback(String name, String? dbFallback) {
      if (dbFallback != null && dbFallback.isNotEmpty) return dbFallback;
      try {
        return ServiceLocator.channelLogo.findCachedLogoUrl(name) ?? '';
      } catch (_) {
        return '';
      }
    }

    if (urls != null && urls.length == allChannels.length) {
      return allChannels
          .map((c) => resolveChannelFallback(c.name, c.fallbackLogoUrl))
          .toList();
    }
    if (names != null && names.isNotEmpty) {
      final byName = <String, String>{};
      for (final c in allChannels) {
        final fb = c.fallbackLogoUrl;
        if (fb != null && fb.isNotEmpty) {
          byName.putIfAbsent(c.name, () => fb);
        }
      }
      return names
          .map((n) => resolveChannelFallback(n, byName[n]))
          .toList();
    }
    return const [];
  }

  static Map<String, dynamic>? _getEpgInfo(String? epgId, String? channelName) {
    final epgService = EpgService();
    final currentProgram = epgService.getCurrentProgram(epgId, channelName);
    final nextProgram = epgService.getNextProgram(epgId, channelName);

    if (currentProgram == null && nextProgram == null) return null;

    return {
      'currentTitle': currentProgram?.title,
      'currentRemaining': currentProgram?.remainingMinutes,
      'nextTitle': nextProgram?.title,
    };
  }

  static Future<bool?> _toggleFavorite(int? channelIndex) async {
    if (channelIndex == null ||
        _favoritesProvider == null ||
        _channelProvider == null) {
      ServiceLocator.log.d(
          'NativePlayerChannel: toggleFavorite - invalid params: index=$channelIndex, favProv=${_favoritesProvider != null}, chanProv=${_channelProvider != null}');
      return null;
    }

    final channels = _channelProvider!.allChannels;
    if (channelIndex < 0 || channelIndex >= channels.length) {
      ServiceLocator.log.d(
          'NativePlayerChannel: toggleFavorite - invalid index: $channelIndex, channels=${channels.length}');
      return null;
    }

    final channel = channels[channelIndex];
    ServiceLocator.log.d(
        'NativePlayerChannel: toggleFavorite - channel: ${channel.name}, id: ${channel.id}');

    if (channel.id == null) {
      ServiceLocator.log.d('NativePlayerChannel: toggleFavorite - channel has no id');
      return null;
    }

    // Check current favorite status before toggle
    final wasFavorite = _favoritesProvider!.isFavorite(channel.id!);
    ServiceLocator.log.d(
        'NativePlayerChannel: toggleFavorite - wasFavorite: $wasFavorite');

    // Toggle favorite
    final success = await _favoritesProvider!.toggleFavorite(channel);
    ServiceLocator.log.d('NativePlayerChannel: toggleFavorite - success: $success');

    if (!success) {
      return null;
    }

    // Return the new favorite status (opposite of what it was)
    final isFavoriteNow = !wasFavorite;
    ServiceLocator.log.d(
        'NativePlayerChannel: toggleFavorite - isFavoriteNow: $isFavoriteNow');
    return isFavoriteNow;
  }

  static bool _isFavorite(int? channelIndex) {
    if (channelIndex == null ||
        _favoritesProvider == null ||
        _channelProvider == null) {
      ServiceLocator.log.d(
          'NativePlayerChannel: isFavorite - invalid params: index=$channelIndex, favProv=${_favoritesProvider != null}, chanProv=${_channelProvider != null}');
      return false;
    }

    final channels = _channelProvider!.allChannels;
    if (channelIndex < 0 || channelIndex >= channels.length) {
      ServiceLocator.log.d(
          'NativePlayerChannel: isFavorite - invalid index: $channelIndex, channels=${channels.length}');
      return false;
    }

    final channel = channels[channelIndex];
    if (channel.id == null) {
      ServiceLocator.log.d('NativePlayerChannel: isFavorite - channel has no id');
      return false;
    }

    final isFav = _favoritesProvider!.isFavorite(channel.id!);
    ServiceLocator.log.d(
        'NativePlayerChannel: isFavorite - channel: ${channel.name}, isFavorite: $isFav');
    return isFav;
  }

  /// Add watch history for a channel (called from native player)
  static Future<bool> _addWatchHistory(int? channelIndex) async {
    if (channelIndex == null || _channelProvider == null) {
      ServiceLocator.log.d(
          'NativePlayerChannel: addWatchHistory - invalid params: index=$channelIndex, chanProv=${_channelProvider != null}');
      return false;
    }

    final channels = _channelProvider!.allChannels;
    if (channelIndex < 0 || channelIndex >= channels.length) {
      ServiceLocator.log.d(
          'NativePlayerChannel: addWatchHistory - invalid index: $channelIndex, channels=${channels.length}');
      return false;
    }

    final channel = channels[channelIndex];
    if (channel.id == null || channel.playlistId == null) {
      ServiceLocator.log.d(
          'NativePlayerChannel: addWatchHistory - channel has no id or playlistId: ${channel.name}');
      return false;
    }

    try {
      await ServiceLocator.watchHistory.addWatchHistory(channel.id!, channel.playlistId!);
      ServiceLocator.log.d(
          'NativePlayerChannel: addWatchHistory - success for channel: ${channel.name}');
      return true;
    } catch (e) {
      ServiceLocator.log.e(
          'NativePlayerChannel: addWatchHistory - error: $e');
      return false;
    }
  }

  /// 保存分屏状态
  static void _saveMultiScreenState(dynamic arguments) {
    if (_settingsProvider == null || _channelProvider == null) {
      ServiceLocator.log.d(
          'NativePlayerChannel: _saveMultiScreenState - providers not set');
      return;
    }

    if (arguments == null) {
      ServiceLocator.log.d('NativePlayerChannel: _saveMultiScreenState - no arguments');
      return;
    }

    try {
      final Map<dynamic, dynamic> args = arguments as Map<dynamic, dynamic>;
      final List<dynamic>? screenStates =
          args['screenStates'] as List<dynamic>?;
      final List<dynamic>? rawSourceIndexes =
          args['sourceIndexes'] as List<dynamic>?;
      final int activeIndex = args['activeIndex'] as int? ?? 0;

      if (screenStates == null) {
        ServiceLocator.log.d(
            'NativePlayerChannel: _saveMultiScreenState - no screenStates');
        return;
      }

      // 将频道索引转换为频道ID（使用全量频道列表避免分页越界）
      final channels = _channelProvider!.allChannels;
      final List<int?> channelIds = [];
      final List<int> sourceIndexes = [];

      for (int i = 0; i < screenStates.length; i++) {
        final state = screenStates[i];
        if (state == null) {
          channelIds.add(null);
          sourceIndexes.add(0);
        } else {
          final channelIndex = state as int;
          if (channelIndex >= 0 && channelIndex < channels.length) {
            channelIds.add(channels[channelIndex].id);
            final srcIdx =
                (rawSourceIndexes != null && i < rawSourceIndexes.length)
                    ? (rawSourceIndexes[i] as int? ?? 0)
                    : 0;
            sourceIndexes.add(srcIdx < 0 ? 0 : srcIdx);
          } else {
            channelIds.add(null);
            sourceIndexes.add(0);
          }
        }
      }

      ServiceLocator.log.d(
          'NativePlayerChannel: _saveMultiScreenState - channelIds: $channelIds, sourceIndexes: $sourceIndexes, activeIndex: $activeIndex');

      // 保存分屏状态（含源索引）
      _settingsProvider!.saveLastMultiScreen(
        channelIds,
        activeIndex,
        sourceIndexes: sourceIndexes,
      );
    } catch (e) {
      ServiceLocator.log.d('NativePlayerChannel: _saveMultiScreenState error: $e');
    }
  }

  /// 保存单频道播放状态
  static void _saveSingleChannelState(dynamic arguments) {
    if (_settingsProvider == null || _channelProvider == null) {
      ServiceLocator.log.d(
          'NativePlayerChannel: _saveSingleChannelState - providers not set');
      return;
    }

    try {
      int? channelIndex;
      bool skipSave = false;

      if (arguments != null && arguments is Map) {
        channelIndex = arguments['channelIndex'] as int?;
        skipSave = arguments['skipSave'] as bool? ?? false;
      }

      // 如果是从分屏退出到单频道播放的，不覆盖分屏状态
      if (skipSave) {
        ServiceLocator.log.d(
            'NativePlayerChannel: _saveSingleChannelState - skipSave=true, keeping multi-screen state');
        return;
      }

      if (channelIndex == null || channelIndex < 0) {
        ServiceLocator.log.d(
            'NativePlayerChannel: _saveSingleChannelState - no valid channelIndex');
        return;
      }

      final channels = _channelProvider!.allChannels;
      if (channelIndex >= channels.length) {
        ServiceLocator.log.d(
            'NativePlayerChannel: _saveSingleChannelState - channelIndex out of range');
        return;
      }

      final channelId = channels[channelIndex].id;
      ServiceLocator.log.d(
          'NativePlayerChannel: _saveSingleChannelState - channelIndex: $channelIndex, channelId: $channelId');

      if (channelId != null) {
        // 保存单频道播放状态
        _settingsProvider!.saveLastSingleChannel(channelId);
      }
    } catch (e) {
      ServiceLocator.log.d('NativePlayerChannel: _saveSingleChannelState error: $e');
    }
  }

  /// Check if native player is available (Android TV only)
  static Future<bool> isAvailable() async {
    if (!PlatformDetector.isAndroid) return false;

    try {
      final result =
          await _channel.invokeMethod<bool>('isNativePlayerAvailable');
      return result ?? false;
    } catch (e) {
      ServiceLocator.log.d('NativePlayerChannel: isAvailable error: $e');
      return false;
    }
  }

  /// Launch native player with given URL, channel name, and optional channel list for switching
  /// Returns true if launched successfully
  static Future<bool> launchPlayer({
    required String url,
    String name = '',
    int index = 0,
    List<String>? urls,
    List<String>? names,
    List<String>? groups,
    List<List<String>>? sources, // 每个频道的所有源
    List<String>? logos, // 每个频道的台标URL
    List<String>? fallbackLogos, // 每个频道的内置本地备用台标路径
    List<String>? epgIds, // 每个频道的EPG ID
    List<bool>? isSeekable, // 每个频道是否可拖动（点播/回放）
    bool isDlnaMode = false,
    String bufferStrength = 'fast',
    bool showFps = true,
    bool showClock = true,
    bool showNetworkSpeed = true,
    bool showVideoInfo = true,
    String progressBarMode = 'auto', // 进度条显示模式：auto, always, never
    int seekStepSeconds = 10, // 快进/快退跨度（秒）
    bool showChannelName = false, // 多屏播放是否显示频道名称
    String? userAgent, // User-Agent for HTTP requests
    bool showUserAgent = false, // 是否在播放器OSD显示User-Agent
    int volumeBoostDb = 0, // 音量增益 (dB)
    String decodingMode = 'auto', // 解码模式：auto, hardware, software
    bool allowSoftwareFallback = true, // 是否允许软解回退
    int initialSourceIndex = 0, // 初始源索引
    Function? onClosed,
  }) async {
    try {
      init(); // Ensure initialized
      final sessionId = ++_playerSessionSeq;
      _activePlayerSessionId = sessionId;
      _onPlayerClosedCallback = onClosed;

      final favoriteIndexes = isDlnaMode ? const <int>[] : _getFavoriteIndexes();
      final resolvedFallbackLogos = isDlnaMode
          ? const <String>[]
          : _resolveFallbackLogos(urls, names, fallbackLogos);

      ServiceLocator.log.d(
          'NativePlayerChannel: launching player with url=$url, name=$name, index=$index, channels=${urls?.length ?? 0}, favorites=${favoriteIndexes.length}, isDlna=$isDlnaMode, buffer=$bufferStrength, volumeBoost=$volumeBoostDb, decodingMode=$decodingMode, allowSoftwareFallback=$allowSoftwareFallback, progressBarMode=$progressBarMode, seekStepSeconds=$seekStepSeconds, showChannelName=$showChannelName, userAgent=$userAgent, showUserAgent=$showUserAgent');
      final result = await _channel.invokeMethod<bool>('launchPlayer', {
        'url': url,
        'name': name,
        'index': index,
        'urls': urls,
        'names': names,
        'groups': groups,
        'sources': sources, // 传递每个频道的所有源
        'logos': logos, // 传递每个频道的台标URL
        'fallbackLogos': resolvedFallbackLogos, // 传递内置本地备用台标路径
        'epgIds': epgIds, // 传递每个频道的EPG ID
        'isSeekable': isSeekable, // 传递每个频道是否可拖动
        'favoriteIndexes': favoriteIndexes, // 传递收藏频道索引（用于在播放器分类栏置顶显示）
        'isDlnaMode': isDlnaMode,
        'bufferStrength': bufferStrength,
        'showFps': showFps,
        'showClock': showClock,
        'showNetworkSpeed': showNetworkSpeed,
        'showVideoInfo': showVideoInfo,
        'progressBarMode': progressBarMode, // 传递进度条显示模式
        'seekStepSeconds': seekStepSeconds, // 传递快进/快退跨度
        'showChannelName': showChannelName, // 传递多屏频道名称显示设置
        'userAgent': userAgent, // 传递 User-Agent
        'showUserAgent': showUserAgent, // 传递是否显示User-Agent
        'volumeBoostDb': volumeBoostDb, // 传递音量增益
        'decodingMode': decodingMode, // 传递解码模式
        'allowSoftwareFallback': allowSoftwareFallback, // 传递软解回退开关
        'initialSourceIndex': initialSourceIndex, // 传递初始源索引
        'sessionId': sessionId, // 会话ID，避免快速切剧时旧回调误杀新会话
      });
      ServiceLocator.log.d('NativePlayerChannel: launch result=$result');
      return result ?? false;
    } catch (e) {
      ServiceLocator.log.d('NativePlayerChannel: launchPlayer error: $e');
      _onPlayerClosedCallback = null;
      return false;
    }
  }

  /// Close the native player
  static Future<void> closePlayer() async {
    try {
      await _channel.invokeMethod('closePlayer');
    } catch (e) {
      ServiceLocator.log.d('NativePlayerChannel: closePlayer error: $e');
    }
  }

  /// Pause the native player (for DLNA control)
  static Future<void> pause() async {
    try {
      await _channel.invokeMethod('pause');
    } catch (e) {
      ServiceLocator.log.d('NativePlayerChannel: pause error: $e');
    }
  }

  /// Resume/play the native player (for DLNA control)
  static Future<void> play() async {
    try {
      await _channel.invokeMethod('play');
    } catch (e) {
      ServiceLocator.log.d('NativePlayerChannel: play error: $e');
    }
  }

  /// Seek to position in milliseconds (for DLNA control)
  static Future<void> seekTo(int positionMs) async {
    try {
      await _channel.invokeMethod('seekTo', {'position': positionMs});
    } catch (e) {
      ServiceLocator.log.d('NativePlayerChannel: seekTo error: $e');
    }
  }

  /// Set volume (0-100) (for DLNA control)
  static Future<void> setVolume(int volume) async {
    try {
      await _channel.invokeMethod('setVolume', {'volume': volume});
    } catch (e) {
      ServiceLocator.log.d('NativePlayerChannel: setVolume error: $e');
    }
  }

  /// Set mute state (for DLNA RenderingControl SetMute)
  static Future<void> setMute(bool muted) async {
    try {
      await _channel.invokeMethod('setMute', {'muted': muted});
    } catch (e) {
      ServiceLocator.log.d('NativePlayerChannel: setMute error: $e');
    }
  }

  /// Get current playback state from native player
  static Future<Map<String, dynamic>?> getPlaybackState() async {
    try {
      final result = await _channel.invokeMethod<Map>('getPlaybackState');
      if (result != null) {
        return Map<String, dynamic>.from(result);
      }
    } catch (e) {
      ServiceLocator.log.d('NativePlayerChannel: getPlaybackState error: $e');
    }
    return null;
  }

  /// Launch native multi-screen player (TV only)
  /// Returns true if launched successfully
  static Future<bool> launchMultiScreen({
    required List<String> urls,
    required List<String> names,
    required List<String> groups,
    List<List<String>>? sources,
    List<String>? logos,
    List<String>? fallbackLogos,
    int initialChannelIndex = 0,
    int volumeBoostDb = 0,
    int defaultScreenPosition = 1, // 1-4 对应四个屏幕位置
    int restoreActiveIndex = -1, // 恢复时的活动屏幕索引
    List<int?>? restoreScreenChannels, // 恢复时每个屏幕的频道索引
    List<int>? restoreScreenSourceIndexes, // 恢复时每个屏幕的源索引
    bool showChannelName = false, // 是否显示频道名称
    String? userAgent, // User-Agent for HTTP requests
    String bufferStrength = 'fast', // 缓冲强度
    String decodingMode = 'auto', // 解码模式
    bool allowSoftwareFallback = true, // 是否允许软解回退
    Function? onClosed,
  }) async {
    try {
      init(); // Ensure initialized
      _onMultiScreenClosedCallback = onClosed;

      final favoriteIndexes = _getFavoriteIndexes();
      final resolvedFallbackLogos = _resolveFallbackLogos(urls, names, fallbackLogos);

      ServiceLocator.log.d(
          'NativePlayerChannel: launching multi-screen with ${urls.length} channels, favorites=${favoriteIndexes.length}, initial=$initialChannelIndex, volumeBoost=$volumeBoostDb, defaultScreen=$defaultScreenPosition, restoreActive=$restoreActiveIndex, restoreChannels=$restoreScreenChannels, restoreSources=$restoreScreenSourceIndexes, buffer=$bufferStrength, decodingMode=$decodingMode, showChannelName=$showChannelName, userAgent=$userAgent');
      final result = await _channel.invokeMethod<bool>('launchMultiScreen', {
        'urls': urls,
        'names': names,
        'groups': groups,
        'sources': sources,
        'logos': logos,
        'fallbackLogos': resolvedFallbackLogos,
        'favoriteIndexes': favoriteIndexes,
        'initialChannelIndex': initialChannelIndex,
        'volumeBoostDb': volumeBoostDb,
        'defaultScreenPosition': defaultScreenPosition,
        'restoreActiveIndex': restoreActiveIndex,
        'restoreScreenChannels': restoreScreenChannels,
        'restoreScreenSourceIndexes': restoreScreenSourceIndexes,
        'showChannelName': showChannelName,
        'userAgent': userAgent, // 传递 User-Agent
        'bufferStrength': bufferStrength,
        'decodingMode': decodingMode,
        'allowSoftwareFallback': allowSoftwareFallback,
      });
      ServiceLocator.log.d('NativePlayerChannel: multi-screen launch result=$result');
      return result ?? false;
    } catch (e) {
      ServiceLocator.log.d('NativePlayerChannel: launchMultiScreen error: $e');
      _onMultiScreenClosedCallback = null;
      return false;
    }
  }

  /// Close the native multi-screen player
  static Future<void> closeMultiScreen() async {
    try {
      await _channel.invokeMethod('closeMultiScreen');
    } catch (e) {
      ServiceLocator.log.d('NativePlayerChannel: closeMultiScreen error: $e');
    }
  }
}
