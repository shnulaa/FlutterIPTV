import 'dart:async';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_iptv/core/models/channel.dart';
import 'package:flutter_iptv/core/platform/windows_pip_channel.dart';
import 'package:flutter_iptv/core/services/service_locator.dart';
import 'package:flutter_iptv/core/utils/card_size_calculator.dart';
import 'package:flutter_iptv/core/utils/windows_hwdec.dart';
import 'package:flutter_iptv/core/widgets/tv_sidebar.dart';
import 'package:flutter_iptv/core/widgets/window_title_bar.dart';
import 'package:flutter_iptv/features/channels/providers/channel_provider.dart';
import 'package:flutter_iptv/features/epg/providers/epg_provider.dart';
import 'package:flutter_iptv/features/multi_screen/providers/multi_screen_provider.dart';
import 'package:flutter_iptv/features/multi_screen/widgets/multi_screen_player.dart';
import 'package:flutter_iptv/features/player/providers/player_provider.dart';
import 'package:flutter_iptv/features/search/screens/search_screen.dart';
import 'package:flutter_iptv/features/settings/providers/settings_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' hide PlayerState;
import 'package:provider/provider.dart';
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

  test('catalog indexes follow playlist, default group, and channel state',
      () async {
    final grouped =
        channel(1).copyWith(id: 10, name: 'Sports', groupName: ' HD ');
    final ungrouped = channel(1).copyWith(id: 11, groupName: ' ');
    final unavailable = channel(1).copyWith(
      id: 12,
      groupName: '${ChannelProvider.unavailableGroupPrefix}|HD',
    );
    final replacement = channel(2).copyWith(id: 20);
    final provider = ChannelProvider(
        queryChannels: (id) async => [
              for (final item in id == 1
                  ? [grouped, ungrouped, unavailable]
                  : [replacement])
                item.toMap(),
            ]);
    addTearDown(provider.dispose);

    await provider.loadChannels(1);
    expect(provider.searchChannels(' SpOrTs ').single.id, 10);
    expect(provider.getChannelsByGroup('HD').single.id, 10);
    expect(provider.getChannelsByGroup('Uncategorized').single.id, 11);
    expect(
        provider
            .getHomeChannelsByGroup()[ChannelProvider.unavailableGroupName]
            ?.single
            .id,
        12);
    provider.selectGroup('Uncategorized');
    expect(provider.displayedFilteredChannels.single.id, 11);
    provider.updateFavoriteStatus(11, true);
    expect(provider.displayedFilteredChannels.single.isFavorite, isTrue);
    expect(provider.getChannelById(11)?.isFavorite, isTrue);
    await provider.loadChannels(2);
    expect(provider.getChannelById(10), isNull);
    expect(provider.searchChannels('Sports'), isEmpty);
    expect(provider.getChannelById(20)?.id, 20);
  });

  testWidgets(
      'wide embedded desktop search accepts text without another sidebar',
      (tester) async {
    final provider = ChannelProvider();
    addTearDown(provider.dispose);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(1440, 900));
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: provider,
      child:
          const MaterialApp(home: Scaffold(body: SearchScreen(embedded: true))),
    ));
    await tester.pumpAndSettle();
    expect(find.byType(TVSidebar), findsNothing);
    await tester.enterText(find.byType(TextField), 'CCTV');
    await tester.pumpAndSettle();
    expect(find.text('CCTV'), findsOneWidget);
    expect(CardSizeCalculator.calculateCardsPerRow(200), 1);
    expect(CardSizeCalculator.calculateHomeCardsPerRow(265), 2);
    expect(tester.takeException(), isNull);
  }, skip: !Platform.isWindows);

  test('split screen chooses channels by ID and clears stale media details',
      () async {
    final opened = <String>[];
    final resolve = Completer<String>();
    final provider = MultiScreenProvider(resolveUrl: (url) {
      opened.add(url);
      return resolve.future;
    });
    addTearDown(provider.dispose);
    final first = Channel(
        id: 1,
        playlistId: 1,
        name: 'Duplicate',
        url: 'https://example.com/first');
    final current = Channel(
        id: 2,
        playlistId: 1,
        name: 'Duplicate',
        url: 'https://example.com/current');
    final next = Channel(
        id: 3, playlistId: 1, name: 'Next', url: 'https://example.com/next');
    final loading = provider.playChannelOnScreen(0, current, skipHistory: true);
    provider.activeScreen.videoWidth = 1920;
    provider.activeScreen.videoHeight = 1080;
    provider.playNextOnActiveScreen([first, current, next]);
    expect(opened, [current.url, next.url]);
    expect(provider.activeScreen.channel?.id, 3);
    expect(provider.activeScreen.videoWidth, 0);
    expect(provider.activeScreen.videoHeight, 0);
    final other = provider.playChannelOnScreen(2, first, skipHistory: true);
    provider.clearScreen(0);
    expect(provider.activeScreenIndex, 2);
    await provider.clearAllScreens();
    resolve.complete(current.url);
    await Future.wait([loading, other]);
  });

  test(
      'split screen restores hardware preference on another channel after fallback',
      () async {
    final modes = <bool>[];
    final backends = <_FakePlayer>[];
    final provider = MultiScreenProvider.withPlayers(
      resolveUrl: (url) async => url,
      createPlayer: (software) {
        modes.add(software);
        final backend = _FakePlayer();
        backends.add(backend);
        return Player(platformPlayer: backend);
      },
    );
    addTearDown(provider.dispose);
    final first = channel(1);
    final second = channel(2);
    await provider.playChannelOnScreen(0, first);
    backends.single.emitError('video decoder initialization failure');
    await Future<void>.delayed(Duration.zero);
    expect(modes, [false, true]);
    expect(backends.last.opened, [first.url]);
    expect(provider.activeScreen.isSoftwareDecoding, isTrue);
    await provider.playChannelOnScreen(0, second);
    expect(modes, [false, true, false]);
    expect(backends.last.opened, [second.url]);
    expect(provider.activeScreen.isSoftwareDecoding, isFalse);
    await provider.clearAllScreens();
  });

  test('Windows tries direct D3D11 surfaces when DXVA2 is unavailable', () {
    expect(windowsHwdec('dxva2', software: false), 'dxva2,d3d11va');
    for (final mode in ['auto-safe', 'd3d11va', 'auto-copy']) {
      expect(windowsHwdec(mode, software: false), mode);
    }
    expect(windowsHwdec('unknown', software: false), 'auto-safe');
    expect(windowsHwdec('dxva2', software: true), 'no');
  });

  test('Windows tracks precise playback but refreshes the UI on whole seconds',
      () async {
    final backend = _FakePlayer(readyOnOpen: false);
    final provider = PlayerProvider.withPlayer(
      Player(platformPlayer: backend),
      resolveUrl: (url) async => url,
    );
    addTearDown(provider.dispose);
    await provider.playChannel(channel(1));
    var updates = 0;
    provider.addListener(() => updates++);

    backend.emitPosition(const Duration(milliseconds: 100));
    await Future<void>.delayed(Duration.zero);
    expect(provider.state, PlayerState.playing);
    expect(updates, 1);
    backend.emitPosition(const Duration(milliseconds: 900));
    await Future<void>.delayed(Duration.zero);
    expect(provider.position, const Duration(milliseconds: 900));
    expect(updates, 1);

    backend.emitPosition(const Duration(seconds: 1));
    backend.emitDuration(const Duration(seconds: 30));
    backend.emitDuration(const Duration(milliseconds: 30500));
    await Future<void>.delayed(Duration.zero);
    expect(provider.duration, const Duration(milliseconds: 30500));
    expect(updates, 3);
  }, skip: !Platform.isWindows);

  test('single player waits for media data and retries the active stream',
      () async {
    final backend = _FakePlayer(readyOnOpen: false);
    final provider = PlayerProvider.withPlayer(
      Player(platformPlayer: backend),
      resolveUrl: (url) async => url,
    );
    addTearDown(provider.dispose);
    await provider.playChannel(channel(1));
    final second = channel(2);
    await provider.playChannel(second);
    expect(provider.state, PlayerState.loading);
    backend.emitPosition(const Duration(milliseconds: 300));
    await Future<void>.delayed(Duration.zero);
    expect(provider.state, PlayerState.playing);
    await provider.retryCurrentPlayback();
    expect(backend.opened, [channel(1).url, second.url, second.url]);
  });

  testWidgets('split-screen scrub commits once and a failed tile can retry',
      (tester) async {
    final backend = _FakePlayer();
    final provider = MultiScreenProvider.withPlayers(
      resolveUrl: (url) async => url,
      createPlayer: (_) => Player(platformPlayer: backend),
    );
    final settings = SettingsProvider();
    final epg = EpgProvider();
    final movie = Channel(
      name: 'Movie',
      playlistId: 1,
      url: 'https://example.com/movie.mp4',
    );
    try {
      await provider.playChannelOnScreen(0, movie);
      backend.emitDuration(const Duration(minutes: 2));
      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: provider),
          ChangeNotifierProvider.value(value: settings),
          ChangeNotifierProvider.value(value: epg),
        ],
        child: const MaterialApp(home: Scaffold(body: MultiScreenPlayer())),
      ));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(120, 110));
      await mouse.moveTo(const Offset(140, 112));
      await tester.pump();
      final scrubber = find.byWidgetPredicate(
        (widget) => widget is Slider && widget.max == 120,
      );
      final gesture = await tester.startGesture(
        tester.getTopLeft(scrubber) + const Offset(28, 16),
      );
      await gesture.moveBy(const Offset(110, 0));
      await tester.pump();
      expect(backend.seeks, isEmpty);
      await gesture.up();
      await tester.pump();
      expect(backend.seeks, hasLength(1));
      backend.emitError('Network interrupted');
      await tester.pump();
      expect(provider.activeScreen.error, 'Network interrupted');
      final retry = find.text('Retry');
      expect(retry, findsOneWidget);
      await tester.tap(retry);
      await tester.pump(const Duration(milliseconds: 300));
      expect(provider.activeScreen.error, isNull);
      expect(backend.opened, [movie.url, movie.url]);
      await mouse.removePointer();
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await provider.clearAllScreens();
      provider.dispose();
      settings.dispose();
      epg.dispose();
    }
  }, skip: !Platform.isWindows);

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

  testWidgets(
      'software fallback waits for advancing playback and restores rate',
      (tester) async {
    final hardware = _FakePlayer(readyOnOpen: false);
    final software = _FakePlayer();
    final softwarePlayer = Player(platformPlayer: software);
    final provider = PlayerProvider.withPlayer(
      Player(platformPlayer: hardware),
      resolveUrl: (url) async => url,
      createSoftwarePlayer: () => softwarePlayer,
    );
    try {
      provider.setPlaybackSpeed(1.25);
      final current = channel(1);
      await provider.playChannel(current);
      hardware.emitVideoTrack();
      await tester.pump(const Duration(seconds: 5));
      expect(software.opened, isEmpty);
      expect(provider.state, PlayerState.loading);

      hardware.emitPosition(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      hardware.emitPosition(const Duration(seconds: 2));
      await tester.pump(const Duration(seconds: 3));
      expect(provider.player, same(softwarePlayer));
      expect(software.opened, [current.url]);
      expect(software.state.rate, 1.25);
      expect(provider.state, PlayerState.playing);
    } finally {
      provider.dispose();
    }
  }, skip: !Platform.isWindows);

  testWidgets('a stalled player does not regain its transport retry budget',
      (tester) async {
    final backend = _FakePlayer();
    final provider = PlayerProvider.withPlayer(
      Player(platformPlayer: backend),
      resolveUrl: (url) async => url,
    );
    try {
      await provider.playChannel(channel(1));
      for (var attempt = 0; attempt < 2; attempt++) {
        backend.emitError('Connection failed');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));
      }
      await tester.pump(const Duration(seconds: 4));
      backend.emitError('Still stalled');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(backend.opened, hasLength(3));
      expect(provider.hasError, isTrue);
    } finally {
      provider.dispose();
    }
  });

  testWidgets('direct playback leaves loading if startup produces no media',
      (tester) async {
    final backend = _FakePlayer(readyOnOpen: false);
    final provider = PlayerProvider.withPlayer(
      Player(platformPlayer: backend),
      resolveUrl: (url) async => url,
    );
    try {
      await provider.playUrl('https://example.com/archive.m3u8');
      expect(provider.isLoading, isTrue);
      await tester.pump(const Duration(seconds: 15));
      expect(provider.isLoading, isFalse);
      expect(provider.error, 'Playback startup timed out');
    } finally {
      provider.dispose();
    }
  });

  testWidgets(
      'a live stream can recover after EOF without an old page stopping it',
      (tester) async {
    final backend = _FakePlayer();
    final provider = PlayerProvider.withPlayer(
      Player(platformPlayer: backend),
      resolveUrl: (url) async => url,
    );
    try {
      final oldPage = Object();
      final newPage = Object();
      provider.attachPlaybackPage(oldPage);
      await provider.playChannel(channel(1));
      provider.attachPlaybackPage(newPage);
      final live = Channel(
        name: 'Live',
        playlistId: 1,
        url: 'https://example.com/live.m3u8',
      );
      await provider.playChannel(live);
      expect(provider.detachPlaybackPage(oldPage), isFalse);
      expect(provider.ownsPlaybackPage(newPage), isTrue);
      backend.emitCompleted();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(backend.opened, [channel(1).url, live.url, live.url]);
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
        'isFullScreen' => true,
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
        case 'isPlaybackFullscreen':
          return false;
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
    expect(calls.map((call) => call.method), isNot(contains('setSkipTaskbar')));
  }, skip: !Platform.isWindows);

  test(
      'rapid fullscreen and mini toggles apply in order, even after a restore error',
      () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const window = MethodChannel('window_manager');
    const native = MethodChannel('com.flutteriptv/window');
    final windowCalls = <String>[];
    final nativeStates = <bool>[];
    var fullscreen = false;
    var failNextPinRestore = false;

    messenger.setMockMethodCallHandler(window, (call) async {
      windowCalls.add(call.method);
      if (call.method == 'setAlwaysOnTop' && failNextPinRestore) {
        failNextPinRestore = false;
        throw PlatformException(code: 'test_restore_failure');
      }
      return call.method.startsWith('is') ? false : null;
    });
    messenger.setMockMethodCallHandler(native, (call) async {
      switch (call.method) {
        case 'isPlaybackFullscreen':
          return fullscreen;
        case 'setPlaybackFullscreen':
          fullscreen = call.arguments as bool;
          nativeStates.add(fullscreen);
          return true;
        case 'prepareMiniWindow':
          return [20, 30, 1280, 720];
        case 'placeMiniWindow':
        case 'restoreWindowBounds':
          return true;
        default:
          fail('Unexpected playback window method ${call.method}');
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(window, null));
    addTearDown(() => messenger.setMockMethodCallHandler(native, null));

    expect(
        await Future.wait([
          WindowsPipChannel.toggleFullscreen(),
          WindowsPipChannel.toggleFullscreen(),
        ]),
        [true, true]);
    expect(nativeStates, [true, false]);
    expect(WindowsPipChannel.isFullscreen, isFalse);
    expect(
        await Future.wait([
          WindowsPipChannel.togglePipMode(),
          WindowsPipChannel.togglePipMode(),
        ]),
        [true, true]);
    expect(WindowsPipChannel.isInPipMode, isFalse);

    expect(await WindowsPipChannel.enterPipMode(), isTrue);
    windowCalls.clear();
    failNextPinRestore = true;
    expect(await WindowsPipChannel.exitPipMode(), isFalse);
    expect(
        windowCalls,
        containsAllInOrder([
          'setAlwaysOnTop',
          'setMinimumSize',
        ]));
    expect(await WindowsPipChannel.exitPipMode(), isTrue);
    expect(WindowsPipChannel.isInPipMode, isFalse);
  }, skip: !Platform.isWindows);

  testWidgets('window buttons remain keyboard reachable with a long title',
      (tester) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const window = MethodChannel('window_manager');
    const native = MethodChannel('com.flutteriptv/window');
    final actions = <String>[];
    messenger.setMockMethodCallHandler(window, (call) async {
      actions.add(call.method);
      return call.method == 'isMaximized' ? false : null;
    });
    messenger.setMockMethodCallHandler(native, (call) async {
      actions.add(call.method);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(window, null));
    addTearDown(() => messenger.setMockMethodCallHandler(native, null));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.binding.setSurfaceSize(const Size(230, 270));
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: WindowTitleBar(title: 'A very long Windows title for the player'),
      ),
    ));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    Finder windowControl(String label) => find.byWidgetPredicate(
        (widget) => widget is Semantics && widget.properties.label == label);
    expect(windowControl('Minimize window'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(actions, contains('minimize'));
    await messenger.handlePlatformMessage(
      window.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('onEvent', {'eventName': 'maximize'}),
      ),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(windowControl('Restore window'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(actions, contains('closeWindow'));
    expect(tester.takeException(), isNull);
  }, skip: !Platform.isWindows);

  testWidgets('Windows chrome clears hover colours and hides after mouse exit',
      (tester) async {
    const window = MethodChannel('window_manager');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(window, (_) async => false);
    addTearDown(() => messenger.setMockMethodCallHandler(window, null));
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: true),
      builder: (context, navigator) =>
          Stack(children: [navigator!, const WindowTitleBar()]),
      home: const Scaffold(),
    ));

    final closeIcon = find.byIcon(Icons.close);
    expect(tester.getRect(closeIcon).bottom, lessThanOrEqualTo(0));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(200, 80));
    await mouse.moveTo(const Offset(200, 4));
    await tester.pumpAndSettle();
    expect(tester.getRect(closeIcon).top, greaterThan(0));

    for (final icon in [Icons.remove, Icons.crop_square, Icons.close]) {
      final iconFinder = find.byIcon(icon);
      final button =
          find.ancestor(of: iconFinder, matching: find.byType(IconButton));
      final background =
          find.descendant(of: button, matching: find.byType(Material));
      await mouse.moveTo(tester.getCenter(iconFinder));
      await tester.pumpAndSettle();
      expect(tester.widget<Material>(background).color?.a, closeTo(0.18, 0.01));

      await mouse.moveTo(const Offset(200, 80));
      await tester.pumpAndSettle();
      expect(tester.widget<Material>(background).color, Colors.transparent);
    }

    await tester.pump(const Duration(milliseconds: 1500));
    await tester.pumpAndSettle();
    expect(tester.getRect(closeIcon).bottom, lessThanOrEqualTo(0));
    await mouse.removePointer();
    expect(tester.takeException(), isNull);
  }, skip: !Platform.isWindows);
}

