import 'dart:async';

import 'package:flutter_iptv/core/models/channel.dart';
import 'package:flutter_iptv/core/services/service_locator.dart';
import 'package:flutter_iptv/core/utils/stream_reachability.dart';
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

  group('StreamReachability URL parsing & stale error detection', () {
    test('extracts host and port from RTSP URLs with parentheses in password',
        () {
      final mainStream = StreamReachability.extractHostPort(
        'rtsp://admin:(User1234)@192.168.50.224:554/stream1',
      );
      expect(mainStream, isNotNull);
      expect(mainStream!.scheme, 'rtsp');
      expect(mainStream.host, '192.168.50.224');
      expect(mainStream.port, 554);

      final defaultPort = StreamReachability.extractHostPort(
        'rtsp://admin:(User1234)@192.168.50.224/stream2',
      );
      expect(defaultPort, isNotNull);
      expect(defaultPort!.host, '192.168.50.224');
      expect(defaultPort.port, 554);

      final decorated = StreamReachability.extractHostPort(
        'rtsps://cam.local/live\$主码流|User-Agent=VLC',
      );
      expect(decorated, isNotNull);
      expect(decorated!.scheme, 'rtsps');
      expect(decorated.host, 'cam.local');
      expect(decorated.port, 322);

      final rtmp = StreamReachability.extractHostPort(
        'rtmp://10.0.0.8/live/cam',
      );
      expect(rtmp, isNotNull);
      expect(rtmp!.host, '10.0.0.8');
      expect(rtmp.port, 1935);

      final ipv6WithAt = StreamReachability.extractHostPort(
        'rtsp://admin:p@ss(word)@[fe80::1]:8554/ch1',
      );
      expect(ipv6WithAt, isNotNull);
      expect(ipv6WithAt!.host, 'fe80::1');
      expect(ipv6WithAt.port, 8554);
    });

    test('identifies socket stream and RTSP schemes accurately', () {
      expect(
        StreamReachability.isSocketStreamUrl(
          'rtsp://admin:(User1234)@192.168.50.224:554/stream1',
        ),
        isTrue,
      );
      expect(StreamReachability.isRtspUrl('rtsps://cam.local/ch1'), isTrue);
      expect(StreamReachability.isSocketStreamUrl('rtmp://1.2.3.4/app'), isTrue);
      expect(StreamReachability.isRtspUrl('rtmp://1.2.3.4/app'), isFalse);
      expect(
        StreamReachability.isSocketStreamUrl('https://example.com/live.m3u8'),
        isFalse,
      );
    });

    test('detects stale transport errors belonging to a foreign host', () {
      const nextHttpUrl = 'http://122.96.52.98:8006/JS_CUCC/G_JIANGSU-CQ.m3u8';
      const camRtspUrl = 'rtsp://admin:(User1234)@192.168.50.224:554/stream1';
      const camError =
          'tcp: Connection to tcp://192.168.50.224:554?timeout=5000000 failed: Error number -138 occurred';

      expect(
        StreamReachability.isStaleForeignHostError(camError, nextHttpUrl),
        isTrue,
      );
      expect(
        StreamReachability.isStaleForeignHostError(camError, camRtspUrl),
        isFalse,
      );
      expect(
        StreamReachability.isStaleForeignHostError(
          'Failed to recognize file format.',
          nextHttpUrl,
        ),
        isFalse,
      );
    });
  });

  group('PlayerProvider unreachable RTSP handling', () {
    final camMain = Channel(
      id: 167397,
      playlistId: 83,
      name: '水星摄像头(主码流)',
      groupName: '监控',
      url: 'rtsp://admin:(User1234)@192.168.50.224:554/stream1',
    );
    final camSub = Channel(
      id: 167398,
      playlistId: 83,
      name: '水星摄像头(子码流)',
      groupName: '监控',
      url: 'rtsp://admin:(User1234)@192.168.50.224:554/stream2',
    );
    final nextChannel = Channel(
      id: 167399,
      playlistId: 83,
      name: '江苏卫视高清',
      groupName: '江苏',
      url: 'http://122.96.52.98:8006/JS_CUCC/G_JIANGSU-CQ.m3u8',
    );

    test(
        'unreachable single-source RTSP fails fast without opening player and next channel plays',
        () async {
      final backend = _FakePlayer();
      final probed = <String>[];
      final provider = PlayerProvider.withPlayer(
        Player(platformPlayer: backend),
        resolveUrl: (url) async => url,
        probeSocketUrl: (url) async {
          probed.add(url);
          return const StreamReachabilityResult.failed(
            '连接超时 (192.168.50.224:554)',
            elapsedMs: 2500,
          );
        },
      );
      addTearDown(provider.dispose);

      await provider.playChannel(camMain);
      expect(probed, [camMain.url]);
      expect(backend.opened, isEmpty);
      expect(provider.hasError, isTrue);
      expect(provider.error, contains('无法连接服务器'));

      await provider.playChannel(camSub);
      expect(probed, [camMain.url, camSub.url]);
      expect(backend.opened, isEmpty);
      expect(provider.hasError, isTrue);

      await provider.playChannel(nextChannel);
      expect(backend.opened, [nextChannel.url]);
      expect(provider.state, PlayerState.playing);
      expect(provider.hasError, isFalse);
    });

    test(
        'switching from pending unreachable RTSP main -> sub -> next channel discards stale probes immediately',
        () async {
      final backend = _FakePlayer();
      final pendingProbes = <String, Completer<StreamReachabilityResult>>{};
      final provider = PlayerProvider.withPlayer(
        Player(platformPlayer: backend),
        resolveUrl: (url) async => url,
        probeSocketUrl: (url) =>
            (pendingProbes[url] = Completer<StreamReachabilityResult>()).future,
      );
      addTearDown(provider.dispose);

      final playMain = provider.playChannel(camMain);
      final playSub = provider.playChannel(camSub);
      final playNext = provider.playChannel(nextChannel);

      await playNext;
      expect(backend.opened, [nextChannel.url]);
      expect(provider.currentChannel?.id, nextChannel.id);
      expect(provider.state, PlayerState.playing);
      expect(provider.hasError, isFalse);

      // Late probe completions from the two skipped RTSP cameras must not disturb playback.
      pendingProbes[camMain.url]?.complete(
        const StreamReachabilityResult.failed('timeout'),
      );
      pendingProbes[camSub.url]?.complete(
        const StreamReachabilityResult.failed('timeout'),
      );
      await Future.wait([playMain, playSub]);

      expect(backend.opened, [nextChannel.url]);
      expect(provider.state, PlayerState.playing);
      expect(provider.hasError, isFalse);
    });

    test(
        'late foreign-host tcp error from previous RTSP does not break newly opened channel',
        () async {
      final backend = _FakePlayer();
      final provider = PlayerProvider.withPlayer(
        Player(platformPlayer: backend),
        resolveUrl: (url) async => url,
        probeSocketUrl: (_) async => const StreamReachabilityResult.ok(),
      );
      addTearDown(provider.dispose);

      await provider.playChannel(camMain);
      await provider.playChannel(nextChannel);
      expect(provider.state, PlayerState.playing);

      // Simulate delayed abort log/error from the previously open RTSP camera.
      backend.emitError(
        'tcp: Connection to tcp://192.168.50.224:554?timeout=5000000 failed: Error number -138 occurred',
      );
      await Future<void>.delayed(Duration.zero);

      expect(provider.state, PlayerState.playing);
      expect(provider.hasError, isFalse);
      expect(backend.opened, [camMain.url, nextChannel.url]);
    });

    testWidgets('terminal error stops underlying player to clean up stuck stream',
        (tester) async {
      final backend = _FakePlayer(readyOnOpen: false);
      final provider = PlayerProvider.withPlayer(
        Player(platformPlayer: backend),
        resolveUrl: (url) async => url,
        probeSocketUrl: (_) async => const StreamReachabilityResult.ok(),
      );
      try {
        await provider.playUrl('https://example.com/stalled.m3u8');
        expect(backend.stopCount, 0);
        await tester.pump(const Duration(seconds: 15));
        expect(provider.state, PlayerState.error);
        expect(backend.stopCount, 1);
      } finally {
        provider.dispose();
      }
    });
  });

  group('MultiScreenProvider unreachable RTSP handling', () {
    test('unreachable RTSP tile fails fast and switching to next channel plays',
        () async {
      final backends = <_FakePlayer>[];
      final provider = MultiScreenProvider.withPlayers(
        resolveUrl: (url) async => url,
        probeSocketUrl: (url) async => const StreamReachabilityResult.failed(
          '连接超时 (192.168.50.224:554)',
        ),
        createPlayer: (_) {
          final p = _FakePlayer();
          backends.add(p);
          return Player(platformPlayer: p);
        },
      );
      addTearDown(provider.dispose);

      final cam = Channel(
        id: 167397,
        playlistId: 83,
        name: '水星摄像头(主码流)',
        url: 'rtsp://admin:(User1234)@192.168.50.224:554/stream1',
      );
      final next = Channel(
        id: 167399,
        playlistId: 83,
        name: '江苏卫视高清',
        url: 'http://122.96.52.98:8006/JS_CUCC/G_JIANGSU-CQ.m3u8',
      );

      await provider.playChannelOnScreen(0, cam);
      expect(backends, isEmpty);
      expect(provider.getScreen(0).error, contains('无法连接服务器'));
      expect(provider.getScreen(0).isLoading, isFalse);

      await provider.playChannelOnScreen(0, next);
      expect(backends, hasLength(1));
      expect(backends.single.opened, [next.url]);
      expect(provider.getScreen(0).error, isNull);
      expect(provider.getScreen(0).isPlaying, isTrue);

      // Foreign-host stale error must be ignored on the tile.
      backends.single.emitError(
        'tcp: Connection to tcp://192.168.50.224:554 failed: timed out',
      );
      await Future<void>.delayed(Duration.zero);
      expect(provider.getScreen(0).error, isNull);
      expect(provider.getScreen(0).isPlaying, isTrue);
    });
  });
}

class _FakePlayer extends PlatformPlayer {
  _FakePlayer({this.readyOnOpen = true})
      : super(configuration: const PlayerConfiguration());

  final bool readyOnOpen;
  final opened = <String>[];
  int stopCount = 0;

  void emitError(String error) => errorController.add(error);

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
    stopCount++;
    state = state.copyWith(playing: false);
    playingController.add(false);
  }

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setRate(double rate) async {
    state = state.copyWith(rate: rate);
  }
}
