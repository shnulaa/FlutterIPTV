import 'dart:async';
import 'package:flutter/foundation.dart';
import '../../../core/services/dlna_service.dart';
import '../../../core/services/service_locator.dart';

/// DLNA 服务状态管理
class DlnaProvider extends ChangeNotifier {
  final DlnaService _dlnaService = DlnaService();
  static const String _keyDlnaEnabled = 'dlna_enabled';
  static const List<int> _autoStartRetryDelaysSec = [3, 6, 10];

  bool _isEnabled = false;
  bool _isRunning = false;
  bool _isActiveSession = false; // 是否有活跃的 DLNA 投屏会话
  String? _pendingUrl;
  String? _pendingTitle;
  Timer? _autoStartRetryTimer;
  int _autoStartRetryCount = 0;
  bool _isDisposed = false;

  bool get isEnabled => _isEnabled;
  bool get isRunning => _isRunning;
  bool get isActiveSession => _isActiveSession; // 是否正在 DLNA 投屏
  String get deviceName => _dlnaService.deviceName;
  String? get localIp => _dlnaService.localIp;
  int get httpPort => _dlnaService.httpPort;
  String? get pendingUrl => _pendingUrl;
  String? get pendingTitle => _pendingTitle;

  // 播放回调（由外部设置）
  Function(String url, String? title)? onPlayRequested;
  Function()? onResumeRequested;
  Function()? onPauseRequested;
  Function()? onStopRequested;
  Function(Duration position)? onSeekRequested;
  Function(int volume)? onVolumeRequested;
  Function(bool muted)? onMuteRequested;
  Function()? onSessionEnded;

  DlnaProvider() {
    _setupCallbacks();
    // 后台异步启动 DLNA 服务
    Future.microtask(() => _autoStart());
  }

  /// 自动启动 DLNA 服务（如果之前启用过；电视开机网络未就绪时自动重试）
  Future<void> _autoStart() async {
    if (_isDisposed) return;
    try {
      final prefs = ServiceLocator.prefs;
      final wasEnabled = prefs.getBool(_keyDlnaEnabled) ?? false;
      ServiceLocator.log
          .d('检查自动启动状态 - wasEnabled=$wasEnabled', tag: 'DLNA');

      if (!wasEnabled) return;

      final success = await setEnabled(true);
      ServiceLocator.log.d('自动启动${success ? '成功' : '失败'}', tag: 'DLNA');

      if (!success &&
          !_isDisposed &&
          _autoStartRetryCount < _autoStartRetryDelaysSec.length) {
        final delaySec = _autoStartRetryDelaysSec[_autoStartRetryCount++];
        ServiceLocator.log.d(
          '网络可能尚未就绪，${delaySec}s 后第 $_autoStartRetryCount 次重试启动 DLNA',
          tag: 'DLNA',
        );
        _autoStartRetryTimer?.cancel();
        _autoStartRetryTimer = Timer(Duration(seconds: delaySec), () {
          if (!_isDisposed && !_isRunning) {
            _autoStart();
          }
        });
      }
    } catch (e) {
      ServiceLocator.log.e('DLNA: 自动启动失败 - $e');
    }
  }

  void _setupCallbacks() {
    _dlnaService.onPlayUrl = (url, title) {
      _pendingUrl = url;
      _pendingTitle = title;
      _isActiveSession = true;
      notifyListeners();
      onPlayRequested?.call(url, title);
    };

    _dlnaService.onResume = () {
      onResumeRequested?.call();
    };

    _dlnaService.onPause = () {
      onPauseRequested?.call();
    };

    _dlnaService.onStop = () {
      _pendingUrl = null;
      _pendingTitle = null;
      _isActiveSession = false;
      notifyListeners();
      onStopRequested?.call();
    };

    _dlnaService.onSetVolume = (volume) {
      onVolumeRequested?.call(volume);
    };

    _dlnaService.onSetMute = (muted) {
      onMuteRequested?.call(muted);
    };

    _dlnaService.onSeek = (position) {
      onSeekRequested?.call(position);
    };
  }

  /// 启用/禁用 DLNA 服务
  Future<bool> setEnabled(bool enabled) async {
    if (enabled == _isEnabled && enabled == _isRunning) return true;

    if (enabled) {
      final success = await _dlnaService.start();
      if (success) {
        _autoStartRetryTimer?.cancel();
        _autoStartRetryTimer = null;
        _autoStartRetryCount = 0;
        _isEnabled = true;
        _isRunning = true;
        try {
          await ServiceLocator.prefs.setBool(_keyDlnaEnabled, true);
        } catch (e) {
          ServiceLocator.log.d('保存启用状态失败 - $e', tag: 'DLNA');
        }
        if (!_isDisposed) notifyListeners();
        return true;
      }
      return false;
    } else {
      _autoStartRetryTimer?.cancel();
      _autoStartRetryTimer = null;
      _autoStartRetryCount = 0;
      await _dlnaService.stop();
      _isEnabled = false;
      _isRunning = false;
      _isActiveSession = false;
      _pendingUrl = null;
      _pendingTitle = null;
      try {
        await ServiceLocator.prefs.setBool(_keyDlnaEnabled, false);
      } catch (e) {
        ServiceLocator.log.d('保存禁用状态失败 - $e', tag: 'DLNA');
      }
      if (!_isDisposed) notifyListeners();
      return true;
    }
  }

  /// 更新播放状态（供 PlayerProvider 调用）
  void updatePlayState({
    String? state,
    Duration? position,
    Duration? duration,
    bool? muted,
  }) {
    _dlnaService.updatePlayState(
      state: state,
      position: position,
      duration: duration,
      muted: muted,
    );
  }

  /// 通知 DLNA 服务播放已停止（主动退出时调用）
  void notifyPlaybackStopped() {
    _dlnaService.updatePlayState(state: 'STOPPED');
    _pendingUrl = null;
    _pendingTitle = null;
    _isActiveSession = false;
    onSessionEnded?.call();
    if (!_isDisposed) notifyListeners();
  }

  /// 同步播放器状态到 DLNA（定期调用）
  void syncPlayerState({
    required bool isPlaying,
    required bool isPaused,
    required Duration position,
    required Duration duration,
    bool? muted,
  }) {
    String state;
    if (isPlaying) {
      state = 'PLAYING';
    } else if (isPaused) {
      state = 'PAUSED_PLAYBACK';
    } else {
      state = 'STOPPED';
    }

    _dlnaService.updatePlayState(
      state: state,
      position: position,
      duration: duration,
      muted: muted,
    );
  }

  /// 清除待播放内容
  void clearPending() {
    _pendingUrl = null;
    _pendingTitle = null;
    if (!_isDisposed) notifyListeners();
  }

  @override
  void dispose() {
    _isDisposed = true;
    _autoStartRetryTimer?.cancel();
    _autoStartRetryTimer = null;
    _dlnaService.stop();
    super.dispose();
  }
}
