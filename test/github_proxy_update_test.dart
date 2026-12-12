import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_iptv/core/constants/github_proxy_presets.dart';
import 'package:flutter_iptv/core/i18n/app_strings.dart';
import 'package:flutter_iptv/core/services/service_locator.dart';
import 'package:flutter_iptv/core/services/update_service.dart';
import 'package:flutter_iptv/features/settings/providers/settings_provider.dart';
import 'package:flutter_iptv/features/settings/widgets/github_proxy_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final originalHttpOverrides = HttpOverrides.current;

  setUpAll(() => HttpOverrides.global = null);
  tearDownAll(() => HttpOverrides.global = originalHttpOverrides);

  test('GithubProxyPresets builds deduplicated fallback candidates and strips old prefixes', () {
    expect(GithubProxyPresets.defaultProxy, 'https://gh-proxy.org/');
    expect(GithubProxyPresets.normalizeProxy('https://gh-proxy.org'), 'https://gh-proxy.org/');
    expect(GithubProxyPresets.normalizeProxy(''), '');
    expect(GithubProxyPresets.isValidProxy('https://gh-proxy.org/'), isTrue);
    expect(GithubProxyPresets.isValidProxy(''), isTrue);
    expect(GithubProxyPresets.isValidProxy('ftp://bad.example.com'), isFalse);

    const bakedRelease =
        'https://gh-proxy.org/https://github.com/shnulaa/FlutterIPTV/releases/download/v1.5.41/flutteriptv-Windows-x64-Setup.exe';
    expect(
      GithubProxyPresets.stripProxyPrefix(bakedRelease),
      'https://github.com/shnulaa/FlutterIPTV/releases/download/v1.5.41/flutteriptv-Windows-x64-Setup.exe',
    );

    final candidates = GithubProxyPresets.buildCandidateUris(
      bakedRelease,
      preferredProxy: 'https://ghfast.top',
    );
    expect(
      candidates.first.toString(),
      'https://ghfast.top/https://github.com/shnulaa/FlutterIPTV/releases/download/v1.5.41/flutteriptv-Windows-x64-Setup.exe',
    );
    expect(
      candidates.last.toString(),
      'https://github.com/shnulaa/FlutterIPTV/releases/download/v1.5.41/flutteriptv-Windows-x64-Setup.exe',
    );
    expect(candidates.map((u) => u.toString()).toSet().length, candidates.length);

    // Non-GitHub URLs stay untouched
    final local = GithubProxyPresets.buildCandidateUris(
      'http://127.0.0.1:8080/version.json',
      preferredProxy: 'https://gh-proxy.org/',
    );
    expect(local.single.toString(), 'http://127.0.0.1:8080/version.json');
  });

  test('SettingsProvider defaults GitHub proxy to gh-proxy.org and persists edits', () async {
    SharedPreferences.setMockInitialValues({});
    await ServiceLocator.initPrefs();

    final settings = SettingsProvider();
    addTearDown(settings.dispose);
    expect(settings.githubProxy, 'https://gh-proxy.org/');

    await settings.setGithubProxy('https://hk.gh-proxy.org');
    expect(settings.githubProxy, 'https://hk.gh-proxy.org/');

    final reopened = SettingsProvider();
    addTearDown(reopened.dispose);
    expect(reopened.githubProxy, 'https://hk.gh-proxy.org/');

    // Direct mode (empty string) must stay empty across reload
    await reopened.setGithubProxy('');
    final direct = SettingsProvider();
    addTearDown(direct.dispose);
    expect(direct.githubProxy, '');

    await direct.resetGithubProxy();
    expect(direct.githubProxy, 'https://gh-proxy.org/');
  });

  test('UpdateService falls back across mirrors for version check and download', () async {
    SharedPreferences.setMockInitialValues({});
    await ServiceLocator.initPrefs();
    PackageInfo.setMockInitialValues(
      appName: 'FlutterIPTV',
      packageName: 'FlutterIPTV',
      version: '1.5.40',
      buildNumber: '200',
      buildSignature: '',
    );

    final primaryServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final backupServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final downloads = await Directory.systemTemp.createTemp('flutteriptv-proxy-dl-');
    addTearDown(() async {
      await primaryServer.close(force: true);
      await backupServer.close(force: true);
      if (await downloads.exists()) {
        await downloads.delete(recursive: true);
      }
    });

    final hits = <String>[];
    primaryServer.listen((request) async {
      hits.add('primary:${request.uri.path}');
      request.response.statusCode = HttpStatus.badGateway;
      await request.response.close();
    });

    final payloadBytes = utf8.encode('fake-windows-installer-bytes');
    backupServer.listen((request) async {
      hits.add('backup:${request.uri.path}');
      if (request.uri.path.endsWith('/docs/version.json')) {
        // Deliberately omit charset to verify UTF-8 decoding via bodyBytes
        request.response.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
        request.response.add(utf8.encode(jsonEncode({
          'version': '1.5.41',
          'build': 201,
          'releaseDate': '2026-12-12',
          'assets': {
            'windows':
                'https://gh-proxy.org/https://github.com/shnulaa/FlutterIPTV/releases/download/v1.5.41/flutteriptv-Windows-x64-Setup.exe',
          },
          'changelog': {
            'zh': '修复在线更新中文说明',
          },
        })));
      } else if (request.uri.path.endsWith('flutteriptv-Windows-x64-Setup.exe')) {
        request.response.contentLength = payloadBytes.length;
        request.response.add(payloadBytes);
      } else {
        request.response.statusCode = HttpStatus.notFound;
      }
      await request.response.close();
    });

    final service = UpdateService(
      temporaryDirectory: () async => downloads,
      githubProxyProvider: () => 'http://127.0.0.1:${primaryServer.port}/',
      fallbackProxies: ['http://127.0.0.1:${backupServer.port}/'],
    );

    final update = await service.checkForUpdates(forceCheck: true);
    expect(update, isNotNull);
    expect(update!.version, '1.5.41');
    expect(update.releaseNotes, contains('修复在线更新中文说明'));

    final file = await service.downloadUpdate(update);
    expect(file, isNotNull);
    expect(await file!.readAsBytes(), payloadBytes);
    expect(
      hits,
      [
        'primary:/https://raw.githubusercontent.com/shnulaa/FlutterIPTV/main/docs/version.json',
        'backup:/https://raw.githubusercontent.com/shnulaa/FlutterIPTV/main/docs/version.json',
        'primary:/https://github.com/shnulaa/FlutterIPTV/releases/download/v1.5.41/flutteriptv-Windows-x64-Setup.exe',
        'backup:/https://github.com/shnulaa/FlutterIPTV/releases/download/v1.5.41/flutteriptv-Windows-x64-Setup.exe',
      ],
    );

    // When all mirrors fail, HttpException includes the real HTTP error detail
    final failingService = UpdateService(
      githubProxyProvider: () => 'http://127.0.0.1:${primaryServer.port}/',
      fallbackProxies: const [],
    );
    await expectLater(
      failingService.checkForUpdates(forceCheck: true),
      throwsA(
        isA<HttpException>().having(
          (e) => e.message,
          'message',
          contains('HTTP 502'),
        ),
      ),
    );
  });

  testWidgets('GithubProxyDialog switches mirror preset and saves to SettingsProvider',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.runAsync(ServiceLocator.initPrefs);
    final settings = SettingsProvider();
    addTearDown(settings.dispose);

    await tester.pumpWidget(
      ChangeNotifierProvider<SettingsProvider>.value(
        value: settings,
        child: const MaterialApp(
          locale: Locale('zh'),
          supportedLocales: [Locale('en'), Locale('zh')],
          localizationsDelegates: [
            AppStrings.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          home: Scaffold(body: GithubProxyDialog()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('gh-proxy.org（默认）'), findsOneWidget);
    await tester.tap(find.byType(DropdownButtonFormField<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('edgeone.gh-proxy.org（EdgeOne）').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(settings.githubProxy, 'https://edgeone.gh-proxy.org/');
  });
}
