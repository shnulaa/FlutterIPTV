import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter_iptv/core/i18n/app_strings.dart';
import 'package:flutter_iptv/core/models/channel.dart';
import 'package:flutter_iptv/core/navigation/app_router.dart';
import 'package:flutter_iptv/core/platform/platform_detector.dart';
import 'package:flutter_iptv/core/services/catchup_service.dart';
import 'package:flutter_iptv/core/services/epg_service.dart';
import 'package:flutter_iptv/core/services/service_locator.dart';
import 'package:flutter_iptv/core/utils/m3u_parser.dart';
import 'package:flutter_iptv/core/widgets/channel_card.dart';
import 'package:flutter_iptv/features/epg/providers/epg_provider.dart';
import 'package:flutter_iptv/features/epg/screens/epg_screen.dart';
import 'package:flutter_iptv/features/settings/providers/settings_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final originalHttpOverrides = HttpOverrides.current;
  setUpAll(() => HttpOverrides.global = null);
  tearDownAll(() => HttpOverrides.global = originalHttpOverrides);

  testWidgets('Windows channel card opens the guide from its right-click menu',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.runAsync(ServiceLocator.initPrefs);
    final channel = Channel(
      playlistId: 1,
      name: 'CCTV5',
      url: 'https://example.com/live.m3u8',
    );
    Channel? opened;
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: const [AppStrings.delegate],
      onGenerateRoute: (settings) {
        expect(settings.name, AppRouter.epg);
        opened = (settings.arguments as Map)['channel'] as Channel;
        return MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Guide page')),
        );
      },
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 180,
            height: 130,
            child: ChannelCard(name: channel.name, channel: channel),
          ),
        ),
      ),
    ));
    expect(find.byIcon(Icons.calendar_view_day_outlined), findsNothing);
    final mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await mouse.down(tester.getCenter(find.byType(ChannelCard)));
    await mouse.up();
    await tester.pumpAndSettle();
    await tester.tap(find.text('TV guide'));
    await tester.pumpAndSettle();
    expect(opened, same(channel));
    expect(find.text('Guide page'), findsOneWidget);
  }, skip: !Platform.isWindows);

  testWidgets('TV channel cards retain their guide shortcut', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.runAsync(ServiceLocator.initPrefs);
    PlatformDetector.setTVMode(true);
    addTearDown(() => PlatformDetector.setTVMode(false));
    final channel = Channel(
      playlistId: 1,
      name: 'CCTV5',
      url: 'https://example.com/live.m3u8',
    );
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 180,
            height: 130,
            child: ChannelCard(name: channel.name, channel: channel),
          ),
        ),
      ),
    ));
    expect(find.byIcon(Icons.calendar_view_day_outlined), findsOneWidget);
  });

  testWidgets('TV home channel cards hide their guide shortcut icon',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.runAsync(ServiceLocator.initPrefs);
    PlatformDetector.setTVMode(true);
    addTearDown(() => PlatformDetector.setTVMode(false));
    final channel = Channel(
      playlistId: 1,
      name: 'CCTV5',
      url: 'https://example.com/live.m3u8',
    );
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 180,
            height: 130,
            child: ChannelCard(
              name: channel.name,
              channel: channel,
              showGuideShortcut: false,
            ),
          ),
        ),
      ),
    ));
    expect(find.byIcon(Icons.calendar_view_day_outlined), findsNothing);
  });

  testWidgets('watch live returns to the player which opened the guide',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.runAsync(ServiceLocator.initPrefs);
    final guide = _FixtureGuide(const []);
    final settings = SettingsProvider();
    addTearDown(guide.dispose);
    addTearDown(settings.dispose);
    final channel = Channel(
      playlistId: 1,
      name: 'CCTV5',
      url: 'https://example.com/live.m3u8',
    );
    bool? watchLive;
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<EpgProvider>.value(value: guide),
        ChangeNotifierProvider<SettingsProvider>.value(value: settings),
      ],
      child: MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        onGenerateRoute: AppRouter.generateRoute,
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                watchLive = await Navigator.of(context).pushNamed<dynamic>(
                  AppRouter.epg,
                  arguments: {'channel': channel, 'fromPlayer': true},
                );
              },
              child: const Text('Open guide'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('Open guide'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Watch live'));
    await tester.pumpAndSettle();
    expect(watchLive, isTrue);
    expect(find.text('Open guide'), findsOneWidget);
  });

  test('catchup attributes survive source merging and playlist export', () {
    const first = 'https://example.com/one.m3u8?auth=a%2Bb';
    const liveOnly = 'https://example.com/two.m3u8';
    const secondArchive = 'https://example.com/three.m3u8';
    final parsed = M3UParser.parse(r'''
#EXTM3U catchup="append" catchup-days="7" catchup-source="?begin=${(b)yyyyMMddHHmmss:utc}&end=${(e)yyyyMMddHHmmss:utc}"
#EXTINF:-1 tvg-id="CCTV5",CCTV5
https://example.com/one.m3u8?auth=a%2Bb
#EXTINF:-1 catchup="disabled",CCTV5
https://example.com/two.m3u8
#EXTINF:-1 catchup="default" catchup-days="2" catchup-source="https://archive.example.com/{utc}/{duration}.m3u8",CCTV5
https://example.com/three.m3u8
''', 1).single;
    expect(parsed.sources, [first, liveOnly, secondArchive]);
    expect(parsed.catchupSources.keys.toSet(), {first, secondArchive});

    final restored = Channel.fromMap(parsed.toMap());
    final reimported =
        M3UParser.parse(M3UParser.generate([restored]), 1).single;
    expect(reimported.catchupSources[first]?.days, 7);
    expect(reimported.catchupSources[secondArchive]?.days, 2);
    expect(reimported.catchupSources.containsKey(liveOnly), isFalse);

    final start = DateTime.utc(2026, 12, 6, 12);
    final end = start.add(const Duration(minutes: 30));
    final now = end.add(const Duration(days: 3));
    final archive = CatchupService.urlsFor(reimported, start, end, now).single;
    expect(archive.query, 'auth=a%2Bb&begin=20261206120000&end=20261206123000');
    expect(CatchupService.urlsFor(reimported, now, now, now), isEmpty);
    expect(
        Channel.fromMap({...parsed.toMap()}..remove('catchup_sources'))
            .catchupSources,
        isEmpty);
  });

  test('archive validation rejects the live manifest returned for an old date',
      () async {
    final start = DateTime.utc(2026, 12, 6, 12);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final service = CatchupService();
    addTearDown(() async {
      service.close();
      await server.close(force: true);
    });
    server.listen((request) async {
      final time = request.uri.path == '/archive.m3u8'
          ? start
          : start.add(const Duration(days: 1));
      request.response.write('''
#EXTM3U
#EXT-X-TARGETDURATION:6
#EXT-X-PROGRAM-DATE-TIME:${time.toIso8601String()}
#EXTINF:6,
segment.ts
''');
      await request.response.close();
    });
    Uri manifest(String path) => Uri.http('127.0.0.1:${server.port}', path);
    final wrong = manifest('/live-returned-as-archive.m3u8');
    final right = manifest('/archive.m3u8');
    expect(await service.findArchive([wrong], start), isNull);
    expect(await service.findArchive([wrong, right], start), right);
  });

  test('catchup parser supports shift, flussonic, tvg-rec, and extended templates',
      () {
    final start = DateTime.utc(2026, 12, 6, 12, 0, 0);
    final end = DateTime.utc(2026, 12, 6, 12, 30, 0);
    final now = DateTime.utc(2026, 12, 7, 12, 0, 0);

    final channels = M3UParser.parse(r'''
#EXTM3U
#EXTINF:-1 catchup="append" tvg-rec="7" catchup-source="?playseek=${(b)yyyyMMdd'T'HHmmss'Z':utc}-${(e)yyyyMMdd'T'HHmmss'Z':utc}",CCTV1
https://isp.example.com/cctv1.m3u8?token=abc
#EXTINF:-1 catchup="flussonic" catchup-days="5",CCTV2
https://cdn.example.com/live/cctv2/index.m3u8
#EXTINF:-1 catchup="shift" catchup-days="3",CCTV3
https://shift.example.com/cctv3.m3u8
#EXTINF:-1 catchup-source="?start={utc:Y-m-d-H-M-S}&dur=${(d)s}&y={Y}{m}{d}",CCTV4
https://auto.example.com/cctv4.ts
#EXTINF:-1 catchup="append" catchup-days="7" catchup-source="?playseek=${(b)yyyyMMddHHmmss|UTC}-${(e)yyyyMMddHHmmss|UTC}",CCTV5
rtsp://10.0.0.1:554/ch5
''', 1);

    expect(channels.length, 5);

    final c1 = CatchupService.urlsFor(channels[0], start, end, now).single;
    expect(
      c1.toString(),
      'https://isp.example.com/cctv1.m3u8?token=abc&playseek=20261206T120000Z-20261206T123000Z',
    );

    final c2 = CatchupService.urlsFor(channels[1], start, end, now).single;
    expect(
      c2.path,
      '/live/cctv2/archive-${start.millisecondsSinceEpoch ~/ 1000}-1800.m3u8',
    );

    final c3 = CatchupService.urlsFor(channels[2], start, end, now).single;
    expect(
      c3.query,
      'utc=${start.millisecondsSinceEpoch ~/ 1000}&lutc=${now.millisecondsSinceEpoch ~/ 1000}',
    );

    final c4 = CatchupService.urlsFor(channels[3], start, end, now).single;
    expect(c4.query, 'start=2026-12-06-12-00-00&dur=1800&y=20261206');

    final c5 = CatchupService.urlsFor(channels[4], start, end, now).single;
    expect(c5.scheme, 'rtsp');
    expect(c5.query, 'playseek=20261206120000-20261206123000');
  });

  test('archive validation accepts sliding-window HLS, BOM, drift, MPEG-TS, FLV, and rejects HTML/JSON errors',
      () async {
    final start = DateTime.utc(2026, 12, 6, 12, 0, 0);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final service = CatchupService();
    addTearDown(() async {
      service.close();
      await server.close(force: true);
    });

    server.listen((request) async {
      switch (request.uri.path) {
        case '/sliding.m3u8':
          // Valid ISP sliding-window catchup without PROGRAM-DATE-TIME or ENDLIST
          request.response.headers.contentType =
              ContentType('application', 'vnd.apple.mpegurl', charset: 'utf-8');
          request.response.add(utf8.encode(
            '\uFEFF#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\nseg1.ts\n',
          ));
          await request.response.close();
        case '/drift.m3u8':
          // Valid archive starting 3 minutes early (pre-roll / EPG drift)
          request.response.write('''
#EXTM3U
#EXT-X-TARGETDURATION:6
#EXT-X-PROGRAM-DATE-TIME:${start.subtract(const Duration(minutes: 3)).toIso8601String()}
#EXTINF:6,
seg1.ts
''');
          await request.response.close();
        case '/window.m3u8':
          // Valid 1-hour archive block starting 20 min earlier containing requestedStart
          request.response.write('''
#EXTM3U
#EXT-X-TARGETDURATION:600
#EXT-X-PROGRAM-DATE-TIME:${start.subtract(const Duration(minutes: 20)).toIso8601String()}
#EXTINF:1800,
part1.ts
#EXTINF:1800,
part2.ts
#EXT-X-ENDLIST
''');
          await request.response.close();
        case '/direct.ts':
          // Direct MPEG-TS binary stream (no #EXTM3U)
          request.response.headers.contentType = ContentType('video', 'mp2t');
          final tsChunk = List<int>.filled(188 * 4, 0);
          for (var i = 0; i < 4; i++) {
            tsChunk[i * 188] = 0x47;
          }
          request.response.add(tsChunk);
          await request.response.close();
        case '/direct.flv':
          request.response.headers.contentType = ContentType('video', 'x-flv');
          request.response.add([0x46, 0x4C, 0x56, 0x01, 0x05, 0, 0, 0, 9]);
          await request.response.close();
        case '/ua-gated.m3u8':
          if (request.headers.value(HttpHeaders.userAgentHeader) == 'Wget/1.21.3') {
            request.response.statusCode = HttpStatus.forbidden;
            await request.response.close();
          } else {
            request.response.write('#EXTM3U\n#EXTINF:6,\nseg.ts\n');
            await request.response.close();
          }
        case '/html-error':
          request.response.headers.contentType = ContentType.html;
          request.response.write('<!DOCTYPE html><html><body>No archive</body></html>');
          await request.response.close();
        case '/json-error':
          request.response.headers.contentType = ContentType.json;
          request.response.write('{"code":404,"message":"no archive"}');
          await request.response.close();
        default:
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
      }
    });

    Uri url(String path) => Uri.http('127.0.0.1:${server.port}', path);

    expect(await service.findArchive([url('/sliding.m3u8')], start), url('/sliding.m3u8'));
    expect(await service.findArchive([url('/drift.m3u8')], start), url('/drift.m3u8'));
    expect(await service.findArchive([url('/window.m3u8')], start), url('/window.m3u8'));
    expect(await service.findArchive([url('/direct.ts')], start), url('/direct.ts'));
    expect(await service.findArchive([url('/direct.flv')], start), url('/direct.flv'));
    expect(
      await service.findArchive(
        [url('/ua-gated.m3u8')],
        start,
        userAgent: 'Wget/1.21.3',
      ),
      url('/ua-gated.m3u8'),
    );
    expect(
      await service.findArchive([Uri.parse('rtsp://10.0.0.1:554/ch5?playseek=1')], start),
      Uri.parse('rtsp://10.0.0.1:554/ch5?playseek=1'),
    );
    expect(await service.findArchive([url('/html-error')], start), isNull);
    expect(await service.findArchive([url('/json-error')], start), isNull);
  });

  testWidgets('timeline combines current programmes with upcoming shows',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.runAsync(() async {
      await ServiceLocator.initPrefs();
    });
    final now = DateTime.now();
    EpgProgram show(String title, Duration from, Duration to) => EpgProgram(
          channelId: 'CCTV5',
          title: title,
          start: now.add(from),
          end: now.add(to),
        );
    final provider = _FixtureGuide([
      show('Yesterday sport', const Duration(days: -1),
          const Duration(days: -1, minutes: 1)),
      show('Live sport', const Duration(minutes: -30),
          const Duration(minutes: 1)),
      show('Upcoming sport', const Duration(minutes: 1),
          const Duration(minutes: 90)),
    ]);
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: const [AppStrings.delegate],
      home: ChangeNotifierProvider<EpgProvider>.value(
        value: provider,
        child: EpgScreen(
          channel: Channel(
            playlistId: 1,
            name: 'CCTV5',
            url: 'https://example.com/live.m3u8',
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Programme timeline'), findsOneWidget);
    expect(find.text('Live sport'), findsOneWidget);
    expect(find.text('Upcoming sport'), findsOneWidget);
    await tester.tap(find.byTooltip('Previous day'));
    await tester.pumpAndSettle();
    expect(find.text('Yesterday sport'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    provider.dispose();
  });

  testWidgets('phone timeline stops spinning when the background guide fails',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.runAsync(ServiceLocator.initPrefs);
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final provider = _FixtureGuide(const [], isLoading: true);
    try {
      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        home: ChangeNotifierProvider<EpgProvider>.value(
          value: provider,
          child: EpgScreen(
            channel: Channel(
              playlistId: 1,
              name: 'CCTV5',
              url: 'https://example.com/live.m3u8',
            ),
          ),
        ),
      ));
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      provider.failLoad();
      await tester.pump();

      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(
        find.text(
            'Could not load the programme guide. Live playback is still available.'),
        findsOneWidget,
      );
      final liveButton = find.ancestor(
        of: find.text('Watch live'),
        matching: find.byWidgetPredicate((widget) => widget is FilledButton),
      );
      expect(tester.widget<FilledButton>(liveButton).onPressed, isNotNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      provider.dispose();
    }
  });
}

class _FixtureGuide extends EpgProvider {
  _FixtureGuide(this.programmes, {this.isLoading = false});

  final List<EpgProgram> programmes;
  @override
  bool isLoading;
  @override
  String? error;

  void failLoad() {
    isLoading = false;
    error = 'HTTP 404';
    notifyListeners();
  }

  @override
  List<EpgProgram> getProgramsInRange(
    String? channelId,
    String? channelName,
    DateTime start,
    DateTime end,
  ) =>
      programmes
          .where((show) => show.start.isBefore(end) && show.end.isAfter(start))
          .toList();
}
