import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../models/channel.dart';

class CatchupService {
  CatchupService() {
    _client.connectionTimeout = _timeout;
    // Allow self-signed / intermediate-incomplete TLS certificates commonly
    // used by private IPTV proxies and ISP catchup gateways.
    _client.badCertificateCallback = (_, __, ___) => true;
  }

  static const _timeout = Duration(seconds: 8);
  static const _lookupTimeout = Duration(seconds: 15);
  static const _manifestLimit = 4 * 1024 * 1024;
  static const _probeByteLimit = 64 * 1024;
  static const _fallbackBrowserUa =
      'Mozilla/5.0 (Linux; Android 11; TV) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

  static const Set<String> _errorMimeTypes = {
    'text/html',
    'application/xhtml+xml',
    'application/json',
    'text/xml',
    'application/xml',
  };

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
      final archive = source.resolve(url, start, endTime, now: now);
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
    bool retriedAltUa = false,
  }) async {
    if (_closed) return false;
    if (uri.scheme == 'rtsp') return true;
    if (uri.scheme != 'http' && uri.scheme != 'https') return false;

    final request = await _client.getUrl(uri).timeout(_timeout);
    request.followRedirects = true;
    request.maxRedirects = 6;
    request.headers.set(HttpHeaders.acceptHeader, '*/*');
    if (userAgent != null && userAgent.isNotEmpty) {
      request.headers.set(HttpHeaders.userAgentHeader, userAgent);
    }

    final response = await request.close().timeout(_timeout);

    if ((response.statusCode == HttpStatus.forbidden ||
            response.statusCode == HttpStatus.notAcceptable) &&
        !retriedAltUa &&
        userAgent != _fallbackBrowserUa) {
      await response.listen((_) {}).cancel();
      return _verify(
        uri,
        requestedStart,
        _fallbackBrowserUa,
        allowVariant: allowVariant,
        retriedAltUa: true,
      );
    }

    if (response.statusCode != HttpStatus.ok &&
        response.statusCode != HttpStatus.partialContent) {
      await response.listen((_) {}).cancel();
      return false;
    }

    final contentType =
        (response.headers.contentType?.mimeType ?? '').toLowerCase();
    if (_errorMimeTypes.contains(contentType)) {
      await response.listen((_) {}).cancel();
      return false;
    }

    final iterator = StreamIterator<List<int>>(response.timeout(_timeout));
    try {
      final buffer = BytesBuilder(copy: false);
      var isHls = false;

      while (await iterator.moveNext()) {
        if (_closed) return false;
        final chunk = iterator.current;
        if (chunk.isEmpty) continue;

        if (buffer.length + chunk.length > _manifestLimit) {
          if (!isHls && _looksLikeMediaBytes(buffer.toBytes(), contentType)) {
            return true;
          }
          return false;
        }
        buffer.add(chunk);

        if (!isHls && buffer.length >= 16) {
          final peek = buffer.toBytes();
          if (_startsWithExtM3u(peek)) {
            isHls = true;
          } else if (_looksLikeTextError(peek, contentType)) {
            return false;
          } else if (_looksLikeMediaBytes(peek, contentType)) {
            return true;
          } else if (buffer.length >= _probeByteLimit) {
            return false;
          }
        }
      }

      final bytes = buffer.takeBytes();
      if (bytes.isEmpty) return false;
      if (isHls || _startsWithExtM3u(bytes)) {
        final finalUri = response.redirects.fold(
          uri,
          (previous, redirect) => previous.resolveUri(redirect.location),
        );
        return _verifyHlsManifest(
          bytes,
          finalUri,
          requestedStart,
          userAgent,
          allowVariant: allowVariant,
          retriedAltUa: retriedAltUa,
        );
      }
      if (_looksLikeTextError(bytes, contentType)) return false;
      return _looksLikeMediaBytes(bytes, contentType);
    } finally {
      await iterator.cancel();
    }
  }

  Future<bool> _verifyHlsManifest(
    Uint8List bytes,
    Uri finalUri,
    DateTime requestedStart,
    String? userAgent, {
    required bool allowVariant,
    required bool retriedAltUa,
  }) async {
    var decoded = utf8.decode(bytes, allowMalformed: true);
    if (decoded.startsWith('\uFEFF')) {
      decoded = decoded.substring(1);
    }
    final lines = const LineSplitter()
        .convert(decoded)
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    if (lines.isEmpty || !lines.first.startsWith('#EXTM3U')) return false;

    const playlistVariant = '#EXT-X-STREAM-INF:';
    const programTime = '#EXT-X-PROGRAM-DATE-TIME:';
    const targetDuration = '#EXT-X-TARGETDURATION:';

    final variantIndex =
        lines.indexWhere((line) => line.startsWith(playlistVariant));
    if (variantIndex >= 0) {
      if (!allowVariant) return false;
      String? target;
      for (int i = variantIndex + 1; i < lines.length; i++) {
        if (!lines[i].startsWith('#')) {
          target = lines[i];
          break;
        }
      }
      if (target == null || target.isEmpty) return false;
      return _verify(
        finalUri.resolve(target),
        requestedStart,
        userAgent,
        allowVariant: false,
        retriedAltUa: retriedAltUa,
      );
    }

    final hasMediaTag = lines.any((line) =>
        line.startsWith('#EXTINF:') || line.startsWith('#EXT-X-PART:'));
    final hasSegmentUri = lines.any((line) => !line.startsWith('#'));
    if (!hasMediaTag || !hasSegmentUri) return false;

    final dateIndex = lines.indexWhere((line) => line.startsWith(programTime));
    if (dateIndex < 0) {
      // Many ISP timeshift/catchup and Start-Over streams return a valid
      // sliding-window HLS playlist without #EXT-X-PROGRAM-DATE-TIME or
      // #EXT-X-ENDLIST; do not falsely reject them.
      return true;
    }

    final rawDate = lines[dateIndex].substring(programTime.length).trim();
    final actualStart = _parseProgramDateTime(rawDate);
    if (actualStart == null) {
      // Unparseable custom date format on an otherwise valid HLS playlist.
      return true;
    }

    final targetIndex =
        lines.indexWhere((line) => line.startsWith(targetDuration));
    final segmentSeconds = targetIndex < 0
        ? 0
        : (double.tryParse(
                    lines[targetIndex].substring(targetDuration.length).trim())
                ?.ceil() ??
            0);

    double totalDurationSec = 0;
    for (final line in lines) {
      if (!line.startsWith('#EXTINF:')) continue;
      final rest = line.substring(8);
      final comma = rest.indexOf(',');
      final durText = (comma >= 0 ? rest.substring(0, comma) : rest).trim();
      final dur = double.tryParse(durText);
      if (dur != null && dur > 0) {
        totalDurationSec += dur;
      }
    }

    // Allow reasonable pre-roll / GOP alignment / EPG rounding drift (10 min)
    // while still rejecting a live manifest returned for a much older date.
    final tolerance = Duration(seconds: math.max(600, segmentSeconds * 10));
    final windowEndOffset = Duration(seconds: totalDurationSec.ceil()) + tolerance;

    bool matches(DateTime candidateStart) {
      if (candidateStart.difference(requestedStart).abs() <= tolerance) {
        return true;
      }
      if (totalDurationSec > 0 &&
          !requestedStart.isBefore(candidateStart.subtract(tolerance)) &&
          !requestedStart.isAfter(candidateStart.add(windowEndOffset))) {
        return true;
      }
      return false;
    }

    if (matches(actualStart)) return true;

    // If the server omitted a timezone suffix, also try UTC interpretation.
    if (!_hasTimezoneDesignator(rawDate)) {
      final utcCandidate = DateTime.utc(
        actualStart.year,
        actualStart.month,
        actualStart.day,
        actualStart.hour,
        actualStart.minute,
        actualStart.second,
        actualStart.millisecond,
      );
      if (matches(utcCandidate)) return true;
    }

    return false;
  }

  static bool _startsWithExtM3u(List<int> bytes) {
    var i = 0;
    // Skip UTF-8 BOM if present
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      i = 3;
    }
    while (i < bytes.length &&
        (bytes[i] == 0x20 ||
            bytes[i] == 0x09 ||
            bytes[i] == 0x0A ||
            bytes[i] == 0x0D)) {
      i++;
    }
    const header = [0x23, 0x45, 0x58, 0x54, 0x4D, 0x33, 0x55]; // #EXTM3U
    if (bytes.length - i < header.length) return false;
    for (var j = 0; j < header.length; j++) {
      if (bytes[i + j] != header[j]) return false;
    }
    return true;
  }

  static bool _looksLikeTextError(List<int> bytes, String contentType) {
    if (_errorMimeTypes.contains(contentType)) return true;
    var i = 0;
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      i = 3;
    }
    while (i < bytes.length &&
        (bytes[i] == 0x20 ||
            bytes[i] == 0x09 ||
            bytes[i] == 0x0A ||
            bytes[i] == 0x0D)) {
      i++;
    }
    if (i >= bytes.length) return false;
    final sampleLen = math.min(bytes.length - i, 64);
    final head = String.fromCharCodes(bytes.sublist(i, i + sampleLen))
        .toLowerCase();
    if (head.startsWith('<!doctype') ||
        head.startsWith('<html') ||
        head.startsWith('<?xml') ||
        head.startsWith('<error')) {
      return true;
    }
    if (head.startsWith('{') && head.contains('"')) {
      return true;
    }
    return false;
  }

  static bool _looksLikeMediaBytes(List<int> bytes, String contentType) {
    if (bytes.isEmpty) return false;

    // MPEG-TS sync byte (0x47 every 188 bytes)
    if (bytes[0] == 0x47) {
      if (bytes.length >= 189 && bytes[188] == 0x47) return true;
      if (contentType.contains('mp2t') || contentType.startsWith('video/')) {
        return true;
      }
    }

    // FLV signature ("FLV")
    if (bytes.length >= 3 &&
        bytes[0] == 0x46 &&
        bytes[1] == 0x4C &&
        bytes[2] == 0x56) {
      return true;
    }

    // MP4 / ISO BMFF box ("ftyp", "moov", "styp", "mdat" at offset 4..7)
    if (bytes.length >= 8) {
      final box = String.fromCharCodes(bytes.sublist(4, 8));
      if (box == 'ftyp' || box == 'moov' || box == 'styp' || box == 'mdat') {
        return true;
      }
    }

    // Matroska / WebM EBML header
    if (bytes.length >= 4 &&
        bytes[0] == 0x1A &&
        bytes[1] == 0x45 &&
        bytes[2] == 0xDF &&
        bytes[3] == 0xA3) {
      return true;
    }

    // ASF / WMV header
    if (bytes.length >= 4 &&
        bytes[0] == 0x30 &&
        bytes[1] == 0x26 &&
        bytes[2] == 0xB2 &&
        bytes[3] == 0x75) {
      return true;
    }

    // Explicit media MIME types with non-empty payload
    if (contentType.startsWith('video/') ||
        contentType.startsWith('audio/') ||
        contentType == 'application/mp2t') {
      return true;
    }

    // Generic binary octet-stream (common on IPTV HTTP-TS gateways)
    if (contentType == 'application/octet-stream' && bytes.length >= 188) {
      var nonTextBytes = 0;
      final limit = math.min(bytes.length, 256);
      for (var i = 0; i < limit; i++) {
        final b = bytes[i];
        if (b < 0x09 || (b > 0x0D && b < 0x20)) {
          nonTextBytes++;
        }
      }
      if (nonTextBytes >= 8) return true;
    }

    return false;
  }

  static bool _hasTimezoneDesignator(String raw) {
    final trimmed = raw.trim();
    if (trimmed.endsWith('Z') || trimmed.endsWith('z')) return true;
    return RegExp(r'[+-]\d{2}:?\d{2}$').hasMatch(trimmed);
  }

  static DateTime? _parseProgramDateTime(String raw) {
    final direct = DateTime.tryParse(raw);
    if (direct != null) return direct;
    return DateTime.tryParse(raw.replaceFirst(' ', 'T'));
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _client.close(force: true);
  }
}
