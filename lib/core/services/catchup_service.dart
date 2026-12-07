import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../models/channel.dart';

class CatchupService {
  CatchupService() {
    _client.connectionTimeout = _timeout;
  }

  static const _timeout = Duration(seconds: 5);
  static const _lookupTimeout = Duration(seconds: 10);
  static const _manifestLimit = 1024 * 1024;
  final _client = HttpClient();
  bool _closed = false;

  static Iterable<Uri> urlsFor(
    Channel channel,
    DateTime start,
    DateTime end,
    DateTime now,
  ) sync* {
    final endTime = end.isBefore(now) ? end : now;
    for (final url in {channel.currentUrl, ...channel.sources}) {
      final source = channel.catchupSources[url];
      if (source == null || !source.includes(start, now)) continue;
      final archive = source.resolve(url, start, endTime);
      if (archive != null) yield archive;
    }
  }

  Future<Uri?> findArchive(
    Iterable<Uri> candidates,
    DateTime requestedStart, {
    String? userAgent,
  }) =>
      _findArchive(candidates, requestedStart, userAgent).timeout(
        _lookupTimeout,
        onTimeout: () {
          close();
          return null;
        },
      );

  Future<Uri?> _findArchive(
    Iterable<Uri> candidates,
    DateTime requestedStart,
    String? userAgent,
  ) async {
    for (final uri in candidates) {
      if (_closed) return null;
      try {
        if (await _verify(uri, requestedStart, userAgent)) return uri;
      } on Exception {
        // The channel may have another independent archive source.
      }
    }
    return null;
  }

  Future<bool> _verify(
    Uri uri,
    DateTime requestedStart,
    String? userAgent, {
    bool allowVariant = true,
  }) async {
    if (_closed || (uri.scheme != 'http' && uri.scheme != 'https'))
      return false;
    final request = await _client.getUrl(uri).timeout(_timeout);
    if (userAgent != null && userAgent.isNotEmpty) {
      request.headers.set(HttpHeaders.userAgentHeader, userAgent);
    }
    final response = await request.close().timeout(_timeout);
    if (response.statusCode != HttpStatus.ok ||
        response.contentLength > _manifestLimit) {
      await response.listen((_) {}).cancel();
      return false;
    }

    final bytes = <int>[];
    var overflow = false;
    await response.timeout(_timeout).takeWhile((chunk) {
      if (bytes.length + chunk.length <= _manifestLimit) return true;
      overflow = true;
      return false;
    }).forEach(bytes.addAll);
    if (overflow) return false;
    final lines = const LineSplitter()
        .convert(utf8.decode(bytes))
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    if (lines.isEmpty || lines.first != '#EXTM3U') return false;

    const playlistVariant = '#EXT-X-STREAM-INF:';
    const programTime = '#EXT-X-PROGRAM-DATE-TIME:';
    const targetDuration = '#EXT-X-TARGETDURATION:';
    final variantIndex =
        lines.indexWhere((line) => line.startsWith(playlistVariant));
    if (variantIndex >= 0) {
      if (!allowVariant || variantIndex + 1 >= lines.length) return false;
      final target = lines[variantIndex + 1];
      if (target.startsWith('#')) return false;
      final finalUri = response.redirects.fold(
        uri,
        (previous, redirect) => previous.resolveUri(redirect.location),
      );
      return _verify(finalUri.resolve(target), requestedStart, userAgent,
          allowVariant: false);
    }
    if (!lines.any((line) => line.startsWith('#EXTINF:'))) return false;

    final dateIndex = lines.indexWhere((line) => line.startsWith(programTime));
    if (dateIndex < 0) return lines.contains('#EXT-X-ENDLIST');
    final actualStart =
        DateTime.tryParse(lines[dateIndex].substring(programTime.length));
    if (actualStart == null) return false;
    final targetIndex =
        lines.indexWhere((line) => line.startsWith(targetDuration));
    final segmentSeconds = targetIndex < 0
        ? 0
        : int.tryParse(lines[targetIndex].substring(targetDuration.length)) ??
            0;
    final tolerance = Duration(seconds: math.max(12, segmentSeconds * 2));
    return (actualStart.difference(requestedStart)).abs() <= tolerance;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _client.close(force: true);
  }
}
