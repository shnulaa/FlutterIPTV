import 'dart:convert';
import 'dart:io';
import 'dart:async';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:path_provider/path_provider.dart';
import 'package:xml/xml.dart';
import 'package:flutter/foundation.dart';
import '../constants/github_proxy_presets.dart';
import '../utils/epg_channel_matcher.dart';
import './service_locator.dart';

/// EPG 节目信息
class EpgProgram {
  final String channelId;
  final String title;
  final String? description;
  final DateTime start;
  final DateTime end;
  final String? category;

  EpgProgram({
    required this.channelId,
    required this.title,
    this.description,
    required this.start,
    required this.end,
    this.category,
  });

  bool get isNow {
    final now = DateTime.now();
    return now.isAfter(start) && now.isBefore(end);
  }

  bool get isNext {
    final now = DateTime.now();
    return start.isAfter(now);
  }

  /// 节目进度 (0.0 - 1.0)
  double get progress {
    final now = DateTime.now();
    if (now.isBefore(start)) return 0.0;
    if (now.isAfter(end)) return 1.0;
    final total = end.difference(start).inSeconds;
    final elapsed = now.difference(start).inSeconds;
    return elapsed / total;
  }

  /// 剩余时间（分钟）
  int get remainingMinutes {
    final now = DateTime.now();
    if (now.isAfter(end)) return 0;
    return end.difference(now).inMinutes;
  }
}

/// EPG 服务 - 解析和管理 EPG 数据
class EpgService {
  static const String defaultEpgUrl =
      'https://gitee.com/taksssss/tv/raw/main/epg/erw.xml.gz';
  static const String previousDefaultEpgUrl =
      'https://epg.zsdc.eu.org/t.xml.gz';
  static const String _legacyDeadEpgHost = 'iptv.liuyanq.dpdns.org';
  static const historyWindow = Duration(days: 7);
  static const futureWindow = Duration(hours: 36);
  static const Duration _connectTimeout = Duration(seconds: 15);
  static const Duration _headerTimeout = Duration(seconds: 20);
  static const Duration _chunkTimeout = Duration(seconds: 25);
  static const Duration _totalDownloadTimeout = Duration(seconds: 60);
  static final EpgService _instance = EpgService._internal();
  factory EpgService() => _instance;
  EpgService._internal();

  static bool isLegacyDeadEpgUrl(String? url) {
    final trimmed = url?.trim();
    if (trimmed == null || trimmed.isEmpty) return false;
    final host = Uri.tryParse(trimmed)?.host.toLowerCase();
    return host == _legacyDeadEpgHost;
  }

  // channelId -> List<EpgProgram>
  final Map<String, List<EpgProgram>> _programs = {};

  // 频道名称映射 (用于匹配与展示)
  final Map<String, String> _channelNames = {};

  // 频道全部别名映射 (channelId -> display-names)
  final Map<String, List<String>> _channelAliases = {};

  // 频道名称索引 (normalizedName -> channelId) 用于快速查找
  final Map<String, String> _nameIndex = {};

  // EPG 查询缓存 (channelKey -> channelId)
  final Map<String, String?> _lookupCache = {};

  DateTime? _lastUpdate;
  bool _isLoading = false;
  String? _lastError;
  HttpClient? _activeClient;
  int _loadGeneration = 0;

  bool get isLoading => _isLoading;
  DateTime? get lastUpdate => _lastUpdate;
  String? get lastError => _lastError;

  /// 中断当前正在下载的 EPG 请求（如用户在设置中保存了新的 EPG 链接时）
  void cancelActiveLoad() {
    _loadGeneration++;
    _isLoading = false;
    try {
      _activeClient?.close(force: true);
    } catch (_) {}
    _activeClient = null;
  }

  /// 获取频道当前节目
  EpgProgram? getCurrentProgram(String? channelId, String? channelName) {
    final programs = _findPrograms(channelId, channelName);
    if (programs == null) return null;

    final now = DateTime.now();
    for (final program in programs) {
      if (now.isAfter(program.start) && now.isBefore(program.end)) {
        return program;
      }
    }
    return null;
  }

  /// 获取频道下一个节目
  EpgProgram? getNextProgram(String? channelId, String? channelName) {
    final programs = _findPrograms(channelId, channelName);
    if (programs == null) return null;

    final now = DateTime.now();
    for (final program in programs) {
      if (program.start.isAfter(now)) {
        return program;
      }
    }
    return null;
  }

  /// 获取频道今日节目列表
  List<EpgProgram> getTodayPrograms(String? channelId, String? channelName) {
    final programs = _findPrograms(channelId, channelName);
    if (programs == null) return [];

    final today = DateTime.now();
    final startOfDay = DateTime(today.year, today.month, today.day);
    final endOfDay = startOfDay.add(const Duration(days: 1));

    return programs
        .where((p) => p.start.isAfter(startOfDay) && p.start.isBefore(endOfDay))
        .toList();
  }

  List<EpgProgram> getProgramsInRange(
    String? channelId,
    String? channelName,
    DateTime start,
    DateTime end,
  ) {
    final programs = _findPrograms(channelId, channelName);
    if (programs == null) return const [];
    return programs
        .where((program) => program.start.isBefore(end) && program.end.isAfter(start))
        .toList();
  }

