import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_iptv/core/models/channel.dart';
import 'package:flutter_iptv/core/platform/windows_pip_channel.dart';
import 'package:flutter_iptv/core/services/service_locator.dart';
import 'package:flutter_iptv/features/channels/providers/channel_provider.dart';
import 'package:flutter_iptv/features/multi_screen/providers/multi_screen_provider.dart';
import 'package:flutter_iptv/features/player/providers/player_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' hide PlayerState;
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

  test('playback lookup selects the requested ID when channels share a URL',
      () async {
    final first = channel(1).copyWith(id: 10);
    final second =
        first.copyWith(id: 20, name: 'Same stream, different channel');
    final provider = ChannelProvider(
      queryChannels: (_) async => [first.toMap(), second.toMap()],
    );
    addTearDown(provider.dispose);
    await provider.loadChannels(1);

    expect(provider.getChannelForPlayback(id: 20, url: first.url)?.name,
        second.name);
    expect(provider.getChannelForPlayback(url: first.url)?.id, 10);
    expect(provider.getChannelForPlayback(id: 30, url: first.url), isNull);
  });

  test('single player discards redirects after a newer selection or stop',
      () async {
    final pending = <String, Completer<String>>{};
    final backend = _FakePlayer();
    final provider = PlayerProvider.withPlayer(
      Player(platformPlayer: backend),
      resolveUrl: (url) => (pending[url] = Completer<String>()).future,
    );
    addTearDown(provider.dispose);
    final first = channel(1);
    final second = channel(2);
    final stopped = channel(3);

    final oldPlay = provider.playChannel(first);
    final newPlay = provider.playChannel(second);
    pending[second.url]!.complete(second.url);
    await newPlay;
    pending[first.url]!.complete(first.url);
    await oldPlay;
    expect(backend.opened, [second.url]);
    expect(provider.currentChannel, same(second));

    final pendingPlay = provider.playChannel(stopped);
    await provider.stop();
    pending[stopped.url]!.complete(stopped.url);
    backend.emitPosition(const Duration(seconds: 10));
    backend.emitError('Error from an old stream');
    await pendingPlay;
    expect(backend.opened, [second.url]);
    expect(provider.state, PlayerState.idle);
    expect(provider.position, Duration.zero);
    expect(provider.error, isNull);
  });

  testWidgets('retries the active stream and cancels retry on a channel change',
      (tester) async {
    final backend = _FakePlayer();
    final provider = PlayerProvider.withPlayer(
      Player(platformPlayer: backend),
      resolveUrl: (url) async => url,
    );
    try {
      final first = channel(1);
      final second = channel(2);
      await provider.playChannel(first);
      backend.emitError('Connection lost');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(backend.opened, [first.url, first.url]);

      backend.emitError('Connection lost again');
      await tester.pump();
      await provider.playChannel(second);
      await tester.pump(const Duration(milliseconds: 600));
      expect(backend.opened, [first.url, first.url, second.url]);
      expect(provider.currentChannel, same(second));
      expect(provider.state, PlayerState.playing);
    } finally {
      provider.dispose();
    }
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

class _FakePlayer extends PlatformPlayer {
  _FakePlayer() : super(configuration: const PlayerConfiguration());

  final opened = <String>[];

  void emitPosition(Duration position) => positionController.add(position);

  void emitError(String error) => errorController.add(error);

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    opened.add((playable as Media).uri);
    state = state.copyWith(playing: play, width: 1280, height: 720);
    playingController.add(play);
  }

  @override
  Future<void> stop() async {
    state = state.copyWith(playing: false);
    playingController.add(false);
  }

  @override
  Future<void> setVolume(double volume) async {}
}
