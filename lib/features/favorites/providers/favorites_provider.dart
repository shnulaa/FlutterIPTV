import 'package:flutter/foundation.dart';
import '../../../core/models/channel.dart';
import '../../../core/services/service_locator.dart';

class FavoritesProvider extends ChangeNotifier {
  static const String _favoritesTable = 'favorite_items';

  List<Channel> _favorites = [];
  bool _isLoading = false;
  String? _error;
  int? _activePlaylistId;
  bool _storageReady = false;

  // Getters
  List<Channel> get favorites => _favorites;
  bool get isLoading => _isLoading;
  String? get error => _error;
  int get count => _favorites.length;

  // Set active playlist ID
  void setActivePlaylistId(int playlistId) {
    if (_activePlaylistId != playlistId) {
      _activePlaylistId = playlistId;
      ServiceLocator.log.d('设置激活的播放列表ID: $playlistId');
    }
  }

  /// Ensure the new playlist-scoped favorite storage exists and migrate
  /// existing favorites once. The legacy favorites table is intentionally
  /// left untouched because older playlist refresh code still references it.
  Future<void> _ensureStorage() async {
    if (_storageReady) return;

    final db = ServiceLocator.database.db;
    await db.execute('''
      CREATE TABLE IF NOT EXISTS favorite_items (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        playlist_id INTEGER NOT NULL,
        channel_key TEXT NOT NULL,
        channel_name TEXT NOT NULL,
        channel_url TEXT NOT NULL,
        position INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        UNIQUE(playlist_id, channel_key)
      )
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_favorite_items_playlist
      ON favorite_items(playlist_id, position)
    ''');

    // Migrate legacy channel-id based favorites. Because the new table does
    // not reference channels.id, playlist refreshes can no longer delete the
    // user's favorites when channels are rebuilt.
    try {
      final legacy = await db.rawQuery('''
        SELECT f.position, f.created_at,
               c.playlist_id, c.name, c.url, c.sources
        FROM favorites f
        INNER JOIN channels c ON c.id = f.channel_id
        ORDER BY c.playlist_id, f.position, f.created_at
      ''');

      for (final row in legacy) {
        final playlistId = row['playlist_id'] as int;
        final name = row['name'] as String;
        final url = row['url'] as String;
        final sources = _parseSources(row['sources'] as String?, url);
        final key = _channelKey(name, sources);

        await db.rawInsert('''
          INSERT OR IGNORE INTO favorite_items
            (playlist_id, channel_key, channel_name, channel_url, position, created_at)
          VALUES (?, ?, ?, ?, ?, ?)
        ''', [
          playlistId,
          key,
          name,
          url,
          row['position'] as int? ?? 0,
          row['created_at'] as int? ?? DateTime.now().millisecondsSinceEpoch,
        ]);
      }
    } catch (e) {
      // A brand-new database has no legacy favorites table until v8 creates it;
      // keep the new storage usable even if migration is not applicable.
      ServiceLocator.log.d('迁移旧收藏记录失败（可忽略）: $e');
    }

    _storageReady = true;
  }

  List<String> _parseSources(String? rawSources, String fallbackUrl) {
    if (rawSources == null || rawSources.isEmpty) return [fallbackUrl];
    final sources = rawSources
        .split('|||')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    return sources.isEmpty ? [fallbackUrl] : sources;
  }

  String _canonicalUrl(String value) {
    final raw = value.trim();
    if (raw.isEmpty) return raw;

    try {
      final uri = Uri.parse(raw);
      if (uri.scheme.isEmpty || uri.host.isEmpty) return raw;
      return uri
          .replace(
            scheme: uri.scheme.toLowerCase(),
            host: uri.host.toLowerCase(),
            query: null,
            fragment: null,
          )
          .toString();
    } catch (_) {
      return raw;
    }
  }

  String _normalizeName(String value) {
    return value.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
  }

  /// Stable business identity for a channel. It deliberately does not use
  /// channels.id, because that value changes when a playlist is rebuilt.
  String _channelKey(String name, List<String> sources) {
    final normalizedSources = sources
        .map(_canonicalUrl)
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList()
      ..sort();

    return '${_normalizeName(name)}|${normalizedSources.join('|')}';
  }

  String _channelKeyFor(Channel channel) {
    return _channelKey(channel.name, channel.sources);
  }