  String? _lookupIdByNameCandidates(String value) {
    for (final candidate in EpgChannelMatcher.buildLookupCandidates(value)) {
      final foundId = _nameIndex[candidate];
      if (foundId != null && _programs.containsKey(foundId)) {
        return foundId;
      }
    }
    return null;
  }

  List<EpgProgram>? _findPrograms(String? channelId, String? channelName) {
    final trimmedId = channelId?.trim();
    final trimmedName = channelName?.trim();
    final cacheKey = '${trimmedId ?? ''}\u0000${trimmedName ?? ''}';

    if (_lookupCache.containsKey(cacheKey)) {
      final cachedId = _lookupCache[cacheKey];
      if (cachedId != null && _programs.containsKey(cachedId)) {
        return _programs[cachedId];
      }
      return null;
    }

    final hasId = trimmedId != null && trimmedId.isNotEmpty;
    final hasName = trimmedName != null && trimmedName.isNotEmpty;
    final isNumericId = hasId && EpgChannelMatcher.isPureNumericId(trimmedId);

    // 1. Non-numeric tvg-id exact match (e.g. "CCTV5", "CCTV1.cn")
    if (hasId && !isNumericId && _programs.containsKey(trimmedId)) {
      _lookupCache[cacheKey] = trimmedId;
      return _programs[trimmedId];
    }

    // 2. Match by channel display name (strict -> relaxed -> alias candidates).
    //    Runs BEFORE pure-numeric channelId to avoid cross-EPG numeric ID
    //    collisions (e.g. erw.xml.gz uses sequential numeric IDs "1".."510").
    if (hasName) {
      final matchedId = _lookupIdByNameCandidates(trimmedName);
      if (matchedId != null) {
        _lookupCache[cacheKey] = matchedId;
        return _programs[matchedId];
      }
    }

    // 3. Match non-numeric channelId via normalized name/alias candidates
    if (hasId && !isNumericId) {
      final matchedId = _lookupIdByNameCandidates(trimmedId);
      if (matchedId != null) {
        _lookupCache[cacheKey] = matchedId;
        return _programs[matchedId];
      }
    }

    // 4. Last-resort fallback: pure-numeric channelId exact match
    if (isNumericId && _programs.containsKey(trimmedId)) {
      _lookupCache[cacheKey] = trimmedId;
      return _programs[trimmedId];
    }

    _lookupCache[cacheKey] = null;
    return null;
  }

  static const String _cacheFileName = 'epg_cache_v3.json.gz';
  static const Duration _cacheFreshTtl = Duration(hours: 6);
  static const Duration _cacheStaleFallbackTtl = Duration(hours: 24);

  Future<File?> _getCacheFile() async {
    try {
      final tempDir = await getTemporaryDirectory();
      return File('${tempDir.path}/$_cacheFileName');
    } catch (_) {
      return null;
    }
  }

  void _applyParsedResult(Map<String, dynamic> result, DateTime updatedAt) {
    _programs.clear();
    _channelNames.clear();
    _channelAliases.clear();
    _nameIndex.clear();
    _lookupCache.clear();

    _programs.addAll(result['programs'] as Map<String, List<EpgProgram>>);
    _channelNames.addAll(result['channelNames'] as Map<String, String>);
    final aliases = result['channelAliases'] as Map<String, List<String>>?;
    if (aliases != null) {
      _channelAliases.addAll(aliases);
    }
    _nameIndex.addAll(result['nameIndex'] as Map<String, String>);
    _lastUpdate = updatedAt;

    ServiceLocator.log.d(
        'EPG: Loaded ${_programs.length} channels, ${_programs.values.fold(0, (sum, list) => sum + list.length)} programs');
  }

  Future<bool> _tryLoadDiskCache(
    String url, {
    required Duration maxAge,
    required int expectedGeneration,
  }) async {
    try {
      final cacheFile = await _getCacheFile();
      if (cacheFile == null || !await cacheFile.exists()) return false;

      final bytes = await cacheFile.readAsBytes();
      if (bytes.isEmpty) return false;

      final decoded = await compute(_decodeCacheInBackground, {
        'bytes': bytes,
        'expectedUrl': url,
        'maxAgeMs': maxAge.inMilliseconds,
      });
      if (decoded == null || expectedGeneration != _loadGeneration) return false;

      final updatedAtMs = decoded['updatedAtMs'] as int;
      _applyParsedResult(
        decoded,
        DateTime.fromMillisecondsSinceEpoch(updatedAtMs),
      );
      ServiceLocator.log.i('EPG: Loaded from local disk cache');
      return true;
    } catch (e) {
      ServiceLocator.log.d('EPG: Disk cache read skipped: $e');
      return false;
    }
  }