Channel channel(int playlist) => Channel(
      playlistId: playlist,
      name: 'Channel $playlist',
      url: 'https://example.com/$playlist',
    );

class _FakePlayer extends PlatformPlayer {
  _FakePlayer({this.readyOnOpen = true})
      : super(configuration: const PlayerConfiguration());

  final bool readyOnOpen;
  final opened = <String>[];
  final seeks = <Duration>[];

  void emitPosition(Duration position) => positionController.add(position);

  void emitError(String error) => errorController.add(error);

  void emitCompleted() => completedController.add(true);
  void emitDuration(Duration duration) => durationController.add(duration);

  void emitVideoTrack() {
    state = state.copyWith(
        tracks: const Tracks(video: [VideoTrack('1', null, null)]));
    tracksController.add(state.tracks);
  }

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    opened.add((playable as Media).uri);
    state = state.copyWith(
      playing: play,
      width: readyOnOpen ? 1280 : 0,
      height: readyOnOpen ? 720 : 0,
    );
    playingController.add(play);
  }

  @override
  Future<void> stop() async {
    state = state.copyWith(playing: false);
    playingController.add(false);
  }

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> seek(Duration position) async => seeks.add(position);

  @override
  Future<void> setRate(double rate) async {
    state = state.copyWith(rate: rate);
  }
}
