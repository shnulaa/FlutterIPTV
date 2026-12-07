import 'package:flutter/foundation.dart';
import '../../../core/models/channel.dart';
import '../../../core/services/service_locator.dart';

class FavoritesProvider extends ChangeNotifier {
  static const String _favoritesTable = 'favorite_items';

  List<Channel> _favorites = [];
  final _favoriteIds = <int>{};
  int _loadRequest = 0;
  bool _isReordering = false;
  bool _disposed = false;
  bool _isLoading = false;
  String? _error;
  int? _activePlaylistId;
  bool _storageReady = false;

  List<Channel> get favorites => _favorites;
  bool get isLoading => _isLoading;
  String? get error => _error;
  int get count => _favorites.length;

  /// Only changes the selected playlist here. PlaylistProvider owns the
  /// selection event and calls loadFavorites() after the database active flag
  /// and channel list have been updated.
  void setActivePlaylistId(int playlistId) {
    if (_activePlaylistId == playlistId) return;
    _activePlaylistId = playlistId;
    _loadRequest++;
    _isLoading = false;
    _replaceFavorites([]);
    _error = null;
    ServiceLocator.log.d('设置激活的播放列表ID: $playlistId');
    notifyListeners();
  }

  Future<void> _ensureStorage() async {
    if (_storageReady) return;

    // Schema creation/migration is owned by DatabaseHelper. This method only
    // performs the one-time data migration from the legacy favorites table.
    final db = ServiceLocator.database.db;

    // Remove favorites belonging to playlists that no longer exist.
    await db.delete(
      _favoritesTable,
      where: 'playlist_id NOT IN (SELECT id FROM playlists)',
    );

    // Migrate legacy channel-id based favorites once. Migration is considered
    // successful only when every legacy row has been processed; otherwise the
    // old table is deliberately retained to avoid data loss.
    try {
      final legacy = await db.rawQuery('''
        SELECT f.position, f.created_at,
               c.playlist_id, c.name, c.url, c.sources
        FROM favorites f
        INNER JOIN channels c ON c.id = f.channel_id
        ORDER BY c.playlist_id, f.position, f.created_at
      ''');

      final nextPositions = <int, int>{};
      var migrationSucceeded = true;

      for (final row in legacy) {
        final playlistId = row['playlist_id'] as int;
        final name = row['name'] as String;
        final url = row['url'] as String;
        final sources = _parseSources(row['sources'] as String?, url);
        final key = _channelKey(name, sources);
        final position = nextPositions[playlistId] ?? 0;
        nextPositions[playlistId] = position + 1;

        try {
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
        } catch (e) {
          migrationSucceeded = false;
          ServiceLocator.log.e('迁移收藏记录失败: $name', error: e);
          break;
        }
      }

      if (migrationSucceeded) {
        await db.delete('favorites');
      } else {
        ServiceLocator.log.w('收藏迁移未完成，保留旧 favorites 表以避免数据丢失');
      }
    } catch (e) {
      // A fresh database may not have the legacy table yet. In that case the
      // new storage remains fully usable and no destructive action is taken.
      ServiceLocator.log.d('迁移旧收藏记录未执行: $e');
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
    if (_disposed) return;
    final request = ++_loadRequest;
    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      await _ensureStorage();
      if (request != _loadRequest) return;

      if (_activePlaylistId == null) {
        final playlistResult = await ServiceLocator.database.query(
          'playlists',
          where: 'is_active = ?',
          whereArgs: [1],
          limit: 1,
        );
        if (request != _loadRequest) return;

        if (playlistResult.isNotEmpty) {
          _activePlaylistId = playlistResult.first['id'] as int;
        } else {
          _replaceFavorites([]);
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
      if (request != _loadRequest) return;
      if (favoriteRows.isEmpty) {
        _replaceFavorites([]);
        return;
      }

      final channelRows = await ServiceLocator.database.rawQuery('''
        SELECT * FROM channels
        WHERE is_active = 1 AND playlist_id = ?
      ''', [playlistId]);
      if (request != _loadRequest) return;

      final channelsByKey = <String, Channel>{};
      final channelsByLegacyKey = <String, Channel>{};
      final uniqueChannelsByName = <String, Channel>{};
      final duplicateNames = <String>{};

      for (final row in channelRows) {
        final channel = Channel.fromMap(row);
        channelsByKey.putIfAbsent(_channelKeyFor(channel), () => channel);
        channelsByLegacyKey.putIfAbsent(
            _legacyChannelKey(channel), () => channel);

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

      final resolved = <Channel>[];
      final resolvedKeys = <String>{};
      for (final row in favoriteRows) {
        final storedKey = row['channel_key'] as String;
        final storedName = row['channel_name'] as String? ?? '';
        final storedUrl = row['channel_url'] as String? ?? '';

        Channel? channel = channelsByKey[storedKey];

        if (channel == null && storedName.isNotEmpty && storedUrl.isNotEmpty) {
          channel = channelsByLegacyKey[
              '${_normalizeName(storedName)}|${_canonicalUrl(storedUrl)}'];
        }

        if (channel == null && storedName.isNotEmpty) {
          channel = uniqueChannelsByName[_normalizeName(storedName)];
        }

        if (channel != null) {
          final resolvedKey = _channelKeyFor(channel);
          if (resolvedKeys.add(resolvedKey)) {
            resolved.add(channel.copyWith(isFavorite: true));
          }
        }
      }

      _replaceFavorites(resolved);
      _error = null;
      ServiceLocator.log.d('加载了 ${_favorites.length} 个收藏频道');
    } catch (e) {
      if (request != _loadRequest) return;
      _error = 'Failed to load favorites: $e';
      ServiceLocator.log.d('加载收藏夹失败: $e');
    } finally {
      if (request == _loadRequest) {
        _isLoading = false;
        notifyListeners();
      }
    }
  }

  void _replaceFavorites(List<Channel> favorites) {
    _favorites = favorites;
    _favoriteIds
      ..clear()
      ..addAll(favorites.map((channel) => channel.id).whereType<int>());
  }

  bool isFavorite(int channelId) => _favoriteIds.contains(channelId);

  Future<bool> addFavorite(Channel channel) async {
    if (channel.id == null) return false;

    try {
      await _ensureStorage();
      final playlistId = channel.playlistId;
      _activePlaylistId ??= playlistId;

      if (_activePlaylistId != playlistId) {
        ServiceLocator.log
            .w('拒绝跨播放列表添加收藏: active=$_activePlaylistId, channel=$playlistId');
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

      if (!_disposed && _activePlaylistId == playlistId) {
        _replaceFavorites([..._favorites, channel.copyWith(isFavorite: true)]);
        notifyListeners();
      }
      return true;
    } catch (e) {
      _error = 'Failed to add favorite: $e';
      if (!_disposed) notifyListeners();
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
      final playlistId = channel.playlistId;

      final key = _channelKeyFor(channel);
      await ServiceLocator.database.delete(
        _favoritesTable,
        where: 'playlist_id = ? AND channel_key = ?',
        whereArgs: [playlistId, key],
      );

      if (!_disposed && _activePlaylistId == playlistId) {
        _replaceFavorites(_favorites.where((c) => c.id != channelId).toList());
        notifyListeners();
      }
      return true;
    } catch (e) {
      _error = 'Failed to remove favorite: $e';
      if (!_disposed) notifyListeners();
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
    final playlistId = _activePlaylistId;
    final initial = _favorites;
    if (_disposed ||
        _isReordering ||
        playlistId == null ||
        oldIndex < 0 ||
        oldIndex >= initial.length ||
        newIndex < 0 ||
        newIndex > initial.length) return;
    final target = newIndex > oldIndex ? newIndex - 1 : newIndex;
    if (target == oldIndex) return;
    final reordered = List<Channel>.of(initial);
    final channel = reordered.removeAt(oldIndex);
    reordered.insert(target, channel);
    _isReordering = true;
    try {
      final batch = ServiceLocator.database.db.batch();
      for (int i = 0; i < reordered.length; i++) {
        batch.update(
          _favoritesTable,
          {'position': i},
          where: 'playlist_id = ? AND channel_key = ?',
          whereArgs: [playlistId, _channelKeyFor(reordered[i])],
        );
      }
      await batch.commit(noResult: true);
      if (_disposed || _activePlaylistId != playlistId) return;
      if (!identical(initial, _favorites)) {
        await loadFavorites();
        return;
      }
      _replaceFavorites(reordered);
      _error = null;
      notifyListeners();
    } catch (e) {
      if (!_disposed && _activePlaylistId == playlistId) {
        _error = 'Failed to reorder favorites: $e';
        notifyListeners();
      }
    } finally {
      _isReordering = false;
    }
  }

  Future<void> clearFavorites() async {
    try {
      await _ensureStorage();
      final playlistId = _activePlaylistId;
      if (playlistId == null) {
        await loadFavorites();
        return;
      }

      await ServiceLocator.database.delete(
        _favoritesTable,
        where: 'playlist_id = ?',
        whereArgs: [playlistId],
      );
      if (!_disposed && _activePlaylistId == playlistId) {
        _replaceFavorites([]);
        notifyListeners();
      }
    } catch (e) {
      _error = 'Failed to clear favorites: $e';
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _loadRequest++;
    super.dispose();
  }
}
