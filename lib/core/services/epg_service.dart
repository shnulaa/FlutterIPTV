import 'dart:convert';
import 'dart:io';
import 'dart:async';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:xml/xml.dart';
import 'package:flutter/foundation.dart';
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
  static final EpgService _instance = EpgService._internal();
  factory EpgService() => _instance;
  EpgService._internal();

  // channelId -> List<EpgProgram>
  final Map<String, List<EpgProgram>> _programs = {};

  // 频道名称映射 (用于匹配)
  final Map<String, String> _channelNames = {};

  // 频道名称索引 (normalizedName -> channelId) 用于快速查找
  final Map<String, String> _nameIndex = {};

  // EPG 查询缓存 (channelKey -> channelId)
  final Map<String, String?> _lookupCache = {};

  DateTime? _lastUpdate;
  bool _isLoading = false;

  bool get isLoading => _isLoading;
  DateTime? get lastUpdate => _lastUpdate;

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

  List<EpgProgram>? _findPrograms(String? channelId, String? channelName) {
    // 生成缓存 key
    final cacheKey = '${channelId ?? ''}_${channelName ?? ''}';

    // 检查缓存
    if (_lookupCache.containsKey(cacheKey)) {
      final cachedId = _lookupCache[cacheKey];
      if (cachedId != null && _programs.containsKey(cachedId)) {
        return _programs[cachedId];
      }
      return null;
    }

    // 先用 channelId 查找
    if (channelId != null &&
        channelId.isNotEmpty &&
        _programs.containsKey(channelId)) {
      _lookupCache[cacheKey] = channelId;
      return _programs[channelId];
    }

    // 用频道名称索引快速查找
    if (channelName != null && channelName.isNotEmpty) {
      final normalizedName = _normalizeName(channelName);

      if (_nameIndex.containsKey(normalizedName)) {
        final foundId = _nameIndex[normalizedName]!;
        _lookupCache[cacheKey] = foundId;
        return _programs[foundId];
      }

      // 尝试用 channelId 作为名称查找
      if (channelId != null && channelId.isNotEmpty) {
        final normalizedId = _normalizeName(channelId);
        if (_nameIndex.containsKey(normalizedId)) {
          final foundId = _nameIndex[normalizedId]!;
          _lookupCache[cacheKey] = foundId;
          return _programs[foundId];
        }
      }
    }

    // 缓存未找到的结果
    _lookupCache[cacheKey] = null;
    return null;
  }

  /// 规范化频道名称，用于智能匹配
  /// 参考台标服务的匹配逻辑
  String _normalizeName(String name) {
    String normalized = name.toUpperCase();

    // 1. 先去除空格、横线、下划线（保留 + 号），统一格式
    normalized = normalized.replaceAll(RegExp(r'[-\s_]+'), '');

    // 2. 特殊处理：CCTV01 -> CCTV1
    normalized = normalized.replaceAllMapped(
      RegExp(r'CCTV0*(\d+)'),
      (match) => 'CCTV${match.group(1)}',
    );

    // 3. 去除英文后缀
    normalized = normalized.replaceAll(RegExp(r'(HD|4K|8K|FHD|UHD|SD)'), '');

    // 4. 去除中文后缀（匹配末尾的修饰词）
    normalized = normalized.replaceAll(
      RegExp(r'(高清|超清|蓝光|高码率|低码率|标清|频道)$'),
      '',
    );

    // 5. 特殊处理 CCTV 频道：去除中文描述（如 CCTV1综合 -> CCTV1）
    normalized = normalized.replaceAllMapped(
      RegExp(r'(CCTV\d+\+?)[\u4e00-\u9fa5]+'),
      (match) => match.group(1)!,
    );

    // 6. 特殊处理：保留"卫视"
    if (!normalized.endsWith('卫视') && name.toUpperCase().contains('卫视')) {
      // 如果原名包含卫视但被去掉了，加回来
      final wsMatch = RegExp(r'(.+?)卫视')
          .firstMatch(name.toUpperCase().replaceAll(RegExp(r'[-\s_]+'), ''));
      if (wsMatch != null) {
        normalized = '${wsMatch.group(1)!}卫视';
      }
    }

    // 7. 去除卫视后缀的修饰词
    normalized = normalized.replaceAll(
      RegExp(r'(卫视)(高清|超清)$'),
      r'$1',
    );

    return normalized;
  }

  static const String _cacheFileName = 'epg_cache_v1.json.gz';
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
    _nameIndex.clear();
    _lookupCache.clear();

    _programs.addAll(result['programs'] as Map<String, List<EpgProgram>>);
    _channelNames.addAll(result['channelNames'] as Map<String, String>);
    _nameIndex.addAll(result['nameIndex'] as Map<String, String>);
    _lastUpdate = updatedAt;

    ServiceLocator.log.d(
        'EPG: Loaded ${_programs.length} channels, ${_programs.values.fold(0, (sum, list) => sum + list.length)} programs');
  }

  Future<bool> _tryLoadDiskCache(String url, {required Duration maxAge}) async {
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
      if (decoded == null) return false;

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

  /// 从 URL 加载 EPG 数据（优先读取 6 小时内的本地磁盘缓存；6~24 小时旧缓存先秒出显示再后台静默刷新）
  Future<bool> loadFromUrl(
    String url, {
    bool forceRefresh = false,
    VoidCallback? onStaleDataLoaded,
  }) async {
    if (_isLoading) return false;
    _isLoading = true;
    bool hasStaleCache = false;

    try {
      if (!forceRefresh) {
        final cacheHit = await _tryLoadDiskCache(url, maxAge: _cacheFreshTtl);
        if (cacheHit) {
          return true;
        }
        // Stale-while-revalidate: 6h~24h cache still holds +36h programs; display immediately while refreshing
        hasStaleCache =
            await _tryLoadDiskCache(url, maxAge: _cacheStaleFallbackTtl);
        if (hasStaleCache) {
          ServiceLocator.log.i(
              'EPG: Showing cached data (<24h) immediately while refreshing in background');
          onStaleDataLoaded?.call();
        }
      }

      ServiceLocator.log.d('EPG: Loading from $url');
      final userAgent = ServiceLocator.settings?.userAgent ?? 'Wget/1.21.3';

      final response = await http.get(
        Uri.parse(url),
        headers: {
          'User-Agent': userAgent,
          'Accept-Encoding': 'gzip',
        },
      ).timeout(const Duration(seconds: 30));

      if (response.statusCode != 200) {
        ServiceLocator.log.d('EPG: HTTP error ${response.statusCode}');
        return hasStaleCache;
      }

      // 在后台 isolate 中解析 XML 并按时间窗口裁剪（仅保留 -2h ~ +36h 节目，大幅降低内存占用）
      final computeData = {
        'bytes': response.bodyBytes,
      };

      final result = await compute(_parseXmlTvInBackground, computeData);

      if (result != null) {
        _applyParsedResult(result, DateTime.now());
        unawaited(_saveDiskCache(url, result));
        return true;
      }
      return hasStaleCache;
    } catch (e) {
      ServiceLocator.log.d('EPG: Error loading: $e');
      return hasStaleCache;
    } finally {
      _isLoading = false;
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

      final windowStart = now.subtract(const Duration(hours: 2));
      final channelNames = <String, String>{};
      final nameIndex = <String, String>{};
      final rawNames = map['channelNames'] as Map<String, dynamic>? ?? {};
      for (final entry in rawNames.entries) {
        final name = entry.value?.toString() ?? '';
        if (name.isEmpty) continue;
        channelNames[entry.key] = name;
        nameIndex[_normalizeNameStatic(name)] = entry.key;
        nameIndex[_normalizeNameStatic(entry.key)] = entry.key;
      }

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
        'nameIndex': nameIndex,
      };
    } catch (_) {
      return null;
    }
  }

  /// 在后台 isolate 中快速单遍流式解析 XMLTV（避免 6MB XML 构建完整 DOM 树导致老电视卡顿 15-40 秒）
  static Map<String, dynamic>? _parseXmlTvInBackground(
      Map<String, dynamic> data) {
    try {
      final bytes = data['bytes'] as List<int>;
      final hasGzipMagic =
          bytes.length >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b;

      String content;
      if (hasGzipMagic) {
        final decompressed = GZipCodec().decode(bytes);
        content = _decodeContentStatic(decompressed);
      } else {
        content = _decodeContentStatic(bytes);
      }

      final now = DateTime.now();
      final windowStart = now.subtract(const Duration(hours: 2));
      final windowEnd = now.add(const Duration(hours: 36));

      final fastResult = _parseXmlTvFast(content, windowStart, windowEnd);
      if (fastResult != null) {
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
    final nameIndex = <String, String>{};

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
        String? displayName;
        if (!isSelfClosing) {
          final closeIdx = content.indexOf('</channel>', openEnd + 1);
          if (closeIdx < 0) break;
          if (id != null && id.isNotEmpty) {
            displayName = _extractChildTagText(content, openEnd + 1, closeIdx, 'display-name');
          }
          nextPos = closeIdx + 10;
        }
        if (id != null && id.isNotEmpty) {
          displayName ??= _extractXmlAttr(attrs, 'display-name');
          if (displayName != null && displayName.isNotEmpty) {
            channelNames[id] = displayName;
            nameIndex[_normalizeNameStatic(displayName)] = id;
            nameIndex[_normalizeNameStatic(id)] = id;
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
                final title = isSelfClosing
                    ? ''
                    : (_extractChildTagText(content, openEnd + 1, closeIdx, 'title') ?? '');
                final desc = isSelfClosing
                    ? null
                    : _extractChildTagText(content, openEnd + 1, closeIdx, 'desc');
                final category = isSelfClosing
                    ? null
                    : _extractChildTagText(content, openEnd + 1, closeIdx, 'category');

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

    for (final programList in programs.values) {
      programList.sort((a, b) => a.start.compareTo(b.start));
    }

    return {
      'programs': programs,
      'channelNames': channelNames,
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

  static String? _extractChildTagText(String content, int from, int to, String tagName) {
    final openNeedle = '<$tagName';
    final openIdx = content.indexOf(openNeedle, from);
    if (openIdx < 0 || openIdx >= to) return null;
    if (!_isTagDelimiter(content, openIdx + openNeedle.length)) return null;
    final tagEnd = content.indexOf('>', openIdx + openNeedle.length);
    if (tagEnd < 0 || tagEnd >= to) return null;
    if (content.codeUnitAt(tagEnd - 1) == 0x2F /* '/' */) return '';
    final closeNeedle = '</$tagName>';
    final closeIdx = content.indexOf(closeNeedle, tagEnd + 1);
    if (closeIdx < 0 || closeIdx > to) return null;
    var raw = content.substring(tagEnd + 1, closeIdx);
    if (raw.startsWith('<![CDATA[') && raw.endsWith(']]>')) {
      return raw.substring(9, raw.length - 3);
    }
    return _unescapeXml(raw);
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
    final nameIndex = <String, String>{};

    for (final channel in tv.findElements('channel')) {
      final id = channel.getAttribute('id');
      if (id == null) continue;
      var displayName =
          channel.findElements('display-name').firstOrNull?.innerText;
      displayName ??= channel.getAttribute('display-name');
      if (displayName != null) {
        channelNames[id] = displayName;
        nameIndex[_normalizeNameStatic(displayName)] = id;
        nameIndex[_normalizeNameStatic(id)] = id;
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

    for (final programList in programs.values) {
      programList.sort((a, b) => a.start.compareTo(b.start));
    }

    return {
      'programs': programs,
      'channelNames': channelNames,
      'nameIndex': nameIndex,
    };
  }

  /// 规范化频道名称（静态版本，用于 isolate）
  /// 参考台标服务的匹配逻辑
  static String _normalizeNameStatic(String name) {
    String normalized = name.toUpperCase();

    // 1. 先去除空格、横线、下划线（保留 + 号），统一格式
    normalized = normalized.replaceAll(RegExp(r'[-\s_]+'), '');

    // 2. 特殊处理：CCTV01 -> CCTV1
    normalized = normalized.replaceAllMapped(
      RegExp(r'CCTV0*(\d+)'),
      (match) => 'CCTV${match.group(1)}',
    );

    // 3. 去除英文后缀
    normalized = normalized.replaceAll(RegExp(r'(HD|4K|8K|FHD|UHD|SD)'), '');

    // 4. 去除中文后缀（匹配末尾的修饰词）
    normalized = normalized.replaceAll(
      RegExp(r'(高清|超清|蓝光|高码率|低码率|标清|频道)$'),
      '',
    );

    // 5. 特殊处理 CCTV 频道：去除中文描述（如 CCTV1综合 -> CCTV1）
    normalized = normalized.replaceAllMapped(
      RegExp(r'(CCTV\d+\+?)[\u4e00-\u9fa5]+'),
      (match) => match.group(1)!,
    );

    // 6. 特殊处理：保留"卫视"
    if (!normalized.endsWith('卫视') && name.toUpperCase().contains('卫视')) {
      // 如果原名包含卫视但被去掉了，加回来
      final wsMatch = RegExp(r'(.+?)卫视')
          .firstMatch(name.toUpperCase().replaceAll(RegExp(r'[-\s_]+'), ''));
      if (wsMatch != null) {
        normalized = '${wsMatch.group(1)!}卫视';
      }
    }

    // 7. 去除卫视后缀的修饰词
    normalized = normalized.replaceAll(
      RegExp(r'(卫视)(高清|超清)$'),
      r'$1',
    );

    return normalized;
  }

  static DateTime? _parseDateTimeStatic(String str) {
    // Fast path without RegExp allocation (handles "20261130000700 +0800" and "20261130000700")
    final s = str.trim();
    if (s.length < 14) return null;
    try {
      final year = int.parse(s.substring(0, 4));
      final month = int.parse(s.substring(4, 6));
      final day = int.parse(s.substring(6, 8));
      final hour = int.parse(s.substring(8, 10));
      final minute = int.parse(s.substring(10, 12));
      final second = int.parse(s.substring(12, 14));

      // Check optional timezone offset like "+0800" or "-0500"
      if (s.length >= 19) {
        final rest = s.substring(14).trim();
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
    _programs.clear();
    _channelNames.clear();
    _nameIndex.clear();
    _lookupCache.clear();
    _lastUpdate = null;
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
