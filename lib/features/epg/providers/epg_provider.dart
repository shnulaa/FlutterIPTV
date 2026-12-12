import 'dart:async';
import 'package:flutter/foundation.dart';
import '../../../core/services/epg_service.dart';
import '../../../core/services/service_locator.dart';

class EpgProvider extends ChangeNotifier {
  final EpgService _epgService = EpgService();

  bool _isLoading = false;
  String? _error;
  DateTime? _lastUpdate;
  String? _loadedUrl;
  String? _loadingUrl;
  Completer<bool>? _activeLoadCompleter;
  String? _pendingUrl;
  String? _pendingFallbackUrl;
  bool _pendingSilent = true;
  bool _pendingForceRefresh = false;
  Completer<bool>? _pendingLoadCompleter;
  int _loadEpoch = 0;
  bool _disposed = false;

  bool get isLoading => _isLoading;
  String? get error => _error ?? _epgService.lastError;
  DateTime? get lastUpdate => _lastUpdate ?? _epgService.lastUpdate;
  bool get hasData => _epgService.lastUpdate != null;

  EpgProvider() {
    // Load EPG in background without blocking
    _loadEpgIfEnabled();
  }

  Future<void> _loadEpgIfEnabled() async {
    final prefs = ServiceLocator.prefs;
    final enabled = prefs.getBool('enable_epg') ?? true;
    final saved = prefs.getString('epg_url')?.trim();
    final migratedErwV1 = prefs.getBool('epg_migrated_erw_v1') ?? false;
    final url = (!migratedErwV1 && saved == EpgService.previousDefaultEpgUrl)
        ? EpgService.defaultEpgUrl
        : saved;

    if (enabled &&
        url != null &&
        url.isNotEmpty &&
        !EpgService.isLegacyDeadEpgUrl(url)) {
      // Load in background, don't await
      loadEpg(url).then((_) {
        ServiceLocator.log.d('EPG: Background loading completed');
      }).catchError((e) {
        ServiceLocator.log.w('EPG: Background loading failed: $e');
      });
    }
  }

  Future<bool> loadEpg(
    String url, {
    String? fallbackUrl,
    bool silent = true,
    bool forceRefresh = false,
  }) async {
    if (_disposed) return false;
    final trimmedUrl = url.trim();
    if (trimmedUrl.isEmpty) {
      _error = 'EPG 链接为空';
      return false;
    }

    // Already loaded for the same URL and not forcing refresh
    if (!forceRefresh && hasData && _loadedUrl == trimmedUrl && !_isLoading) {
      return true;
    }

    // If a load is currently in flight, wait for its real result instead of returning false immediately!
    if (_isLoading) {
      if (_loadingUrl == trimmedUrl &&
          !forceRefresh &&
          _activeLoadCompleter != null) {
        ServiceLocator.log
            .d('EPG: Already loading same URL, awaiting in-flight result');
        return _activeLoadCompleter!.future;
      }

      // Queue the newer URL (e.g. user saved a new EPG URL in Settings or playlist EPG overrode fallback)
      if (_pendingLoadCompleter != null &&
          !_pendingLoadCompleter!.isCompleted) {
        _pendingLoadCompleter!.complete(false);
      }
      final pendingCompleter = Completer<bool>();
      _pendingUrl = trimmedUrl;
      _pendingFallbackUrl = fallbackUrl?.trim();
      _pendingSilent = silent;
      _pendingForceRefresh = forceRefresh;
      _pendingLoadCompleter = pendingCompleter;

      // User-initiated load (!silent or forceRefresh): cancel any slow background download immediately
      if (!silent || forceRefresh) {
        ServiceLocator.log.d(
            'EPG: Cancelling in-flight background load for user-requested URL: $trimmedUrl');
        _epgService.cancelActiveLoad();
      } else {
        ServiceLocator.log
            .d('EPG: Queued EPG URL while current load finishes: $trimmedUrl');
      }
      return pendingCompleter.future;
    }

    final currentCompleter = Completer<bool>();
    final epoch = _loadEpoch;
    _activeLoadCompleter = currentCompleter;
    _isLoading = true;
    _loadingUrl = trimmedUrl;
    _error = null;

    // Only notify loading spinner if user-initiated
    if (!silent) {
      notifyListeners();
    }

    bool success = false;

    try {
      // Try primary URL first
      ServiceLocator.log
          .d('EPG: Attempting to load from primary URL: $trimmedUrl');
      success = await _epgService.loadFromUrl(
        trimmedUrl,
        forceRefresh: forceRefresh,
        onStaleDataLoaded: () {
          if (epoch != _loadEpoch) return;
          _loadedUrl = trimmedUrl;
          _lastUpdate = _epgService.lastUpdate;
          notifyListeners();
        },
      );
      if (epoch != _loadEpoch) return false;

      if (success) {
        _loadedUrl = trimmedUrl;
        _lastUpdate = _epgService.lastUpdate ?? DateTime.now();
        ServiceLocator.log.d('EPG: Successfully loaded from primary URL');
      } else if (_pendingUrl == null &&
          fallbackUrl != null &&
          fallbackUrl.trim().isNotEmpty &&
          fallbackUrl.trim() != trimmedUrl) {
        final fb = fallbackUrl.trim();
        ServiceLocator.log
            .d('EPG: Primary URL failed, trying fallback URL: $fb');
        success = await _epgService.loadFromUrl(
          fb,
          forceRefresh: forceRefresh,
          onStaleDataLoaded: () {
            if (epoch != _loadEpoch) return;
            _loadedUrl = fb;
            _lastUpdate = _epgService.lastUpdate;
            notifyListeners();
          },
        );
        if (epoch != _loadEpoch) return false;

        if (success) {
          _loadedUrl = fb;
          _lastUpdate = _epgService.lastUpdate ?? DateTime.now();
          ServiceLocator.log.d('EPG: Successfully loaded from fallback URL');
        }
      }

      if (!success) {
        _error = _epgService.lastError ?? 'EPG 加载失败';
      }
    } catch (e) {
      if (epoch == _loadEpoch) _error = e.toString();
      ServiceLocator.log.w('EPG: Error loading', error: e);
      success = false;
    } finally {
      if (!currentCompleter.isCompleted) {
        currentCompleter.complete(epoch == _loadEpoch && success);
      }
      if (identical(_activeLoadCompleter, currentCompleter)) {
        _isLoading = false;
        _loadingUrl = null;
        _activeLoadCompleter = null;

        notifyListeners();

        if (epoch == _loadEpoch) _runPendingLoad();
      }
    }

    return success;
  }

