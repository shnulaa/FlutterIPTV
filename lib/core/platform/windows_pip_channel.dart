import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import '../services/service_locator.dart';
import 'windows_fullscreen_native.dart';

typedef _WindowState = ({
  bool nativeFullscreen,
  bool fullscreen,
  bool maximized,
  bool pinned,
  bool skipTaskbar,
});

class WindowsPipChannel {
  static const _channel = MethodChannel('com.flutteriptv/window');
  static Future<bool> _transition = Future.value(false);
  static _WindowState? _savedState;
  static List<int>? _savedBounds;
  static bool _isPinned = false;

  static final ValueNotifier<bool> pipModeNotifier = ValueNotifier(false);

  static bool get isInPipMode => pipModeNotifier.value;
  static bool get isPinned => _isPinned;
  static bool get isSupported => !kIsWeb && Platform.isWindows;

  static Future<bool> enterPipMode() => _enqueue(() async {
        if (isInPipMode) return false;
        final state = (
          nativeFullscreen: WindowsFullscreenNative.hasNativeFullscreen,
          fullscreen: await windowManager.isFullScreen(),
          maximized: await windowManager.isMaximized(),
          pinned: await windowManager.isAlwaysOnTop(),
          skipTaskbar: await windowManager.isSkipTaskbar(),
        );
        _savedState = state;
        try {
          if (state.nativeFullscreen &&
              !WindowsFullscreenNative.exitFullScreen()) {
            throw StateError('Could not exit native fullscreen');
          }
          if (state.fullscreen) await windowManager.setFullScreen(false);
          _savedBounds =
              await _channel.invokeListMethod<int>('prepareMiniWindow');
          if (_savedBounds == null) {
            throw StateError('Could not read the normal window bounds');
          }

          await windowManager.setMinimumSize(const Size(320, 180));
          if (await _channel.invokeMethod<bool>('placeMiniWindow') != true) {
            throw StateError('Could not position the mini player');
          }
          await windowManager.setAlwaysOnTop(true);
          await windowManager.setSkipTaskbar(true);
          _isPinned = true;
          pipModeNotifier.value = true;
          return true;
        } catch (_) {
          await _restore(state, restoreFullscreen: true);
          rethrow;
        }
      });

  static Future<bool> exitPipMode({bool restoreFullscreen = true}) =>
      _enqueue(() async {
        final saved = _savedState;
        if (!isInPipMode || saved == null) return false;
        await _restore(saved, restoreFullscreen: restoreFullscreen);
        pipModeNotifier.value = false;
        return true;
      });

  static Future<void> _restore(
    _WindowState state, {
    required bool restoreFullscreen,
  }) async {
    await windowManager.setAlwaysOnTop(state.pinned);
    await windowManager.setSkipTaskbar(state.skipTaskbar);
    await windowManager.setMinimumSize(const Size(360, 600));
    final bounds = _savedBounds;
    if (bounds != null &&
        await _channel.invokeMethod<bool>('restoreWindowBounds', bounds) !=
            true) {
      throw StateError('Could not restore the normal window bounds');
    }
    if (state.maximized) await windowManager.maximize();
    if (restoreFullscreen) {
      if (state.nativeFullscreen) {
        if (!WindowsFullscreenNative.hasNativeFullscreen &&
            !WindowsFullscreenNative.enterFullScreen()) {
          await windowManager.setFullScreen(true);
        }
      } else if (state.fullscreen) {
        await windowManager.setFullScreen(true);
      }
    }
    _isPinned = state.pinned;
    _savedState = null;
    _savedBounds = null;
  }

  static Future<bool> togglePipMode() =>
      isInPipMode ? exitPipMode() : enterPipMode();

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
        ServiceLocator.log.w('Windows mini player: $error');
        return false;
      }
    });
    return _transition;
  }
}
