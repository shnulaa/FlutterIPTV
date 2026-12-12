import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_iptv/core/services/epg_service.dart';
import 'package:flutter_iptv/core/services/service_locator.dart';
import 'package:flutter_iptv/core/utils/epg_channel_matcher.dart';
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

  test('SettingsProvider defaults EPG URL, supports custom edit, and migrates legacy hosts',
      () async {
    SharedPreferences.setMockInitialValues({});
    await ServiceLocator.initPrefs();

    final settings = SettingsProvider();
    addTearDown(settings.dispose);
    expect(
      settings.epgUrl,
      'https://gitee.com/taksssss/tv/raw/main/epg/erw.xml.gz',
    );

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

    // Previous Cloudflare default is migrated once to erw.xml.gz
    SharedPreferences.setMockInitialValues({
      'epg_url': EpgService.previousDefaultEpgUrl,
    });
    await ServiceLocator.initPrefs();
    final migratedFromZsdc = SettingsProvider();
    addTearDown(migratedFromZsdc.dispose);
    expect(migratedFromZsdc.epgUrl, SettingsProvider.defaultEpgUrl);

    // Manual selection of zsdc afterwards is respected on reload
    await migratedFromZsdc.setEpgUrl(EpgService.previousDefaultEpgUrl);
    final explicitZsdc = SettingsProvider();
    addTearDown(explicitZsdc.dispose);
    expect(explicitZsdc.epgUrl, EpgService.previousDefaultEpgUrl);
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

  test('EpgChannelMatcher handles 4K/8K, CCTV4 regions, Phoenix, BRTV, Traditional Chinese, and SDTV',
      () {
    expect(EpgChannelMatcher.normalizeStrict('CCTV-4K 超高清'), 'CCTV4K');
    expect(EpgChannelMatcher.normalizeStrict('CCTV-8K [HDR 50FPS]'), 'CCTV8K');
    expect(EpgChannelMatcher.normalizeStrict('CCTV-4 欧洲'), 'CCTV4欧洲');
    expect(EpgChannelMatcher.normalizeStrict('CCTV-4 美洲'), 'CCTV4美洲');
    expect(EpgChannelMatcher.normalizeStrict('CCTV-4 中文国际'), 'CCTV4');
    expect(EpgChannelMatcher.normalizeStrict('中央一台 (1080P)'), 'CCTV1');
    expect(EpgChannelMatcher.normalizeStrict('央视五+ HD'), 'CCTV5+');
    expect(EpgChannelMatcher.normalizeStrict('CCTV新闻'), 'CCTV13');
    expect(EpgChannelMatcher.normalizeStrict('中国教育电视台1套'), 'CETV1');
    expect(EpgChannelMatcher.normalizeStrict('SDTV HD'), 'SDTV');
    expect(EpgChannelMatcher.normalizeStrict('凤凰卫视中文台 HD'), '凤凰中文');
    expect(EpgChannelMatcher.normalizeStrict('鳳凰衛視資訊臺 [1080P]'), '凤凰资讯');
    expect(EpgChannelMatcher.normalizeStrict('BRTV文艺高清'), '北京文艺');
    expect(EpgChannelMatcher.normalizeStrict('南方卫视'), '大湾区卫视');
    expect(EpgChannelMatcher.normalizeStrict('旅游卫视'), '海南卫视');
    expect(EpgChannelMatcher.normalizeStrict('TVB翡翠台'), '翡翠台');
    expect(EpgChannelMatcher.normalizeStrict('港台电视31'), 'RTHK31');
    expect(EpgChannelMatcher.normalizeStrict('ＣＣＴＶ－５＋'), 'CCTV5+');

    expect(
      EpgChannelMatcher.buildLookupCandidates('CCTV-1 4K HDR'),
      containsAllInOrder(['CCTV14K', 'CCTV1']),
    );
    expect(
      EpgChannelMatcher.buildLookupCandidates('NewTV动作电影 [50FPS]'),
      contains('动作电影'),
    );
    expect(
      EpgChannelMatcher.buildLookupCandidates('CCTV风云足球 HD'),
      contains('风云足球'),
    );
    expect(
      EpgChannelMatcher.buildLookupCandidates('广东珠江频道 4K'),
      contains('广东珠江'),
    );
  });

  test('EpgService avoids numeric ID collisions, keeps multi display-names, and matches erw-style channels',
      () async {
    SharedPreferences.setMockInitialValues({});
    await ServiceLocator.initPrefs();

    final now = DateTime.now();
    final s = _xmlTvTime(now.subtract(const Duration(minutes: 10)));
    final e = _xmlTvTime(now.add(const Duration(minutes: 20)));

    final xml = '''<?xml version="1.0" encoding="UTF-8"?>
<tv>
  <channel id="1"><display-name>CCTV1</display-name></channel>
  <channel id="4"><display-name>CCTV4</display-name></channel>
  <channel id="15"><display-name>CCTV14</display-name></channel>
  <channel id="19"><display-name>CCTV4K</display-name></channel>
  <channel id="20"><display-name>CCTV8K</display-name></channel>
  <channel id="21"><display-name>CCTV4欧洲</display-name></channel>
  <channel id="22"><display-name>CCTV4美洲</display-name></channel>
  <channel id="39"><display-name>湖南卫视</display-name></channel>
  <channel id="75"><display-name>大湾区卫视</display-name></channel>
  <channel id="120"><display-name>大湾区卫视（海外版）</display-name></channel>
  <channel id="127"><display-name>广东珠江</display-name></channel>
  <channel id="300"><display-name>风云足球</display-name></channel>
  <channel id="350"><display-name>动作电影</display-name></channel>
  <channel id="400"><display-name>凤凰中文</display-name><display-name>Phoenix Chinese</display-name></channel>
  <channel id="401"><display-name>凤凰资讯</display-name></channel>
  <programme channel="1" start="$s" stop="$e"><title>CCTV1 Show</title></programme>
  <programme channel="4" start="$s" stop="$e"><title>CCTV4 Asia Show</title></programme>
  <programme channel="15" start="$s" stop="$e"><title>CCTV14 Kids Show</title></programme>
  <programme channel="19" start="$s" stop="$e"><title>CCTV4K UHD Show</title></programme>
  <programme channel="20" start="$s" stop="$e"><title>CCTV8K Show</title></programme>
  <programme channel="21" start="$s" stop="$e"><title>CCTV4 Europe Show</title></programme>
  <programme channel="22" start="$s" stop="$e"><title>CCTV4 America Show</title></programme>
  <programme channel="39" start="$s" stop="$e"><title>Hunan Show</title></programme>
  <programme channel="75" start="$s" stop="$e"><title>GBA Domestic Show</title></programme>
  <programme channel="120" start="$s" stop="$e"><title>GBA Overseas Show</title></programme>
  <programme channel="127" start="$s" stop="$e"><title>Zhujiang Show</title></programme>
  <programme channel="300" start="$s" stop="$e"><title>Football Show</title></programme>
  <programme channel="350" start="$s" stop="$e"><title>Action Movie Show</title></programme>
  <programme channel="400" start="$s" stop="$e"><title>Phoenix Chinese Show</title></programme>
  <programme channel="401" start="$s" stop="$e"><title>Phoenix Info Show</title></programme>
</tv>''';

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response.headers.contentType = ContentType('application', 'gzip');
      request.response.add(GZipCodec().encode(utf8.encode(xml)));
      await request.response.close();
    });

    final service = EpgService();
    service.clear();
    final url = 'http://127.0.0.1:${server.port}/erw-sample.xml.gz';
    expect(await service.loadFromUrl(url, forceRefresh: true), isTrue);

    // Pure-numeric tvg-id "15" from an unrelated playlist must NOT hijack 湖南卫视 to CCTV14
    expect(service.getCurrentProgram('15', '湖南卫视 HD')?.title, 'Hunan Show');
    // Distinct 4K / 8K / 4K-stream channels
    expect(service.getCurrentProgram(null, 'CCTV-4K超高清')?.title, 'CCTV4K UHD Show');
    expect(service.getCurrentProgram(null, 'CCTV-8K')?.title, 'CCTV8K Show');
    expect(service.getCurrentProgram(null, 'CCTV-1 4K HDR')?.title, 'CCTV1 Show');
    // CCTV4 Asia / Europe / America remain distinct (CCTV4美洲 must NOT overwrite CCTV4)
    expect(service.getCurrentProgram(null, 'CCTV-4 中文国际')?.title, 'CCTV4 Asia Show');
    expect(service.getCurrentProgram(null, 'CCTV-4 欧洲')?.title, 'CCTV4 Europe Show');
    expect(service.getCurrentProgram(null, 'CCTV-4 美洲')?.title, 'CCTV4 America Show');
    // Domestic 大湾区卫视 not overwritten by 大湾区卫视（海外版）
    expect(service.getCurrentProgram(null, '南方卫视')?.title, 'GBA Domestic Show');
    expect(service.getCurrentProgram(null, '大湾区卫视（海外版）')?.title, 'GBA Overseas Show');
    // Suffix / brand prefix / CCTV specialty / multi-display-name / Phoenix
    expect(service.getCurrentProgram(null, '广东珠江频道')?.title, 'Zhujiang Show');
    expect(service.getCurrentProgram(null, 'CCTV风云足球')?.title, 'Football Show');
    expect(service.getCurrentProgram(null, 'NewTV动作电影 [1080P]')?.title, 'Action Movie Show');
    expect(service.getCurrentProgram(null, '凤凰卫视中文台')?.title, 'Phoenix Chinese Show');
    expect(service.getCurrentProgram(null, 'Phoenix Chinese')?.title, 'Phoenix Chinese Show');
    expect(service.getCurrentProgram(null, '鳳凰衛視資訊臺')?.title, 'Phoenix Info Show');

    // Wait briefly for disk cache write, then verify reload from disk cache keeps multi display-names
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await server.close(force: true);
    expect(await service.loadFromUrl(url, forceRefresh: false), isTrue);
    expect(service.getCurrentProgram(null, 'Phoenix Chinese')?.title, 'Phoenix Chinese Show');
    expect(service.getCurrentProgram(null, 'CCTV-4K超高清')?.title, 'CCTV4K UHD Show');
  });
}