  void _runPendingLoad() {
    final nextUrl = _pendingUrl;
    final nextCompleter = _pendingLoadCompleter;
    if (nextUrl != null) {
      final nextFallback = _pendingFallbackUrl;
      final nextSilent = _pendingSilent;
      final nextForce = _pendingForceRefresh;
      _pendingUrl = null;
      _pendingFallbackUrl = null;
      _pendingLoadCompleter = null;

      unawaited(() async {
        bool nextSuccess = false;
        try {
          if (!nextForce && nextUrl == _loadedUrl && hasData) {
            nextSuccess = true;
          } else {
            nextSuccess = await loadEpg(
              nextUrl,
              fallbackUrl: nextFallback,
              silent: nextSilent,
              forceRefresh: nextForce,
            );
          }
        } catch (_) {
          nextSuccess = false;
        }
        if (nextCompleter != null && !nextCompleter.isCompleted) {
          nextCompleter.complete(nextSuccess);
        }
      }());
    }
  }

  /// 获取频道当前节目
  EpgProgram? getCurrentProgram(String? channelId, String? channelName) {
    return _epgService.getCurrentProgram(channelId, channelName);
  }

  /// 获取频道下一个节目
  EpgProgram? getNextProgram(String? channelId, String? channelName) {
    return _epgService.getNextProgram(channelId, channelName);
  }

  /// 获取频道今日节目列表
  List<EpgProgram> getTodayPrograms(String? channelId, String? channelName) {
    return _epgService.getTodayPrograms(channelId, channelName);
  }

  List<EpgProgram> getProgramsInRange(
    String? channelId,
    String? channelName,
    DateTime start,
    DateTime end,
  ) =>
      _epgService.getProgramsInRange(channelId, channelName, start, end);

  void clear() {
    _cancelLoads();
    _epgService.clear();
    _lastUpdate = null;
    _loadedUrl = null;
    _error = null;
    notifyListeners();
  }

  void _cancelLoads() {
    _loadEpoch++;
    _isLoading = false;
    _loadingUrl = null;
    _activeLoadCompleter?.complete(false);
    _pendingLoadCompleter?.complete(false);
    _activeLoadCompleter = null;
    _pendingLoadCompleter = null;
    _pendingUrl = null;
    _pendingFallbackUrl = null;
    _epgService.cancelActiveLoad();
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelLoads();
    super.dispose();
  }

  Future<void> refresh() async {
    final prefs = ServiceLocator.prefs;
    final saved = prefs.getString('epg_url')?.trim();
    final url = (saved == null ||
            saved.isEmpty ||
            EpgService.isLegacyDeadEpgUrl(saved))
        ? EpgService.defaultEpgUrl
        : saved;
    // User-initiated refresh: bypass local disk cache and show loading state
    await loadEpg(url, silent: false, forceRefresh: true);
  }
}
