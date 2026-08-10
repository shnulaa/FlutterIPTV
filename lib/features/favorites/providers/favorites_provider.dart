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

  List<Channel> get favorites => _favorites;
  bool get isLoading => _isLoading;
  String? get error => _error;
  int get count => _favorites.length;

  void setActivePlaylistId(int playlistId) {
    if (_activePlaylistId != playlistId) {
      _activePlaylistId = playlistId;
      ServiceLocator.log.d('设置激活的播放列表ID: $playlistId');
    }
  }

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

    // One-time migration from the old channel-id based favorites table.
    // The new table has no foreign key to channels.id, so rebuilding a
    // playlist cannot delete the user's favorites.
    try {
      final legacy = await db.rawQuery('''
        SELECT f.position, f.created_at,
               c.playlist_id, c.name, c.url, c.sources
        FROM favorites f
        INNER JOIN channels c ON c.id = f.channel_id
        ORDER BY c.playlist_id, f.position, f.created_at
      ''');

      final nextPositions = <int, int>{};
      for (final row in legacy) {
        final playlistId = row['playlist_id'] as int;
        final name = row['name'] as String;
        final url = row['url'] as String;
        final sources = _parseSources(row['sources'] as String?, url);
        final key = _channelKey(name, sources);
        final position = nextPositions[playlistId] ?? 0;
        nextPositions[playlistId] = position + 1;

        await db.rawInsert('''
          INSERT OR IGNORE INTO favorite_items
            (playlist_id, channel_key, channel_name, channel_url, position, created_at)
          VALUES (?, ?, ?, ?, ?, ?)
        ''', [
          playlistId,
          key,
          name,
          url,
          position,
          row['created_at'] as int? ?? DateTime.now().millisecondsSinceEpoch,
        ]);
      }

      // Prevent deleted favorites from being resurrected by a later migration.
      // The new provider no longer writes to the legacy table.
      await db.delete('favorites');
    } catch (e) {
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
      return uri.replace(
        scheme: uri.scheme.toLowerCase(),
        host: uri.host.toLowerCase(),
        query: null,
        fragment: null,
      ).toString();
    } catch (_) {
      return raw;
    }
  }

  String _normalizeName(String value) {
    return value.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
  }

  /// Stable business identity; deliberately independent from channels.id.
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

  String _legacyChannelKey(Channel channel) {
    return '${_normalizeName(channel.name)}|${_canonicalUrl(channel.url)}';
  }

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
      final favoriteRows = await ServiceLocator.database.rawQuery('''
        SELECT channel_key, channel_name, channel_url, position, created_at
        FROM $_favoritesTable
        WHERE playlist_id = ?
        ORDER BY position ASC, created_at DESC
      ''', [playlistId]);

      final channelRows = await ServiceLocator.database.rawQuery('''
        SELECT * FROM channels
        WHERE is_active = 1 AND playlist_id = ?
      ''', [playlistId]);

      final channelsByKey = <String, Channel>{};
      final channelsByLegacyKey = <String, Channel>{};
      final uniqueChannelsByName = <String, Channel>{};
      final duplicateNames = <String>{};

      for (final row in channelRows) {
        final channel = Channel.fromMap(row);
        channelsByKey.putIfAbsent(_channelKeyFor(channel), () => channel);
        channelsByLegacyKey.putIfAbsent(_legacyChannelKey(channel), () => channel);

        final nameKey = _normalizeName(channel.name);
        if (uniqueChannelsByName.containsKey(nameKey)) {
          duplicateNames.add(nameKey);
        } else {
          uniqueChannelsByName[nameKey] = channel;
        }
      }
      for (final duplicateName in duplicateNames) {
        uniqueChannelsByName.remove(duplicateName);
      }

      _favorites = <Channel>[];
      for (final row in favoriteRows) {
        final storedKey = row['channel_key'] as String;
        final storedName = row['channel_name'] as String? ?? '';
        final storedUrl = row['channel_url'] as String? ?? '';

        // Primary match: stable identity including all sources.
        Channel? channel = channelsByKey[storedKey];

        // Fallback: name + canonical primary URL. This handles playlists that
        // keep the same channel but change their source list composition.
        if (channel == null && storedName.isNotEmpty && storedUrl.isNotEmpty) {
          channel = channelsByLegacyKey[
            '${_normalizeName(storedName)}|${_canonicalUrl(storedUrl)}'
          ];
        }

        // Last-resort fallback only when the name is unique in this playlist.
        if (channel == null && storedName.isNotEmpty) {
          channel = uniqueChannelsByName[_normalizeName(storedName)];
        }

        if (channel != null) {
          _favorites.add(channel.copyWith(isFavorite: true));
        }
      }

      _error = null;
      ServiceLocator.log.d('加载了 ${_favorites.length} 个收藏频道');
    } catch (e) {
      _error = 'Failed to load favorites: $e';
      _favorites = [];
      ServiceLocator.log.d('加载收藏夹失败: $e');
    }

    _isLoading = false;
    notifyListeners();
  }

  bool isFavorite(int channelId) {
    return _favorites.any((c) => c.id == channelId);
  }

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

  Future<bool> removeFavorite(int channelId) async {
    try {
      await _ensureStorage();
      Channel? channel;
      for (final item in _favorites) {
        if (item.id == channelId) {
          channel = item;
          break;
        }
      }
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