  Future<void> _saveDiskCache(String url, Map<String, dynamic> parsedResult) async {
    try {
      final cacheFile = await _getCacheFile();
      if (cacheFile == null) return;

      final programs = parsedResult['programs'] as Map<String, List<EpgProgram>>;
      final channelNames = parsedResult['channelNames'] as Map<String, String>;
      final channelAliases =
          parsedResult['channelAliases'] as Map<String, List<String>>? ?? {};
      final rawPrograms = <String, List<List<dynamic>>>{};
      for (final entry in programs.entries) {
        rawPrograms[entry.key] = entry.value
            .map((p) => <dynamic>[
                  p.title,
                  p.start.millisecondsSinceEpoch,
                  p.end.millisecondsSinceEpoch,
                  p.description,
                  p.category,
                ])
            .toList();
      }

      final gzipBytes = await compute(_encodeCacheInBackground, {
        'url': url,
        'updatedAtMs': DateTime.now().millisecondsSinceEpoch,
        'channelNames': channelNames,
        'channelAliases': channelAliases,
        'rawPrograms': rawPrograms,
      });
      if (gzipBytes != null && gzipBytes.isNotEmpty) {
        await cacheFile.writeAsBytes(gzipBytes, flush: true);
        ServiceLocator.log.d('EPG: Saved local disk cache (${gzipBytes.length} bytes)');
      }
    } catch (e) {
      ServiceLocator.log.d('EPG: Failed to save disk cache: $e');
    }
  }

  static const String _defaultEpgUserAgent =
      'Mozilla/5.0 (Linux; Android 11; TV) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

  Future<({int statusCode, List<int> bytes, String? error})> _downloadEpgBytes(
    Uri uri, {
    required String userAgent,
    required bool allowBadCert,
    required int expectedGen,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = _connectTimeout
      ..idleTimeout = const Duration(seconds: 15)
      ..autoUncompress = true;
    if (allowBadCert) {
      client.badCertificateCallback = (_, __, ___) => true;
    }
    _activeClient = client;

    Future<({int statusCode, List<int> bytes, String? error})> download() async {
      final request = await client.getUrl(uri).timeout(_connectTimeout);
      request.followRedirects = true;
      request.maxRedirects = 6;
      request.headers.set(HttpHeaders.userAgentHeader, userAgent);
      request.headers.set(HttpHeaders.acceptHeader, 'application/xml, text/xml, application/gzip, */*');

      final response = await request.close().timeout(_headerTimeout);

      if (expectedGen != _loadGeneration) {
        return (statusCode: -1, bytes: const <int>[], error: '已取消旧请求');
      }

      if (response.statusCode != 200) {
        return (
          statusCode: response.statusCode,
          bytes: const <int>[],
          error: 'HTTP ${response.statusCode}',
        );
      }

      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(_chunkTimeout)) {
        if (expectedGen != _loadGeneration) {
          return (statusCode: -1, bytes: const <int>[], error: '已取消旧请求');
        }
        builder.add(chunk);
      }
      return (statusCode: 200, bytes: builder.takeBytes(), error: null);
    }

    try {
      return await download().timeout(_totalDownloadTimeout);
    } on TimeoutException {
      return (statusCode: 0, bytes: const <int>[], error: '请求超时');
    } on TlsException catch (e) {
      return (
        statusCode: -2,
        bytes: const <int>[],
        error: 'SSL证书验证失败: ${e.message}',
      );
    } on SocketException catch (e) {
      return (
        statusCode: 0,
        bytes: const <int>[],
        error: '网络连接失败: ${e.message}',
      );
    } catch (e) {
      return (statusCode: 0, bytes: const <int>[], error: '$e');
    } finally {
      if (identical(_activeClient, client)) {
        _activeClient = null;
      }
      try {
        client.close(force: true);
      } catch (_) {}
    }
  }

