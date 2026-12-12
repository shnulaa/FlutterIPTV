import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_iptv/core/services/epg_service.dart';
import 'package:flutter_iptv/core/services/service_locator.dart';
import 'package:flutter_iptv/features/epg/providers/epg_provider.dart';
import 'package:flutter_iptv/features/settings/providers/settings_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _xmlTvTime(DateTime dt) {
  final local = dt.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  final offset = local.timeZoneOffset;
  final sign = offset.isNegative ? '-' : '+';
  final absMinutes = offset.inMinutes.abs();
  final tz = '$sign${two(absMinutes ~/ 60)}${two(absMinutes % 60)}';
  return '${local.year}${two(local.month)}${two(local.day)}'
      '${two(local.hour)}${two(local.minute)}${two(local.second)} $tz';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final originalHttpOverrides = HttpOverrides.current;
  late Directory tempDir;

  setUpAll(() async {
    HttpOverrides.global = null;
    tempDir = await Directory.systemTemp.createTemp('flutteriptv-epg-test-');
    messenger.setMockMethodCallHandler(paths, (_) async => tempDir.path);
  });

  tearDownAll(() async {
    EpgService().clear();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    HttpOverrides.global = originalHttpOverrides;
    messenger.setMockMethodCallHandler(paths, null);
    if (await tempDir.exists()) {
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {}
    }
  });

  test('SettingsProvider defaults EPG URL, supports custom edit, and migrates dead host',
      () async {
    SharedPreferences.setMockInitialValues({});
    await ServiceLocator.initPrefs();

    final settings = SettingsProvider();
    addTearDown(settings.dispose);
    expect(settings.epgUrl, 'https://epg.zsdc.eu.org/t.xml.gz');

    const customUrl = 'https://example.com/custom.xml.gz';
    await settings.setEpgUrl(customUrl);
    expect(settings.epgUrl, customUrl);

    final reloaded = SettingsProvider();
    addTearDown(reloaded.dispose);
    expect(reloaded.epgUrl, customUrl);

    // Clearing EPG URL restores the default
    await reloaded.setEpgUrl('');
    expect(reloaded.epgUrl, SettingsProvider.defaultEpgUrl);

    // Legacy dead domain is automatically migrated to the new default
    SharedPreferences.setMockInitialValues({
      'epg_url': 'https://iptv.liuyanq.dpdns.org/e.xml',
    });
    await ServiceLocator.initPrefs();
    final migrated = SettingsProvider();
    addTearDown(migrated.dispose);
    expect(migrated.epgUrl, SettingsProvider.defaultEpgUrl);
  });

  test('EpgService parses .xml.gz and large XMLTV without O(N^2) slowdown',
      () async {
    SharedPreferences.setMockInitialValues({});
    await ServiceLocator.initPrefs();

    final now = DateTime.now();
    final currentStart = _xmlTvTime(now.subtract(const Duration(minutes: 15)));
    final currentStop = _xmlTvTime(now.add(const Duration(minutes: 45)));
    final nextStart = _xmlTvTime(now.add(const Duration(minutes: 45)));
    final nextStop = _xmlTvTime(now.add(const Duration(minutes: 105)));

    // Generate 8,000 programmes without <desc> or <category> to guard against O(N^2) scans
    final buffer = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
      ..writeln('<tv>')
      ..writeln('<channel id="CCTV1"><display-name>CCTV1</display-name></channel>')
      ..writeln(
          '<programme channel="CCTV1" start="$currentStart" stop="$currentStop">'
          '<title-extra>Ignored</title-extra>'
          '<title>Live News</title>'
          '</programme>')
      ..writeln(
          '<programme channel="CCTV1" start="$nextStart" stop="$nextStop">'
          '<title>Next Show</title>'
          '</programme>');
    for (int i = 0; i < 8000; i++) {
      final s = _xmlTvTime(now.subtract(Duration(hours: 1 + (i % 72))));
      final e = _xmlTvTime(now.subtract(Duration(hours: 1 + (i % 72) - 1)));
      buffer.writeln(
          '<programme channel="CCTV1" start="$s" stop="$e"><title>Show $i</title></programme>');
    }
    buffer.writeln('</tv>');

    final xmlBytes = utf8.encode(buffer.toString());
    final gzBytes = GZipCodec().encode(xmlBytes);

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      if (request.uri.path == '/t.xml.gz') {
        request.response.headers.contentType = ContentType('application', 'gzip');
        request.response.add(gzBytes);
      } else {
        request.response.headers.contentType = ContentType('application', 'xml');
        request.response.add(xmlBytes);
      }
      await request.response.close();
    });

    final service = EpgService();
    service.clear();

    final sw = Stopwatch()..start();
    final okGz = await service.loadFromUrl(
      'http://127.0.0.1:${server.port}/t.xml.gz',
      forceRefresh: true,
    );
    sw.stop();

    expect(okGz, isTrue);
    expect(sw.elapsedMilliseconds, lessThan(5000));
    expect(service.getCurrentProgram(null, 'CCTV-1')?.title, 'Live News');
    expect(service.getNextProgram(null, 'CCTV1综合')?.title, 'Next Show');
  });

  test('dead legacy EPG URL fails fast and falls back immediately', () async {
    SharedPreferences.setMockInitialValues({});
    await ServiceLocator.initPrefs();

    final now = DateTime.now();
    final xml = '''<?xml version="1.0" encoding="UTF-8"?>
<tv>
  <channel id="CCTV5"><display-name>CCTV5</display-name></channel>
  <programme channel="CCTV5" start="${_xmlTvTime(now.subtract(const Duration(minutes: 10)))}" stop="${_xmlTvTime(now.add(const Duration(minutes: 20)))}">
    <title>Sports Live</title>
  </programme>
</tv>''';

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response.headers.contentType = ContentType('application', 'gzip');
      request.response.add(GZipCodec().encode(utf8.encode(xml)));
      await request.response.close();
    });

    final provider = EpgProvider();
    addTearDown(provider.dispose);
    provider.clear();

    final sw = Stopwatch()..start();
    final ok = await provider.loadEpg(
      'https://iptv.liuyanq.dpdns.org/e.xml',
      fallbackUrl: 'http://127.0.0.1:${server.port}/fallback.xml.gz',
      forceRefresh: true,
    );
    sw.stop();

    expect(ok, isTrue);
    expect(sw.elapsedMilliseconds, lessThan(3000));
    expect(provider.getCurrentProgram(null, 'CCTV5')?.title, 'Sports Live');
  });
}
