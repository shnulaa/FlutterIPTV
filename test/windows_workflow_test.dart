import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_iptv/core/models/app_update.dart';
import 'package:flutter_iptv/core/models/channel.dart';
import 'package:flutter_iptv/core/models/playlist.dart';
import 'package:flutter_iptv/core/services/service_locator.dart';
import 'package:flutter_iptv/core/services/update_service.dart';
import 'package:flutter_iptv/features/epg/providers/epg_provider.dart';
import 'package:flutter_iptv/features/favorites/providers/favorites_provider.dart';
import 'package:flutter_iptv/features/playlist/providers/playlist_provider.dart';
import 'package:flutter_iptv/features/settings/providers/settings_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final originalHttpOverrides = HttpOverrides.current;

  setUpAll(() async {
    HttpOverrides.global = null;
    directory =
        await Directory.systemTemp.createTemp('flutteriptv-workflow-test-');
    messenger.setMockMethodCallHandler(paths, (_) async => directory.path);
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
    await ServiceLocator.init();
  });

  tearDownAll(() async {
    HttpOverrides.global = originalHttpOverrides;
    await ServiceLocator.dispose();
    messenger.setMockMethodCallHandler(paths, null);
    if (directory.parent.absolute.path == Directory.systemTemp.absolute.path) {
      await directory.delete(recursive: true);
    }
  });

  test('playlist aggregates stay current and only latest selection is active',
      () async {
    final backup = File('${directory.path}/existing.m3u');
    await backup.writeAsString('#EXTM3U');
    final db = ServiceLocator.database;
    final original = Playlist(name: 'A', backupPath: backup.path);
    final other = Playlist(name: 'B', backupPath: backup.path);
    final firstId = await db.insert('playlists', original.toMap());
    final secondId = await db.insert('playlists', other.toMap());
    final first = original.copyWith(id: firstId);
    final second = other.copyWith(id: secondId);
    for (final name in ['One', 'Two']) {
      await db.insert(
        'channels',
        Channel(
          playlistId: secondId,
          name: name,
          url: 'https://example.com/$name',
          groupName: 'Sports',
        ).toMap(),
      );
    }

    final playlists = PlaylistProvider();
    final favorites = FavoritesProvider();
    addTearDown(playlists.dispose);
    addTearDown(favorites.dispose);
    await playlists.loadPlaylists();
    final callbacks = <int>[];
    await Future.wait([
      playlists.setActivePlaylist(first, onPlaylistChanged: callbacks.add),
      playlists.setActivePlaylist(second,
          onPlaylistChanged: callbacks.add, favoritesProvider: favorites),
    ]);
    expect(callbacks, [secondId]);
    expect(playlists.activePlaylist?.channelCount, 2);
    expect(playlists.activePlaylist?.groupCount, 1);
    final active = await db.query('playlists', where: 'is_active = 1');
    expect(active.single['id'], secondId);

    final channels = (await db
            .query('channels', where: 'playlist_id = ?', whereArgs: [secondId]))
        .map(Channel.fromMap)
        .toList();
    for (final channel in channels) {
      expect(await favorites.addFavorite(channel), isTrue);
    }
    expect(favorites.isFavorite(channels.last.id!), isTrue);
    await favorites.reorderFavorites(0, 2);
    await favorites.loadFavorites();
    expect(favorites.favorites.map((channel) => channel.id),
        channels.reversed.map((channel) => channel.id));
    final outdated = favorites.loadFavorites();
    favorites.setActivePlaylistId(firstId);
    await Future.wait([outdated, favorites.loadFavorites()]);
    expect(favorites.favorites, isEmpty);
    expect(favorites.isFavorite(channels.last.id!), isFalse);

    await db.update('playlists', {'name': 'Renamed'},
        where: 'id = ?', whereArgs: [secondId]);
    await playlists.loadPlaylists();
    expect(playlists.activePlaylist?.name, 'Renamed');
  });

  test('clearing EPG drops both the active request and the queued URL',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final requested = Completer<void>();
    final release = Completer<void>();
    final seen = <String>[];
    server.listen((request) async {
      seen.add(request.uri.path);
      if (!requested.isCompleted) requested.complete();
      await release.future;
      try {
        await request.response.close();
      } catch (_) {}
    });
    final provider = EpgProvider();
    try {
      final origin = 'http://127.0.0.1:${server.port}';
      final active = provider.loadEpg('$origin/active.xml', forceRefresh: true);
      await requested.future.timeout(const Duration(seconds: 5));
      final queued = provider.loadEpg('$origin/queued.xml');
      provider.clear();
      release.complete();
      expect(await queued.timeout(const Duration(seconds: 5)), isFalse);
      expect(await active.timeout(const Duration(seconds: 5)), isFalse);
      expect(seen, ['/active.xml']);
      expect(provider.hasData, isFalse);
      expect(provider.isLoading, isFalse);
    } finally {
      if (!release.isCompleted) release.complete();
      await server.close(force: true);
      provider.dispose();
    }
  });

  test('a failed background EPG load notifies listeners that loading ended',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final provider = EpgProvider();
    addTearDown(provider.dispose);
    addTearDown(() => server.close(force: true));
    server.listen((request) {
      request.response.statusCode = HttpStatus.notFound;
      request.response.close();
    });
    final notifications = <bool>[];
    provider.addListener(() => notifications.add(provider.isLoading));

    expect(
      await provider.loadEpg('http://127.0.0.1:${server.port}/missing.xml'),
      isFalse,
    );
    expect(notifications, [false]);
    expect(provider.error, contains('404'));
  });

  test(
      'same playlist refresh shares work and separate lists keep their EPG URL',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final started = Completer<void>();
    final release = Completer<void>();
    final paths = <String>[];
    const guide = 'https://example.com/fixture.xml';
    server.listen((request) async {
      paths.add(request.uri.path);
      if (request.uri.path == '/fixture.m3u') {
        if (!started.isCompleted) started.complete();
        await release.future;
        request.response.write(
          '#EXTM3U url-tvg="$guide"\n#EXTINF:-1,First\nhttps://example.com/first.m3u8\n',
        );
      } else {
        request.response.write('Second,https://example.com/second.m3u8\n');
      }
      await request.response.close();
    });
    final backup = File('${directory.path}/fixture.m3u');
    await backup.writeAsString('#EXTM3U');
    final db = ServiceLocator.database;
    final provider = PlaylistProvider();
    final base = 'http://127.0.0.1:${server.port}';
    final one = Playlist(
        name: 'M3U', url: '$base/fixture.m3u', backupPath: backup.path);
    final two = Playlist(
        name: 'TXT', url: '$base/fixture.txt', backupPath: backup.path);
    final first = one.copyWith(id: await db.insert('playlists', one.toMap()));
    final second = two.copyWith(id: await db.insert('playlists', two.toMap()));
    try {
      final refresh = provider.refreshPlaylist(first, silent: true);
      final duplicate = provider.refreshPlaylist(first, silent: true);
      expect(identical(refresh, duplicate), isTrue);
      await started.future.timeout(const Duration(seconds: 5));
      release.complete();
      expect(await refresh, isTrue);
      expect(await provider.refreshPlaylist(second, silent: true), isTrue);
      expect(paths, ['/fixture.m3u', '/fixture.txt']);
      final byId = {for (final item in provider.playlists) item.id: item};
      expect(byId[first.id]?.epgUrl, guide);
      expect(byId[second.id]?.epgUrl, isNull);
    } finally {
      if (!release.isCompleted) release.complete();
      await server.close(force: true);
      provider.dispose();
    }
  });

  test('cancelling an update aborts the stream and removes the partial file',
      () async {
    final downloads = await directory.createTemp('cancel-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final release = Completer<void>();
    server.listen((request) async {
      try {
        request.response.contentLength = 6;
        request.response.bufferOutput = false;
        request.response.add([1, 2, 3]);
        await request.response.flush();
        await release.future;
        request.response.add([4, 5, 6]);
        await request.response.close();
      } catch (_) {}
    });

    final progress = Completer<void>();
    final cancel = Completer<void>();
    try {
      final service = UpdateService(temporaryDirectory: () async => downloads);
      final result = service.downloadUpdate(
        _update(server.port),
        cancel: cancel.future,
        onProgress: (value) {
          if (!progress.isCompleted && value > 0) progress.complete();
        },
      );
      await progress.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => fail('The first chunk never reached the updater'),
      );
      cancel.complete();
      expect(
        await result.timeout(
          const Duration(seconds: 5),
          onTimeout: () => fail('The updater did not stop after cancellation'),
        ),
        isNull,
      );
      expect(await downloads.list().toList(), isEmpty);
    } finally {
      if (!cancel.isCompleted) cancel.complete();
      release.complete();
      await server.close(force: true);
    }
  });

  test(
      'a truncated installer is discarded before it can be offered for install',
      () async {
    final downloads = await directory.createTemp('truncated-');
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final response = ascii.encode(
      'HTTP/1.1 200 OK\r\nContent-Length: 20\r\nConnection: close\r\n\r\nshort',
    );
    server.listen((socket) {
      socket.listen((_) async {
        socket.add(response);
        await socket.flush();
        await socket.close();
      });
    });
    try {
      final service = UpdateService(temporaryDirectory: () async => downloads);
      expect(await service.downloadUpdate(_update(server.port)), isNull);
      expect(await downloads.list().toList(), isEmpty);
    } finally {
      await server.close();
    }
  });

  test('manual update check distinguishes an HTTP error from no newer release',
      () async {
    PackageInfo.setMockInitialValues(
      appName: 'FlutterIPTV',
      packageName: 'FlutterIPTV',
      version: '1.5.35',
      buildNumber: '195',
      buildSignature: '',
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var status = 503;
    server.listen((request) async {
      request.response.statusCode = status;
      if (status == 200) {
        request.response.write(jsonEncode({
          'version': '1.5.35',
          'build': 195,
          'releaseDate': '2026-12-07',
          'assets': {'windows': 'https://example.com/setup.exe'},
          'changelog': {'zh': '', 'en': ''},
        }));
      }
      await request.response.close();
    });
    final service = UpdateService(
      versionUri: Uri.parse('http://127.0.0.1:${server.port}/version.json'),
    );
    try {
      await expectLater(service.checkForUpdates(forceCheck: true),
          throwsA(isA<HttpException>()));
      status = 200;
      expect(await service.checkForUpdates(forceCheck: true), isNull);
    } finally {
      await server.close(force: true);
    }
  });

  test('a stalled update body times out and releases its partial download',
      () async {
    final downloads = await directory.createTemp('stalled-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final release = Completer<void>();
    server.listen((request) async {
      try {
        request.response
          ..bufferOutput = false
          ..contentLength = 6
          ..add([1, 2, 3]);
        await request.response.flush();
        await release.future;
        await request.response.close();
      } catch (_) {}
    });

    try {
      final service = UpdateService(
        temporaryDirectory: () async => downloads,
        downloadTimeout: const Duration(milliseconds: 350),
      );
      final progress = <double>[];
      final file = await service
          .downloadUpdate(_update(server.port), onProgress: progress.add)
          .timeout(const Duration(seconds: 5));
      expect(progress, [0.5]);
      expect(file, isNull);
      expect(await downloads.list().toList(), isEmpty);
    } finally {
      release.complete();
      await server.close(force: true);
    }
  });

  test(
      'split layout and explicit single mode persist between settings instances',
      () async {
    final settings = SettingsProvider();
    addTearDown(settings.dispose);
    await settings.saveLastMultiScreen([4, null, 8], 2,
        sourceIndexes: [1, 0, 3]);
    final reopened = SettingsProvider();
    addTearDown(reopened.dispose);
    expect(reopened.lastPlayMode, 'multi');
    expect(reopened.lastMultiScreenChannels, [4, null, 8, null]);
    expect(reopened.lastMultiScreenSourceIndexes, [1, 0, 3, 0]);
    expect(reopened.activeScreenIndex, 2);
    await reopened.saveLastSingleChannel(8);
    final single = SettingsProvider();
    addTearDown(single.dispose);
    expect(single.lastPlayMode, 'single');
    expect(single.lastChannelId, 8);
  });
}

AppUpdate _update(int port) => AppUpdate(
      version: '2.0.0',
      build: 200,
      releaseNotes: '',
      downloadUrl: 'http://127.0.0.1:$port/setup.exe',
      assets: {},
      releaseDate: DateTime(2026, 12, 7),
    );