  /// 从 URL 加载 EPG 数据（优先读取 6 小时内的本地磁盘缓存；6~24 小时旧缓存先秒出显示再后台静默刷新）
  Future<bool> loadFromUrl(
    String url, {
    bool forceRefresh = false,
    VoidCallback? onStaleDataLoaded,
  }) async {
    final trimmedUrl = url.trim();
    if (trimmedUrl.isEmpty) {
      _lastError = 'EPG 链接为空';
      return false;
    }

    final Uri? uri = Uri.tryParse(trimmedUrl);
    if (uri == null || !uri.hasScheme || (!uri.isScheme('http') && !uri.isScheme('https'))) {
      _lastError = 'EPG 链接格式无效';
      return false;
    }

    if (isLegacyDeadEpgUrl(trimmedUrl)) {
      _lastError = 'EPG 域名已停用';
      return false;
    }

    if (_isLoading) {
      if (!forceRefresh) return false;
      cancelActiveLoad();
    }

    final gen = ++_loadGeneration;
    _isLoading = true;
    _lastError = null;
    bool hasStaleCache = false;

    try {
      if (!forceRefresh) {
        final cacheHit =
            await _tryLoadDiskCache(trimmedUrl, maxAge: _cacheFreshTtl, expectedGeneration: gen);
        if (gen != _loadGeneration) return false;
        if (cacheHit) {
          return true;
        }
        // Stale-while-revalidate: 6h~24h cache still holds +36h programs; display immediately while refreshing
        hasStaleCache = await _tryLoadDiskCache(
          trimmedUrl,
          maxAge: _cacheStaleFallbackTtl,
          expectedGeneration: gen,
        );
        if (gen != _loadGeneration) return false;
        if (hasStaleCache) {
          ServiceLocator.log.i(
              'EPG: Showing cached data (<24h) immediately while refreshing in background');
          onStaleDataLoaded?.call();
        }
      }

      ServiceLocator.log.d('EPG: Loading from $trimmedUrl');

      // 若为 GitHub 链接，自动按用户设置的 GitHub 镜像代理依次加速回退；非 GitHub 链接直接请求
      final candidateUris = GithubProxyPresets.buildCandidateUris(
        trimmedUrl,
        preferredProxy: ServiceLocator.settings?.githubProxy,
      );

      ({int statusCode, List<int> bytes, String? error}) download = (
        statusCode: 0,
        bytes: const <int>[],
        error: 'EPG 链接无效',
      );
      final customUa = ServiceLocator.settings?.userAgent;

      for (int idx = 0; idx < candidateUris.length; idx++) {
        if (gen != _loadGeneration) return false;
        final candidateUri = candidateUris[idx];

        // 优先使用通用浏览器 UA，避免 Cloudflare/部分 EPG 站屏蔽 Wget/1.21.3
        download = await _downloadEpgBytes(
          candidateUri,
          userAgent: _defaultEpgUserAgent,
          allowBadCert: false,
          expectedGen: gen,
        );

        // 老旧电视盒 CA 根证书过期导致 SSL 握手失败时，允许降级重试读取公开 EPG
        if (download.statusCode == -2 && gen == _loadGeneration) {
          ServiceLocator.log
              .w('EPG: TLS handshake failed, retrying with relaxed cert check');
          download = await _downloadEpgBytes(
            candidateUri,
            userAgent: _defaultEpgUserAgent,
            allowBadCert: true,
            expectedGen: gen,
          );
        }

        // 单地址场景下针对偶发超时/断流自动重试 1 次（多镜像场景则直接切下一个镜像）
        if (candidateUris.length == 1 &&
            download.statusCode == 0 &&
            gen == _loadGeneration) {
          ServiceLocator.log
              .w('EPG: Transient network error (${download.error}), retrying once...');
          await Future.delayed(const Duration(milliseconds: 1200));
          if (gen == _loadGeneration) {
            download = await _downloadEpgBytes(
              candidateUri,
              userAgent: _defaultEpgUserAgent,
              allowBadCert: true,
              expectedGen: gen,
            );
          }
        }

        // 若被 403/406 拦截且用户配置了自定义 UA，再换自定义 UA 重试一次
        if ((download.statusCode == 403 || download.statusCode == 406) &&
            customUa != null &&
            customUa.isNotEmpty &&
            customUa != _defaultEpgUserAgent &&
            gen == _loadGeneration) {
          ServiceLocator.log.d('EPG: Retrying with custom UA: $customUa');
          download = await _downloadEpgBytes(
            candidateUri,
            userAgent: customUa,
            allowBadCert: true,
            expectedGen: gen,
          );
        }

        if (download.statusCode == 200 && download.bytes.isNotEmpty) {
          break;
        }
      }

      if (gen != _loadGeneration) {
        return false;
      }

      if (download.statusCode != 200 || download.bytes.isEmpty) {
        _lastError = download.error ?? '下载内容为空 (HTTP ${download.statusCode})';
        ServiceLocator.log.w('EPG: Download failed for $trimmedUrl -> $_lastError');
        return hasStaleCache;
      }

      // 在后台 isolate 中解析 XML 并按时间窗口裁剪（仅保留 -2h ~ +36h 节目，大幅降低内存占用）
      final computeData = {
        'bytes': download.bytes,
      };

      final result = await compute(_parseXmlTvInBackground, computeData);

      if (gen != _loadGeneration) {
        return false;
      }

      if (result != null) {
        _applyParsedResult(result, DateTime.now());
        unawaited(_saveDiskCache(trimmedUrl, result));
        _lastError = null;
        return true;
      }

      _lastError = 'EPG 文件解析失败（非有效 XMLTV 格式）';
      ServiceLocator.log.w('EPG: Parse returned null for $trimmedUrl (${download.bytes.length} bytes)');
      return hasStaleCache;
    } catch (e) {
      if (gen != _loadGeneration) return false;
      _lastError = '$e';
      ServiceLocator.log.w('EPG: Error loading $trimmedUrl: $e');
      return hasStaleCache;
    } finally {
      if (gen == _loadGeneration) {
        _isLoading = false;
      }
    }
  }

  static List<int>? _encodeCacheInBackground(Map<String, dynamic> data) {
    try {
      final jsonStr = jsonEncode(data);
      return GZipCodec().encode(utf8.encode(jsonStr));
    } catch (_) {
      return null;
    }
  }

