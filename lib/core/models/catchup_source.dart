import 'dart:math' as math;

/// Archive URL template attached to one M3U stream, even after channel merging.
class CatchupSource {
  const CatchupSource({
    required this.mode,
    required this.template,
    required this.days,
  });

  final String mode;
  final String template;
  final int days;

  static const Set<String> _disabledModes = {'disabled', 'none', 'off', 'false'};
  static const Set<String> _flussonicModes = {
    'flussonic',
    'flussonic-hls',
    'flussonic-ts',
    'fs',
  };
  static const Set<String> _shiftModes = {'shift', 'timeshift'};
  static const Set<String> _supportedModes = {
    'append',
    'default',
    'xc',
    ..._shiftModes,
    ..._flussonicModes,
  };

  static final RegExp _dollarExprRegex = RegExp(r'\$\{\(([ben])\)([^}]+)\}');
  static final RegExp _dollarDurationRegex =
      RegExp(r'\$\{\(d\)(s|sec|seconds|m|min|minutes)\}', caseSensitive: false);
  static final RegExp _braceFormatRegex =
      RegExp(r'\{(utc|utcend|start|end|lutc|now):([^}]+)\}', caseSensitive: false);
  static final RegExp _tzSuffixRegex = RegExp(
    r'(?:[:|](?:gmt|utc))?([+-])(\d{1,2})(?::?(\d{2}))?$',
    caseSensitive: false,
  );
  static final RegExp _utcSuffixRegex =
      RegExp(r'[:|](?:utc|gmt)$', caseSensitive: false);

  static CatchupSource? fromAttributes(Map<String, String> attributes) {
    final rawMode = attributes['catchup']?.trim().toLowerCase();
    if (rawMode != null && _disabledModes.contains(rawMode)) {
      return null;
    }

    final rawTemplate = attributes['catchup-source']?.trim() ?? '';
    final rawDays = attributes['catchup-days'] ??
        attributes['tvg-rec'] ??
        attributes['timeshift'];
    final days = int.tryParse(rawDays?.trim() ?? '') ?? 1;
    if (days <= 0) return null;

    String? effectiveMode = rawMode;
    var effectiveTemplate = rawTemplate;

    if (effectiveMode == null || effectiveMode.isEmpty) {
      if (effectiveTemplate.isEmpty) return null;
      effectiveMode = (effectiveTemplate.startsWith('?') ||
              effectiveTemplate.startsWith('&'))
          ? 'append'
          : 'default';
    } else if (!_supportedModes.contains(effectiveMode)) {
      return null;
    }

    if (_shiftModes.contains(effectiveMode) && effectiveTemplate.isEmpty) {
      effectiveTemplate = '?utc={utc}&lutc={lutc}';
    } else if (!_flussonicModes.contains(effectiveMode) &&
        effectiveTemplate.isEmpty) {
      return null;
    }

    return CatchupSource(
      mode: effectiveMode,
      template: effectiveTemplate,
      days: days,
    );
  }

  Map<String, String> toAttributes() => {
        'catchup': mode,
        'catchup-source': template,
        'catchup-days': days.toString(),
      };

  bool includes(DateTime start, DateTime now) =>
      start.isBefore(now) &&
      !start.isBefore(now.subtract(Duration(days: days)));