  // Load favorites for the current active playlist.
  Future<void> loadFavorites() async {
    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      await _ensureStorage();

      if (_activePlaylistId == null) {
        final playlistResult = await ServiceLocator.database.query(
          'playlists',
          where: 'is_active = ?',
          whereArgs: [1],
          limit: 1,
        );

        if (playlistResult.isNotEmpty) {
          _activePlaylistId = playlistResult.first['id'] as int;
        } else {
          _favorites = [];
          _isLoading = false;
          notifyListeners();
          return;
        }
      }

      final playlistId = _activePlaylistId!;
      ServiceLocator.log.d('加载播放列表 $playlistId 的收藏夹');

      final favoriteRows = await ServiceLocator.database.rawQuery('''
        SELECT channel_key, position, created_at
        FROM $_favoritesTable
        WHERE playlist_id = ?
        ORDER BY position ASC, created_at DESC
      ''', [playlistId]);

      final channelRows = await ServiceLocator.database.rawQuery('''
        SELECT * FROM channels
        WHERE is_active = 1 AND playlist_id = ?
      ''', [playlistId]);

      final channelsByKey = <String, Channel>{};
      for (final row in channelRows) {
        final channel = Channel.fromMap(row);
        channelsByKey.putIfAbsent(_channelKeyFor(channel), () => channel);
      }

      _favorites = <Channel>[];
      for (final row in favoriteRows) {
        final channel = channelsByKey[row['channel_key'] as String];
        if (channel != null) {
          _favorites.add(channel.copyWith(isFavorite: true));
        }
      }

      ServiceLocator.log.d('加载了 ${_favorites.length} 个收藏频道');
      _error = null;
    } catch (e) {
      _error = 'Failed to load favorites: $e';
      _favorites = [];
      ServiceLocator.log.d('加载收藏夹失败: $e');
    }

    _isLoading = false;
    notifyListeners();
  }

  // Check if a channel is favorited in the current playlist.
  bool isFavorite(int channelId) {
    return _favorites.any((c) => c.id == channelId);
  }

  // Add a channel to the current playlist's favorites.
  Future<bool> addFavorite(Channel channel) async {
    if (channel.id == null) return false;

    try {
      await _ensureStorage();
      final playlistId = channel.playlistId;
      _activePlaylistId ??= playlistId;

      if (_activePlaylistId != playlistId) {
        ServiceLocator.log.w(
          '拒绝跨播放列表添加收藏: active=$_activePlaylistId, channel=$playlistId');
        return false;
      }

      final key = _channelKeyFor(channel);
      final exists = await ServiceLocator.database.rawQuery('''
        SELECT id FROM $_favoritesTable
        WHERE playlist_id = ? AND channel_key = ?
        LIMIT 1
      ''', [playlistId, key]);

      if (exists.isNotEmpty) return true;

      final positionResult = await ServiceLocator.database.rawQuery('''
        SELECT COALESCE(MAX(position), -1) AS max_pos
        FROM $_favoritesTable
        WHERE playlist_id = ?
      ''', [playlistId]);
      final nextPosition = (positionResult.first['max_pos'] as int? ?? -1) + 1;

      await ServiceLocator.database.insert(_favoritesTable, {
        'playlist_id': playlistId,
        'channel_key': key,
        'channel_name': channel.name,
        'channel_url': channel.url,
        'position': nextPosition,
        'created_at': DateTime.now().millisecondsSinceEpoch,
      });

      _favorites.add(channel.copyWith(isFavorite: true));
      notifyListeners();
      return true;
    } catch (e) {
      _error = 'Failed to add favorite: $e';
      notifyListeners();
      return false;
    }
  }

  // Remove a channel from the current playlist's favorites.
  Future<bool> removeFavorite(int channelId) async {
    try {
      await _ensureStorage();
      final channel = _favorites.where((c) => c.id == channelId).firstOrNull;
      if (channel == null) return false;

      final key = _channelKeyFor(channel);
      await ServiceLocator.database.delete(
        _favoritesTable,
        where: 'playlist_id = ? AND channel_key = ?',
        whereArgs: [_activePlaylistId, key],
      );

      _favorites.removeWhere((c) => c.id == channelId);
      notifyListeners();
      return true;
    } catch (e) {
      _error = 'Failed to remove favorite: $e';
      notifyListeners();
      return false;
    }
  }

  // Toggle favorite status.
  Future<bool> toggleFavorite(Channel channel) async {
    if (channel.id == null) {
      ServiceLocator.log.d('收藏切换失败: 频道ID为空 - ${channel.name}');
      return false;
    }

    if (isFavorite(channel.id!)) {
      return removeFavorite(channel.id!);
    }
    return addFavorite(channel);
  }

  // Reorder favorites within the current playlist only.
  Future<void> reorderFavorites(int oldIndex, int newIndex) async {
    if (oldIndex == newIndex) return;

    final channel = _favorites.removeAt(oldIndex);
    _favorites.insert(newIndex > oldIndex ? newIndex - 1 : newIndex, channel);

    try {
      for (int i = 0; i < _favorites.length; i++) {
        await ServiceLocator.database.update(
          _favoritesTable,
          {'position': i},
          where: 'playlist_id = ? AND channel_key = ?',
          whereArgs: [_activePlaylistId, _channelKeyFor(_favorites[i])],
        );
      }
    } catch (e) {
      _error = 'Failed to reorder favorites: $e';
    }

    notifyListeners();
  }

  // Clear favorites for the current playlist only.
  Future<void> clearFavorites() async {
    try {
      await _ensureStorage();
      if (_activePlaylistId == null) {
        await loadFavorites();
        return;
      }

      await ServiceLocator.database.delete(
        _favoritesTable,
        where: 'playlist_id = ?',
        whereArgs: [_activePlaylistId],
      );
      _favorites.clear();
      notifyListeners();
    } catch (e) {
      _error = 'Failed to clear favorites: $e';
      notifyListeners();
    }
  }
}