  static Map<String, dynamic>? _decodeCacheInBackground(
      Map<String, dynamic> input) {
    try {
      final bytes = input['bytes'] as List<int>;
      final expectedUrl = input['expectedUrl'] as String;
      final maxAgeMs = input['maxAgeMs'] as int;

      final decompressed = GZipCodec().decode(bytes);
      final map = jsonDecode(utf8.decode(decompressed)) as Map<String, dynamic>;

      if (map['url'] != expectedUrl) return null;
      final updatedAtMs = map['updatedAtMs'] as int?;
      if (updatedAtMs == null) return null;

      final now = DateTime.now();
      if (now.millisecondsSinceEpoch - updatedAtMs > maxAgeMs) {
        return null;
      }

      final windowStart = now.subtract(historyWindow);
      final channelNames = <String, String>{};
      final channelAliases = <String, List<String>>{};
      final rawNames = map['channelNames'] as Map<String, dynamic>? ?? {};
      for (final entry in rawNames.entries) {
        final name = entry.value?.toString() ?? '';
        if (name.isEmpty) continue;
        channelNames[entry.key] = name;
      }
      final rawAliases = map['channelAliases'] as Map<String, dynamic>? ?? {};
      for (final entry in rawAliases.entries) {
        final list = (entry.value as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .where((s) => s.isNotEmpty)
            .toList();
        if (list.isNotEmpty) {
          channelAliases[entry.key] = list;
          channelNames.putIfAbsent(entry.key, () => list.first);
        }
      }
      for (final entry in channelNames.entries) {
        channelAliases.putIfAbsent(entry.key, () => [entry.value]);
      }
      final nameIndex = _buildNameIndexStatic(channelAliases);

      final programs = <String, List<EpgProgram>>{};
      final rawPrograms = map['rawPrograms'] as Map<String, dynamic>? ?? {};
      for (final entry in rawPrograms.entries) {
        final rawList = entry.value as List<dynamic>? ?? const [];
        final list = <EpgProgram>[];
        for (final item in rawList) {
          if (item is! List || item.length < 3) continue;
          final start = DateTime.fromMillisecondsSinceEpoch(item[1] as int);
          final end = DateTime.fromMillisecondsSinceEpoch(item[2] as int);
          if (end.isBefore(windowStart)) continue;
          list.add(EpgProgram(
            channelId: entry.key,
            title: item[0] as String? ?? '',
            start: start,
            end: end,
            description: item.length > 3 ? item[3] as String? : null,
            category: item.length > 4 ? item[4] as String? : null,
          ));
        }
        if (list.isNotEmpty) {
          programs[entry.key] = list;
        }
      }

      if (programs.isEmpty) return null;
      return {
        'updatedAtMs': updatedAtMs,
        'programs': programs,
        'channelNames': channelNames,
        'channelAliases': channelAliases,
        'nameIndex': nameIndex,
      };
    } catch (_) {
      return null;
    }
  }

  /// 在后台 isolate 中快速单遍流式解析 XMLTV（支持 .xml / .xml.gz / 双层 gzip / .zip，避免大文件构建完整 DOM 树）
  static Map<String, dynamic>? _parseXmlTvInBackground(
      Map<String, dynamic> data) {
    try {
      var bytes = data['bytes'] as List<int>;
      if (bytes.isEmpty) return null;

      // 解压 Gzip（最多 2 层，兼容 CDN 重复压缩）
      for (int i = 0; i < 2; i++) {
        if (bytes.length >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b) {
          bytes = GZipCodec().decode(bytes);
        } else {
          break;
        }
      }

      // 解压 ZIP（兼容部分国内源提供的 e.xml.zip / epg.zip）
      if (bytes.length >= 4 &&
          bytes[0] == 0x50 &&
          bytes[1] == 0x4b &&
          bytes[2] == 0x03 &&
          bytes[3] == 0x04) {
        final archive = ZipDecoder().decodeBytes(bytes);
        ArchiveFile? xmlEntry;
        for (final file in archive) {
          if (file.isFile && file.name.toLowerCase().endsWith('.xml')) {
            xmlEntry = file;
            break;
          }
        }
        if (xmlEntry == null) {
          for (final file in archive) {
            if (file.isFile) {
              xmlEntry = file;
              break;
            }
          }
        }
        if (xmlEntry != null && xmlEntry.content is List<int>) {
          bytes = xmlEntry.content as List<int>;
        }
      }

      final content = _decodeContentStatic(bytes);
      if (content.isEmpty || !content.contains('<')) return null;

      final now = DateTime.now();
      final windowStart = now.subtract(historyWindow);
      final windowEnd = now.add(futureWindow);

      var fastResult = _parseXmlTvFast(content, windowStart, windowEnd);
      if (fastResult != null) {
        final parsedPrograms =
            fastResult['programs'] as Map<String, List<EpgProgram>>;
        // 若解析出频道但当前窗口内 0 个节目（例如电视系统时间偏差或 EPG 文件略陈旧），放宽时间窗口到前后 7 天重试
        if (parsedPrograms.isEmpty) {
          final wideResult = _parseXmlTvFast(
            content,
            now.subtract(const Duration(days: 7)),
            now.add(const Duration(days: 7)),
          );
          if (wideResult != null) {
            fastResult = wideResult;
          }
        }
        return fastResult;
      }

      // 兜底：若遇到极端非标准 XML 结构，再回退到 XmlDocument 解析
      return _parseXmlTvDomFallback(content, windowStart, windowEnd);
    } catch (e) {
      return null;
    }
  }

  /// 零 DOM 分配的单遍线性 XMLTV 解析器：先判断节目时间窗口，跳过 80%+ 过期/远期节目
  static Map<String, dynamic>? _parseXmlTvFast(
    String content,
    DateTime windowStart,
    DateTime windowEnd,
  ) {
    final programs = <String, List<EpgProgram>>{};
    final channelNames = <String, String>{};
    final channelAliases = <String, List<String>>{};

    final len = content.length;
    int pos = 0;

    while (pos < len) {
      final lt = content.indexOf('<', pos);
      if (lt < 0 || lt + 8 >= len) break;

      final nextChar = content.codeUnitAt(lt + 1);

      // <channel ...>
      if (nextChar == 0x63 /* 'c' */ &&
          content.startsWith('<channel', lt) &&
          _isTagDelimiter(content, lt + 8)) {
        final openEnd = content.indexOf('>', lt + 8);
        if (openEnd < 0) break;

        final isSelfClosing = content.codeUnitAt(openEnd - 1) == 0x2F /* '/' */;
        final attrs = content.substring(lt + 8, isSelfClosing ? openEnd - 1 : openEnd);
        final id = _extractXmlAttr(attrs, 'id');

        int nextPos = openEnd + 1;
        final displayNames = <String>[];
        if (!isSelfClosing) {
          final closeIdx = content.indexOf('</channel>', openEnd + 1);
          if (closeIdx < 0) break;
          if (id != null && id.isNotEmpty) {
            final body = content.substring(openEnd + 1, closeIdx);
            displayNames.addAll(_extractAllChildTagTexts(body, 'display-name'));
          }
          nextPos = closeIdx + 10;
        }
        if (id != null && id.isNotEmpty) {
          final attrName = _extractXmlAttr(attrs, 'display-name')?.trim();
          if (attrName != null &&
              attrName.isNotEmpty &&
              !displayNames.contains(attrName)) {
            displayNames.add(attrName);
          }
          final aliases = channelAliases.putIfAbsent(id, () => <String>[]);
          for (final name in displayNames) {
            if (!aliases.contains(name)) aliases.add(name);
          }
          if (aliases.isNotEmpty) {
            channelNames.putIfAbsent(id, () => aliases.first);
          }
        }
        pos = nextPos;
        continue;
      }

      // <programme ...> or <program ...>
      if (nextChar == 0x70 /* 'p' */) {
        int tagNameLen = 0;
        String closeTag = '';
        if (content.startsWith('<programme', lt) && _isTagDelimiter(content, lt + 10)) {
          tagNameLen = 10;
          closeTag = '</programme>';
        } else if (content.startsWith('<program', lt) && _isTagDelimiter(content, lt + 8)) {
          tagNameLen = 8;
          closeTag = '</program>';
        }

        if (tagNameLen > 0) {
          final openEnd = content.indexOf('>', lt + tagNameLen);
          if (openEnd < 0) break;

          final isSelfClosing = content.codeUnitAt(openEnd - 1) == 0x2F /* '/' */;
          final closeIdx = isSelfClosing ? openEnd : content.indexOf(closeTag, openEnd + 1);
          if (closeIdx < 0) break;
          final nextPos = isSelfClosing ? openEnd + 1 : closeIdx + closeTag.length;

          // 先解析 start / stop，不在 -2h ~ +36h 窗口内直接跳过，零对象分配
          final attrs = content.substring(lt + tagNameLen, isSelfClosing ? openEnd - 1 : openEnd);
          final startStr = _extractXmlAttr(attrs, 'start');
          final stopStr = _extractXmlAttr(attrs, 'stop');
          if (startStr != null && stopStr != null) {
            final start = _parseDateTimeStatic(startStr);
            final end = _parseDateTimeStatic(stopStr);
            if (start != null &&
                end != null &&
                !end.isBefore(windowStart) &&
                !start.isAfter(windowEnd)) {
              final channelId = _extractXmlAttr(attrs, 'channel');
              if (channelId != null && channelId.isNotEmpty) {
                final body = isSelfClosing
                    ? ''
                    : content.substring(openEnd + 1, closeIdx);
                final title = isSelfClosing
                    ? ''
                    : (_extractChildTagText(body, 'title') ?? '');
                final desc = isSelfClosing
                    ? null
                    : _extractChildTagText(body, 'desc');
                final category = isSelfClosing
                    ? null
                    : _extractChildTagText(body, 'category');

                programs.putIfAbsent(channelId, () => []).add(
                  EpgProgram(
                    channelId: channelId,
                    title: title,
                    description: desc,
                    start: start,
                    end: end,
                    category: category,
                  ),
                );
              }
            }
          }
          pos = nextPos;
          continue;
        }
      }

      pos = lt + 1;
    }

    if (programs.isEmpty && channelNames.isEmpty) {
      return null;
    }

    // Ensure channels that appear only in <programme channel="..."> (no <channel> tag)
    // are still indexed when their IDs are meaningful names.
    for (final id in programs.keys) {
      channelAliases.putIfAbsent(id, () => const <String>[]);
    }

    for (final programList in programs.values) {
      programList.sort((a, b) => a.start.compareTo(b.start));
    }

    final nameIndex = _buildNameIndexStatic(channelAliases);

    return {
      'programs': programs,
      'channelNames': channelNames,
      'channelAliases': channelAliases,
      'nameIndex': nameIndex,
    };
  }

  static bool _isTagDelimiter(String s, int idx) {
    if (idx >= s.length) return false;
    final c = s.codeUnitAt(idx);
    return c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x3E || c == 0x2F;
  }

  static String? _extractXmlAttr(String attrs, String name) {
    final nameLen = name.length;
    int searchFrom = 0;
    while (searchFrom < attrs.length) {
      final idx = attrs.indexOf(name, searchFrom);
      if (idx < 0) return null;
      // Ensure attribute boundary (preceded by whitespace or start)
      if (idx > 0) {
        final prev = attrs.codeUnitAt(idx - 1);
        if (prev != 0x20 && prev != 0x09 && prev != 0x0A && prev != 0x0D) {
          searchFrom = idx + nameLen;
          continue;
        }
      }
      int eq = idx + nameLen;
      while (eq < attrs.length && attrs.codeUnitAt(eq) == 0x20) {
        eq++;
      }
      if (eq >= attrs.length || attrs.codeUnitAt(eq) != 0x3D /* '=' */) {
        searchFrom = idx + nameLen;
        continue;
      }
      eq++;
      while (eq < attrs.length && attrs.codeUnitAt(eq) == 0x20) {
        eq++;
      }
      if (eq >= attrs.length) return null;
      final quote = attrs.codeUnitAt(eq);
      if (quote != 0x22 /* '"' */ && quote != 0x27 /* "'" */) {
        searchFrom = eq;
        continue;
      }
      final valStart = eq + 1;
      final valEnd = attrs.indexOf(quote == 0x22 ? '"' : "'", valStart);
      if (valEnd < 0) return null;
      return _unescapeXml(attrs.substring(valStart, valEnd));
    }
    return null;
  }

  static String? _extractChildTagText(String body, String tagName) {
    final openNeedle = '<$tagName';
    int searchFrom = 0;
    while (searchFrom < body.length) {
      final openIdx = body.indexOf(openNeedle, searchFrom);
      if (openIdx < 0) return null;
      final afterName = openIdx + openNeedle.length;
      if (!_isTagDelimiter(body, afterName)) {
        searchFrom = afterName;
        continue;
      }
      final tagEnd = body.indexOf('>', afterName);
      if (tagEnd < 0) return null;
      if (body.codeUnitAt(tagEnd - 1) == 0x2F /* '/' */) return '';
      final closeNeedle = '</$tagName>';
      final closeIdx = body.indexOf(closeNeedle, tagEnd + 1);
      if (closeIdx < 0) return null;
      var raw = body.substring(tagEnd + 1, closeIdx);
      if (raw.startsWith('<![CDATA[') && raw.endsWith(']]>')) {
        return raw.substring(9, raw.length - 3);
      }
      return _unescapeXml(raw);
    }
    return null;
  }

  static List<String> _extractAllChildTagTexts(String body, String tagName) {
    final results = <String>[];
    final openNeedle = '<$tagName';
    final closeNeedle = '</$tagName>';
    int searchFrom = 0;
    while (searchFrom < body.length) {
      final openIdx = body.indexOf(openNeedle, searchFrom);
      if (openIdx < 0) break;
      final afterName = openIdx + openNeedle.length;
      if (!_isTagDelimiter(body, afterName)) {
        searchFrom = afterName;
        continue;
      }
      final tagEnd = body.indexOf('>', afterName);
      if (tagEnd < 0) break;
      if (body.codeUnitAt(tagEnd - 1) == 0x2F /* '/' */) {
        searchFrom = tagEnd + 1;
        continue;
      }
      final closeIdx = body.indexOf(closeNeedle, tagEnd + 1);
      if (closeIdx < 0) break;
      var raw = body.substring(tagEnd + 1, closeIdx);
      if (raw.startsWith('<![CDATA[') && raw.endsWith(']]>')) {
        raw = raw.substring(9, raw.length - 3);
      } else {
        raw = _unescapeXml(raw);
      }
      final trimmed = raw.trim();
      if (trimmed.isNotEmpty && !results.contains(trimmed)) {
        results.add(trimmed);
      }
      searchFrom = closeIdx + closeNeedle.length;
    }
    return results;
  }

  /// Build channel name index in two passes so primary display-names always
  /// win over secondary/relaxed aliases and pure-numeric IDs never pollute
  /// name matching.
  static Map<String, String> _buildNameIndexStatic(
    Map<String, List<String>> channelAliases,
  ) {
    final primaryIndex = <String, String>{};
    final secondaryIndex = <String, String>{};

    for (final entry in channelAliases.entries) {
      final id = entry.key;
      final aliases = entry.value;

      for (final displayName in aliases) {
        final primary = EpgChannelMatcher.normalizeStrict(displayName);
        if (primary.isNotEmpty) {
          primaryIndex.putIfAbsent(primary, () => id);
        }
        for (final sec in EpgChannelMatcher.buildSecondaryIndexKeys(displayName)) {
          secondaryIndex.putIfAbsent(sec, () => id);
        }
      }

      if (!EpgChannelMatcher.isPureNumericId(id)) {
        final idPrimary = EpgChannelMatcher.normalizeStrict(id);
        if (idPrimary.isNotEmpty) {
          secondaryIndex.putIfAbsent(idPrimary, () => id);
        }
        for (final sec in EpgChannelMatcher.buildSecondaryIndexKeys(id)) {
          secondaryIndex.putIfAbsent(sec, () => id);
        }
      }
    }

    for (final entry in secondaryIndex.entries) {
      primaryIndex.putIfAbsent(entry.key, () => entry.value);
    }
    return primaryIndex;
  }

  static String _unescapeXml(String input) {
    if (!input.contains('&')) return input;
    var out = input
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'");
    if (out.contains('&#')) {
      out = out.replaceAllMapped(RegExp(r'&#(x?[0-9a-fA-F]+);'), (m) {
        final code = m.group(1)!;
        final value = code.startsWith('x') || code.startsWith('X')
            ? int.tryParse(code.substring(1), radix: 16)
            : int.tryParse(code);
        return value != null ? String.fromCharCode(value) : m.group(0)!;
      });
    }
    return out;
  }

  static Map<String, dynamic>? _parseXmlTvDomFallback(
    String content,
    DateTime windowStart,
    DateTime windowEnd,
  ) {
    final document = XmlDocument.parse(content);
    final tv = document.findElements('tv').firstOrNull;
    if (tv == null) return null;

    final programs = <String, List<EpgProgram>>{};
    final channelNames = <String, String>{};
    final channelAliases = <String, List<String>>{};

    for (final channel in tv.findElements('channel')) {
      final id = channel.getAttribute('id');
      if (id == null || id.isEmpty) continue;
      final aliases = channelAliases.putIfAbsent(id, () => <String>[]);
      for (final el in channel.findElements('display-name')) {
        final text = el.innerText.trim();
        if (text.isNotEmpty && !aliases.contains(text)) {
          aliases.add(text);
        }
      }
      final attrName = channel.getAttribute('display-name')?.trim();
      if (attrName != null &&
          attrName.isNotEmpty &&
          !aliases.contains(attrName)) {
        aliases.add(attrName);
      }
      if (aliases.isNotEmpty) {
        channelNames.putIfAbsent(id, () => aliases.first);
      }
    }

    final programmes = tv.findElements('programme').toList();
    programmes.addAll(tv.findElements('program'));
    for (final programme in programmes) {
      final channelId = programme.getAttribute('channel');
      final startStr = programme.getAttribute('start');
      final stopStr = programme.getAttribute('stop');
      if (channelId == null || startStr == null || stopStr == null) continue;

      final start = _parseDateTimeStatic(startStr);
      final end = _parseDateTimeStatic(stopStr);
      if (start == null || end == null) continue;
      if (end.isBefore(windowStart) || start.isAfter(windowEnd)) continue;

      final title =
          programme.findElements('title').firstOrNull?.innerText ?? '';
      final desc = programme.findElements('desc').firstOrNull?.innerText;
      final category =
          programme.findElements('category').firstOrNull?.innerText;

      programs.putIfAbsent(channelId, () => []).add(
        EpgProgram(
          channelId: channelId,
          title: title,
          description: desc,
          start: start,
          end: end,
          category: category,
        ),
      );
    }

    for (final id in programs.keys) {
      channelAliases.putIfAbsent(id, () => const <String>[]);
    }

    for (final programList in programs.values) {
      programList.sort((a, b) => a.start.compareTo(b.start));
    }

    final nameIndex = _buildNameIndexStatic(channelAliases);

    return {
      'programs': programs,
      'channelNames': channelNames,
      'channelAliases': channelAliases,
      'nameIndex': nameIndex,
    };
  }

  static DateTime? _parseDateTimeStatic(String str) {
    // Fast path without RegExp allocation (handles "20261130000700 +0800", "20261130000700", "202611300007 +0800")
    final s = str.trim();
    if (s.length < 12) return null;
    try {
      final year = int.parse(s.substring(0, 4));
      final month = int.parse(s.substring(4, 6));
      final day = int.parse(s.substring(6, 8));
      final hour = int.parse(s.substring(8, 10));
      final minute = int.parse(s.substring(10, 12));
      int second = 0;
      int tzStart = 12;
      if (s.length >= 14) {
        final parsedSec = int.tryParse(s.substring(12, 14));
        if (parsedSec != null) {
          second = parsedSec;
          tzStart = 14;
        }
      }

      // Check optional timezone offset like "+0800" or "-0500"
      if (s.length >= tzStart + 5) {
        final rest = s.substring(tzStart).trim();
        if (rest.length >= 5 && (rest[0] == '+' || rest[0] == '-')) {
          final sign = rest[0] == '+' ? 1 : -1;
          final tzH = int.tryParse(rest.substring(1, 3));
          final tzM = int.tryParse(rest.substring(3, 5));
          if (tzH != null && tzM != null) {
            final utc = DateTime.utc(year, month, day, hour, minute, second)
                .subtract(Duration(hours: sign * tzH, minutes: sign * tzM));
            return utc.toLocal();
          }
        }
      }
      return DateTime(year, month, day, hour, minute, second);
    } catch (_) {
      return null;
    }
  }

  /// 快速解码 XML 内容：优先单次 UTF-8 严格解码，修复旧代码 `!content.contains('')` 永远为 false 导致 3 倍内存解码的 Bug
  static String _decodeContentStatic(List<int> bytes) {
    try {
      return utf8.decode(bytes);
    } catch (_) {
      return utf8.decode(bytes, allowMalformed: true);
    }
  }

  void clear() {
    cancelActiveLoad();
    _programs.clear();
    _channelNames.clear();
    _channelAliases.clear();
    _nameIndex.clear();
    _lookupCache.clear();
    _lastUpdate = null;
    _lastError = null;
    unawaited(_clearDiskCache());
  }

  Future<void> _clearDiskCache() async {
    try {
      final cacheFile = await _getCacheFile();
      if (cacheFile != null && await cacheFile.exists()) {
        await cacheFile.delete();
      }
    } catch (_) {}
  }
}