  Uri? resolve(
    String liveUrl,
    DateTime start,
    DateTime end, {
    DateTime? now,
  }) {
    if (!end.isAfter(start)) return null;
    final live = Uri.tryParse(liveUrl);
    if (live == null || !live.hasAuthority) return null;

    final effectiveNow = now ?? DateTime.now();
    final durationSec = end.difference(start).inSeconds;
    final durationMin = math.max(1, (durationSec / 60).ceil());

    // Native Flussonic catchup without an explicit catchup-source template
    if (_flussonicModes.contains(mode) && template.isEmpty) {
      return _resolveFlussonicDefault(live, start, durationSec);
    }

    String unixSeconds(DateTime time) =>
        (time.millisecondsSinceEpoch ~/ 1000).toString();
    String unixMillis(DateTime time) => time.millisecondsSinceEpoch.toString();

    var resolved = template;

    // 1. Dynamic Kodi / APTV / ISP `${(b|e|n)<spec>}` expressions
    resolved = resolved.replaceAllMapped(_dollarExprRegex, (match) {
      final which = match.group(1)!;
      final rawSpec = match.group(2)!;
      final baseTime = switch (which) {
        'b' => start,
        'e' => end,
        _ => effectiveNow,
      };
      return _formatDollarTime(baseTime, rawSpec, unixSeconds, unixMillis);
    });

    // 2. Dynamic `${(d)s}` / `${(d)m}` duration expressions
    resolved = resolved.replaceAllMapped(_dollarDurationRegex, (match) {
      final unit = match.group(1)!.toLowerCase();
      return unit.startsWith('m')
          ? durationMin.toString()
          : durationSec.toString();
    });

    // 3. Dynamic strftime-style `{utc:...}`, `{utcend:...}`, `{start:...}`, `{end:...}`, `{lutc:...}`
    resolved = resolved.replaceAllMapped(_braceFormatRegex, (match) {
      final key = match.group(1)!.toLowerCase();
      final pattern = match.group(2)!;
      final baseTime = switch (key) {
        'utc' || 'start' => start.toUtc(),
        'utcend' || 'end' => end.toUtc(),
        _ => effectiveNow.toUtc(),
      };
      return _formatStrftime(baseTime, pattern);
    });

    // 4. Named simple placeholders
    final startUtc = start.toUtc();
    final endUtc = end.toUtc();
    final offsetSec = math.max(0, effectiveNow.difference(start).inSeconds);
    final values = <String, String>{
      '{utc}': unixSeconds(start),
      '{start}': unixSeconds(start),
      '{utcend}': unixSeconds(end),
      '{end}': unixSeconds(end),
      '{lutc}': unixSeconds(effectiveNow),
      '{now}': unixSeconds(effectiveNow),
      '{duration}': durationSec.toString(),
      '{duration_minutes}': durationMin.toString(),
      '{offset}': offsetSec.toString(),
      '{Y}': _pad4(startUtc.year),
      '{m}': _pad2(startUtc.month),
      '{d}': _pad2(startUtc.day),
      '{H}': _pad2(startUtc.hour),
      '{M}': _pad2(startUtc.minute),
      '{S}': _pad2(startUtc.second),
      '{Y-end}': _pad4(endUtc.year),
      '{m-end}': _pad2(endUtc.month),
      '{d-end}': _pad2(endUtc.day),
      '{H-end}': _pad2(endUtc.hour),
      '{M-end}': _pad2(endUtc.minute),
      '{S-end}': _pad2(endUtc.second),
      r'${start}': unixSeconds(start),
      r'${end}': unixSeconds(end),
      r'${timestamp}': unixSeconds(effectiveNow),
      r'${duration}': durationSec.toString(),
    };
    for (final entry in values.entries) {
      if (resolved.contains(entry.key)) {
        resolved = resolved.replaceAll(entry.key, entry.value);
      }
    }

    if (resolved == template || resolved.contains(RegExp(r'[{}]'))) {
      return null;
    }

    final Uri? archive;
    if (resolved.startsWith('http://') ||
        resolved.startsWith('https://') ||
        resolved.startsWith('rtsp://')) {
      archive = Uri.tryParse(resolved);
    } else if (mode == 'append' ||
        _shiftModes.contains(mode) ||
        resolved.startsWith('&')) {
      archive = _appendToLive(live, resolved);
    } else {
      final parsedRelative = Uri.tryParse(resolved);
      archive = parsedRelative == null ? null : live.resolveUri(parsedRelative);
    }

    if (archive == null ||
        !archive.hasAuthority ||
        (archive.scheme != 'http' &&
            archive.scheme != 'https' &&
            archive.scheme != 'rtsp') ||
        archive == live) {
      return null;
    }
    return archive;
  }

  static Uri? _resolveFlussonicDefault(
    Uri live,
    DateTime start,
    int durationSec,
  ) {
    final startSec = start.millisecondsSinceEpoch ~/ 1000;
    final path = live.path;
    String? nextPath;
    if (path.endsWith('/index.m3u8') ||
        path.endsWith('/mono.m3u8') ||
        path.endsWith('/video.m3u8')) {
      final slash = path.lastIndexOf('/');
      nextPath = '${path.substring(0, slash)}/archive-$startSec-$durationSec.m3u8';
    } else if (path.endsWith('/mpegts')) {
      final slash = path.lastIndexOf('/');
      nextPath = '${path.substring(0, slash)}/timeshift_abs-$startSec.ts';
    } else if (path.isNotEmpty) {
      final base = path.endsWith('/') ? path.substring(0, path.length - 1) : path;
      nextPath = '$base/archive-$startSec-$durationSec.m3u8';
    }
    if (nextPath == null) return null;
    final archive = live.replace(path: nextPath);
    return archive == live ? null : archive;
  }

