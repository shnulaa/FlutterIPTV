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
  String? _pendingUrl;
  String? _pendingFallbackUrl;
  bool _pendingSilent = true;
  bool _pendingForceRefresh = false;

  bool get isLoading => _isLoading;
  String? get error => _error;
  DateTime? get lastUpdate => _lastUpdate ?? _epgService.lastUpdate;
  bool get hasData => _epgService.lastUpdate != null;

  EpgProvider() {
    // Load EPG in background without blocking
    _loadEpgIfEnabled();
  }

  Future<void> _loadEpgIfEnabled() async {
    final prefs = ServiceLocator.prefs;
    final enabled = prefs.getBool('enable_epg') ?? true;
    final url = prefs.getString('epg_url');

    if (enabled && url != null && url.isNotEmpty) {
      // Load in background, don't await
      loadEpg(url).then((_) {
        ServiceLocator.log.d('EPG: Background loading completed');
      }).catchError((e) {
        ServiceLocator.log.w('EPG: Background loading failed: $e');
      });
    }
  }

  Future<bool> loadEpg(String url, {String? fallbackUrl, bool silent = true, bool forceRefresh = false}) async {
    // Already loaded for the same URL and not forcing refresh
    if (!forceRefresh && hasData && _loadedUrl == url && !_isLoading) {
      return true;
    }

    // If already loading: skip duplicate same URL, otherwise queue the newer URL (e.g. playlist EPG overriding settings fallback)
    if (_isLoading) {
      if (_loadingUrl == url && !forceRefresh) {
        ServiceLocator.log.d('EPG: Already loading same URL, skipping');
        return false;
      }
      _pendingUrl = url;
      _pendingFallbackUrl = fallbackUrl;
      _pendingSilent = silent;
      _pendingForceRefresh = forceRefresh;
      ServiceLocator.log.d('EPG: Queued EPG URL while current load finishes: $url');
      return false;
    }

    _isLoading = true;
    _loadingUrl = url;
    _error = null;
    
    // Only notify loading spinner if user-initiated
    if (!silent) {
      notifyListeners();
    }

    bool success = false;
    
    try {
      // Try primary URL first
      ServiceLocator.log.d('EPG: Attempting to load from primary URL: $url');
      success = await _epgService.loadFromUrl(
        url,
        forceRefresh: forceRefresh,
        onStaleDataLoaded: () {
          _loadedUrl = url;
          _lastUpdate = _epgService.lastUpdate;
          notifyListeners();
        },
      );
      
      if (success) {
        _loadedUrl = url;
        _lastUpdate = _epgService.lastUpdate ?? DateTime.now();
        ServiceLocator.log.d('EPG: Successfully loaded from primary URL');
      } else if (fallbackUrl != null && fallbackUrl.isNotEmpty && fallbackUrl != url) {
        // If primary failed and fallback is available, try fallback
        ServiceLocator.log.d('EPG: Primary URL failed, trying fallback URL: $fallbackUrl');
        success = await _epgService.loadFromUrl(
          fallbackUrl,
          forceRefresh: forceRefresh,
          onStaleDataLoaded: () {
            _loadedUrl = fallbackUrl;
            _lastUpdate = _epgService.lastUpdate;
            notifyListeners();
          },
        );
        
        if (success) {
          _loadedUrl = fallbackUrl;
          _lastUpdate = _epgService.lastUpdate ?? DateTime.now();
          ServiceLocator.log.d('EPG: Successfully loaded from fallback URL');
        }
      }
      
      if (!success) {
        _error = 'Failed to load EPG data from all sources';
      }
    } catch (e) {
      _error = e.toString();
      ServiceLocator.log.w('EPG: Error loading', error: e);
      success = false;
    } finally {
      _isLoading = false;
      _loadingUrl = null;
      // Always notify UI when EPG data becomes available so Home/Channels cards update immediately!
      if (success || !silent) {
        notifyListeners();
      }
      // Run any queued EPG URL (e.g. playlist-specific EPG that arrived during startup)
      final nextUrl = _pendingUrl;
      if (nextUrl != null) {
        final nextFallback = _pendingFallbackUrl;
        final nextSilent = _pendingSilent;
        final nextForce = _pendingForceRefresh;
        _pendingUrl = null;
        _pendingFallbackUrl = null;
        if (nextForce || nextUrl != _loadedUrl) {
          unawaited(loadEpg(
            nextUrl,
            fallbackUrl: nextFallback,
            silent: nextSilent,
            forceRefresh: nextForce,
          ));
        }
      }
    }
    
    return success;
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

  void clear() {
    _epgService.clear();
    _lastUpdate = null;
    _loadedUrl = null;
    _error = null;
    notifyListeners();
  }

  Future<void> refresh() async {
    final prefs = ServiceLocator.prefs;
    final url = prefs.getString('epg_url');
    if (url != null && url.isNotEmpty) {
      // User-initiated refresh: bypass local disk cache and show loading state
      await loadEpg(url, silent: false, forceRefresh: true);
    }
  }
}
