import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_iptv/core/models/channel.dart';
import 'package:flutter_iptv/core/platform/windows_pip_channel.dart';
import 'package:flutter_iptv/core/services/service_locator.dart';
import 'package:flutter_iptv/features/channels/providers/channel_provider.dart';
import 'package:flutter_iptv/features/multi_screen/providers/multi_screen_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await ServiceLocator.initPrefs();
  });

  test('duplicate playlist loads share a query and old data cannot win',
      () async {
    final oldRows = Completer<List<Map<String, dynamic>>>();
    final newRows = Completer<List<Map<String, dynamic>>>();
    final queries = <int?>[];
    final provider = ChannelProvider(queryChannels: (id) {
      queries.add(id);
      return id == 1 ? oldRows.future : newRows.future;
    });
    addTearDown(provider.dispose);

    final first = provider.loadChannels(1);
    final duplicate = provider.loadChannels(1);
    expect(identical(first, duplicate), isTrue);
    final second = provider.loadChannels(2);
    newRows.complete(
        [for (var index = 0; index < 55; index++) channel(2).toMap()]);
    await second;
    oldRows.complete([channel(1).toMap()]);
    await first;

    expect(queries, [1, 2]);
    expect(provider.allChannels, hasLength(55));
    expect(
        provider.allChannels.map((channel) => channel.playlistId).toSet(), {2});
    expect(provider.channels, hasLength(50));
    await provider.loadChannels(2, loadMore: true);
    expect(provider.channels, hasLength(55));
    expect(provider.isLoading, isFalse);
  });

  test('a playlist refresh supersedes a pending query for the same playlist',
      () async {
    final oldRows = Completer<List<Map<String, dynamic>>>();
    final newRows = Completer<List<Map<String, dynamic>>>();
    var queries = 0;
    final provider = ChannelProvider(queryChannels: (_) {
      return ++queries == 1 ? oldRows.future : newRows.future;
    });
    addTearDown(provider.dispose);

    final old = provider.loadChannels(1);
    final refresh = provider.loadChannels(1, forceRefresh: true);
    oldRows.completeError(StateError('superseded'));
    await old;
    expect(provider.isLoading, isTrue);
    expect(provider.error, isNull);
    newRows.complete([channel(1).toMap()]);
    await refresh;
    expect(provider.channels, hasLength(1));
  });

  test('closing a split screen invalidates unresolved streams', () async {
    final pending = <String, Completer<String>>{};
    final provider = MultiScreenProvider(
      resolveUrl: (url) => (pending[url] = Completer<String>()).future,
    );
    addTearDown(provider.dispose);
    final first = channel(1);
    final second = channel(2);
    final firstPlay = provider.playChannelOnScreen(0, first);
    final secondPlay = provider.playChannelOnScreen(0, second);

    pending[first.url]!.completeError(StateError('superseded source'));
    await firstPlay;
    expect(provider.activeScreen.channel, same(second));
    expect(provider.activeScreen.error, isNull);

    await provider.clearAllScreens();
    pending[second.url]!.complete(second.url);
    await secondPlay;
    expect(provider.hasAnyChannel, isFalse);
    expect(provider.screens.every((screen) => screen.player == null), isTrue);
  });

  test('closing during mini-mode entry restores window state once', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const window = MethodChannel('window_manager');
    const mini = MethodChannel('com.flutteriptv/window');
    final placed = Completer<bool>();
    final startedPlacement = Completer<void>();
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(window, (call) async {
      calls.add(call);
      return switch (call.method) {
        'isFullScreen' || 'isSkipTaskbar' => true,
        'isMaximized' || 'isAlwaysOnTop' => false,
        'getBounds' => {
            'x': -1200.0,
            'y': 80.0,
            'width': 1060.0,
            'height': 720.0
          },
        _ => null,
      };
    });
    final restoredBounds = <List<Object?>>[];
    messenger.setMockMethodCallHandler(mini, (call) async {
      switch (call.method) {
        case 'prepareMiniWindow':
          return [-1200, 80, 1060, 720];
        case 'placeMiniWindow':
          startedPlacement.complete();
          return placed.future;
        case 'restoreWindowBounds':
          restoredBounds.add(call.arguments as List<Object?>);
          return true;
        default:
          fail('Unexpected mini player call: ${call.method}');
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(window, null));
    addTearDown(() => messenger.setMockMethodCallHandler(mini, null));

    final entering = WindowsPipChannel.enterPipMode();
    await startedPlacement.future;
    final closing = WindowsPipChannel.exitPipMode(restoreFullscreen: false);
    placed.complete(true);
    expect(await entering, isTrue);
    expect(await closing, isTrue);
    expect(WindowsPipChannel.isInPipMode, isFalse);
    expect(restoredBounds.single, [-1200, 80, 1060, 720]);
    final fullscreenCalls =
        calls.where((call) => call.method == 'setFullScreen');
    expect(
        fullscreenCalls.single.arguments, containsPair('isFullScreen', false));
  }, skip: !Platform.isWindows);
}

Channel channel(int playlist) => Channel(
      playlistId: playlist,
      name: 'Channel $playlist',
      url: 'https://example.com/$playlist',
    );