  static Uri _appendToLive(Uri live, String suffix) {
    if (suffix.startsWith('/')) {
      final qIdx = suffix.indexOf('?');
      final pathSuffix = qIdx >= 0 ? suffix.substring(0, qIdx) : suffix;
      final extraQuery = qIdx >= 0 ? suffix.substring(qIdx + 1) : '';
      final combinedPath = live.path.endsWith('/')
          ? '${live.path.substring(0, live.path.length - 1)}$pathSuffix'
          : '${live.path}$pathSuffix';
      final combinedQuery = [
        if (live.hasQuery) live.query,
        if (extraQuery.isNotEmpty) extraQuery,
      ].join('&');
      return live.replace(
        path: combinedPath,
        query: combinedQuery.isEmpty ? null : combinedQuery,
      );
    }

    final cleanQuery = suffix.replaceFirst(RegExp(r'^[?&]+'), '');
    return live.replace(
      query: [
        if (live.hasQuery) live.query,
        if (cleanQuery.isNotEmpty) cleanQuery,
      ].join('&'),
    );
  }

  static String _formatDollarTime(
    DateTime baseTime,
    String rawSpec,
    String Function(DateTime) unixSeconds,
    String Function(DateTime) unixMillis,
  ) {
    var spec = rawSpec.trim();
    DateTime target;

    if (_utcSuffixRegex.hasMatch(spec)) {
      target = baseTime.toUtc();
      spec = spec.replaceFirst(_utcSuffixRegex, '');
    } else {
      final tzMatch = _tzSuffixRegex.firstMatch(spec);
      if (tzMatch != null) {
        final sign = tzMatch.group(1) == '+' ? 1 : -1;
        final hours = int.parse(tzMatch.group(2)!);
        final minutes = int.tryParse(tzMatch.group(3) ?? '0') ?? 0;
        target = baseTime
            .toUtc()
            .add(Duration(hours: sign * hours, minutes: sign * minutes));
        spec = spec.substring(0, tzMatch.start);
      } else {
        target = baseTime.toLocal();
      }
    }

    final lowerSpec = spec.toLowerCase();
    if (lowerSpec == 'timestamp') return unixSeconds(baseTime);
    if (lowerSpec == 'timestamp_ms') return unixMillis(baseTime);

    final out = StringBuffer();
    int i = 0;
    while (i < spec.length) {
      if (spec[i] == "'") {
        final endQuote = spec.indexOf("'", i + 1);
        if (endQuote > i) {
          out.write(spec.substring(i + 1, endQuote));
          i = endQuote + 1;
          continue;
        }
      }
      if (spec.startsWith('yyyy', i)) {
        out.write(_pad4(target.year));
        i += 4;
      } else if (spec.startsWith('yy', i)) {
        out.write(_pad2(target.year % 100));
        i += 2;
      } else if (spec.startsWith('MM', i)) {
        out.write(_pad2(target.month));
        i += 2;
      } else if (spec.startsWith('dd', i)) {
        out.write(_pad2(target.day));
        i += 2;
      } else if (spec.startsWith('HH', i)) {
        out.write(_pad2(target.hour));
        i += 2;
      } else if (spec.startsWith('mm', i)) {
        out.write(_pad2(target.minute));
        i += 2;
      } else if (spec.startsWith('ss', i)) {
        out.write(_pad2(target.second));
        i += 2;
      } else {
        out.write(spec[i]);
        i++;
      }
    }
    return out.toString();
  }

  static String _formatStrftime(DateTime target, String pattern) {
    final out = StringBuffer();
    for (int i = 0; i < pattern.length; i++) {
      final ch = pattern[i];
      if (ch == '%' && i + 1 < pattern.length) {
        i++;
      }
      switch (pattern[i]) {
        case 'Y':
          out.write(_pad4(target.year));
        case 'y':
          out.write(_pad2(target.year % 100));
        case 'm':
          out.write(_pad2(target.month));
        case 'd':
          out.write(_pad2(target.day));
        case 'H':
          out.write(_pad2(target.hour));
        case 'M':
          out.write(_pad2(target.minute));
        case 'S':
          out.write(_pad2(target.second));
        default:
          out.write(pattern[i]);
      }
    }
    return out.toString();
  }

  static String _pad2(int value) => value.toString().padLeft(2, '0');
  static String _pad4(int value) => value.toString().padLeft(4, '0');
}
