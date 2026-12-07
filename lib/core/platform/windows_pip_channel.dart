import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import '../services/service_locator.dart';

typedef _WindowState = ({
  bool nativeFullscreen,
  bool pluginFullscreen,
  bool maximized,
  bool pinned,
});

class WindowsPipChannel {
  static const _channel = MethodChannel('com.flutteriptv/window');
  static Future<bool> _transition = Future.value(false);
  static _WindowState? _savedState;
  static List<int>? _savedBounds;
  static bool _isPinned = false;

  static final ValueNotifier<bool> pipModeNotifier = ValueNotifier(false);
  static final ValueNotifier<bool> fullscreenNotifier = ValueNotifier(false);

  static bool get isInPipMode => pipModeNotifier.value;
  static bool get isFullscreen => fullscreenNotifier.value;
  static bool get isPinned => _isPinned;
  static bool get isSupported => !kIsWeb && Platform.isWindows;

  static Future<void> closeWindow() async {
    if (!isSupported) return;
    try {
      if (await _channel.invokeMethod<bool>('closeWindow') == true) return;
    } on PlatformException catch (error) {
      ServiceLocator.log.w('Close Windows playback window: $error');
    } on MissingPluginException {
      // Older runners can still handle the standard window-manager request.
    }
    await windowManager.close();
  }

  static Future<bool> _isNativeFullscreen() async {
    return await _channel.invokeMethod<bool>('isPlaybackFullscreen') ?? false;
  }

  static Future<void> _setNativeFullscreen(bool enabled) async {
    if (await _channel.invokeMethod<bool>('setPlaybackFullscreen', enabled) !=
        true) {
      throw StateError('Could not change native fullscreen');
    }
    fullscreenNotifier.value = enabled;
  }

  static Future<void> _exitFullscreen() async {
    if (await _isNativeFullscreen()) {
      await _setNativeFullscreen(false);
    } else if (await windowManager.isFullScreen()) {
      await windowManager.setFullScreen(false);
    }
    fullscreenNotifier.value = false;
  }

  static Future<bool> toggleFullscreen() => _enqueue(() async {
        if (isInPipMode) return false;
        if (await _isNativeFullscreen() || await windowManager.isFullScreen()) {
          await _exitFullscreen();
        } else {
          try {
            await _setNativeFullscreen(true);
          } catch (error) {
            ServiceLocator.log.w('Native fullscreen: $error');
            await windowManager.setFullScreen(true);
            fullscreenNotifier.value = true;
          }
        }
        return true;
      });

  static Future<bool> restoreAfterPlayback() => _enqueue(() async {
        await _exitPip(restoreFullscreen: false);
        await _exitFullscreen();
        return true;
      });

  static Future<bool> enterPipMode() => _enqueue(_enterPip);

  static Future<bool> _enterPip() async {
    if (isInPipMode) return false;
    final previous = _savedState;
    if (previous != null) await _restore(previous, restoreFullscreen: true);

    var state = (
      nativeFullscreen: await _isNativeFullscreen(),
      pluginFullscreen: await windowManager.isFullScreen(),
      maximized: await windowManager.isMaximized(),
      pinned: await windowManager.isAlwaysOnTop(),
    );
    _savedState = state;
    try {
      if (state.nativeFullscreen) {
        await _setNativeFullscreen(false);
      } else if (state.pluginFullscreen) {
        await windowManager.setFullScreen(false);
        fullscreenNotifier.value = false;
      }
      if (state.nativeFullscreen || state.pluginFullscreen) {
        state = (
          nativeFullscreen: state.nativeFullscreen,
          pluginFullscreen: state.pluginFullscreen,
          maximized: await windowManager.isMaximized(),
          pinned: state.pinned,
        );
        _savedState = state;
      }
      _savedBounds = await _channel.invokeListMethod<int>('prepareMiniWindow');
      if (_savedBounds == null) {
        throw StateError('Could not read the normal window bounds');
      }

      await windowManager.setMinimumSize(const Size(320, 180));
      if (await _channel.invokeMethod<bool>('placeMiniWindow') != true) {
        throw StateError('Could not position the mini player');
      }
      await windowManager.setAlwaysOnTop(true);
      _isPinned = true;
      pipModeNotifier.value = true;
      return true;
    } catch (error) {
      try {
        await _restore(state, restoreFullscreen: true);
      } catch (restoreError) {
        ServiceLocator.log.w('Mini player rollback: $restoreError');
      }
      rethrow;
    }
  }

  static Future<bool> exitPipMode({bool restoreFullscreen = true}) =>
      _enqueue(() => _exitPip(restoreFullscreen: restoreFullscreen));

  static Future<bool> _exitPip({required bool restoreFullscreen}) async {
    final saved = _savedState;
    if (saved == null) return false;
    await _restore(saved, restoreFullscreen: restoreFullscreen);
    pipModeNotifier.value = false;
    return true;
  }

  static Future<void> _restore(
    _WindowState state, {
    required bool restoreFullscreen,
  }) async {
    Object? failure;
    Future<void> attempt(Future<void> Function() step) async {
      try {
        await step();
      } catch (error) {
        failure ??= error;
      }
    }

    await attempt(() => windowManager.setAlwaysOnTop(state.pinned));
    await attempt(() => windowManager.setMinimumSize(const Size(360, 600)));
    await attempt(() async {
      final bounds = _savedBounds;
      if (bounds != null &&
          await _channel.invokeMethod<bool>('restoreWindowBounds', bounds) !=
              true) {
        throw StateError('Could not restore the normal window bounds');
      }
    });
    if (state.maximized) await attempt(windowManager.maximize);
    if (failure != null) throw failure!;
    if (restoreFullscreen) {
      if (state.nativeFullscreen) {
        await _setNativeFullscreen(true);
      } else if (state.pluginFullscreen) {
        await windowManager.setFullScreen(true);
        fullscreenNotifier.value = true;
      }
    }
    _isPinned = state.pinned;
    _savedState = null;
    _savedBounds = null;
  }

  static Future<bool> togglePipMode() => _enqueue(() =>
      _savedState != null ? _exitPip(restoreFullscreen: true) : _enterPip());

  static Future<bool> togglePin() => _enqueue(() async {
        final pinned = !await windowManager.isAlwaysOnTop();
        await windowManager.setAlwaysOnTop(pinned);
        _isPinned = pinned;
        return true;
      });

  static Future<bool> _enqueue(Future<bool> Function() action) {
    if (!isSupported) return Future.value(false);
    _transition = _transition.then((_) async {
      try {
        return await action();
      } catch (error) {
        ServiceLocator.log.w('Windows playback window: $error');
        return false;
      }
    });
    return _transition;
  }
}
