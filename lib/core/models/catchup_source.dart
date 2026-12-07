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

  static CatchupSource? fromAttributes(Map<String, String> attributes) {
    final mode = attributes['catchup']?.toLowerCase();
    final template = attributes['catchup-source'];
    final days = int.tryParse(attributes['catchup-days'] ?? '') ?? 1;
    if ((mode != 'append' && mode != 'default') ||
        template == null ||
        template.isEmpty ||
        days <= 0) {
      return null;
    }
    return CatchupSource(mode: mode!, template: template, days: days);
  }

  Map<String, String> toAttributes() => {
        'catchup': mode,
        'catchup-source': template,
        'catchup-days': days.toString(),
      };

  bool includes(DateTime start, DateTime now) =>
      start.isBefore(now) &&
      !start.isBefore(now.subtract(Duration(days: days)));

  Uri? resolve(String liveUrl, DateTime start, DateTime end) {
    if (!end.isAfter(start)) return null;
    String timestamp(DateTime time) =>
        (time.millisecondsSinceEpoch ~/ 1000).toString();
    String calendarTime(DateTime time) => time
        .toIso8601String()
        .split('.')
        .first
        .replaceAll(RegExp(r'[-:T]'), '');
    final values = <String, String>{
      '{utc}': timestamp(start),
      '{utcend}': timestamp(end),
      '{duration}': end.difference(start).inSeconds.toString(),
      '{utc:YmdHMS}': calendarTime(start.toUtc()),
      '{utcend:YmdHMS}': calendarTime(end.toUtc()),
    };
    for (final (key, time) in [('b', start), ('e', end)]) {
      values['\${($key)timestamp}'] = timestamp(time);
      values['\${($key)yyyyMMddHHmmss}'] = calendarTime(time.toLocal());
      values['\${($key)yyyyMMddHHmmss:utc}'] = calendarTime(time.toUtc());
    }

    var resolved = template;
    for (final entry in values.entries) {
      resolved = resolved.replaceAll(entry.key, entry.value);
    }
    if (resolved == template || resolved.contains(RegExp(r'[{}]'))) {
      return null;
    }
    final live = Uri.tryParse(liveUrl);
    if (live == null || !live.hasAuthority) return null;
    final archive = mode == 'append'
        ? live.replace(
            query: [
              if (live.hasQuery) live.query,
              resolved.replaceFirst(RegExp(r'^[?&]+'), ''),
            ].join('&'),
          )
        : live.resolveUri(Uri.tryParse(resolved) ?? Uri());
    if (!archive.hasAuthority ||
        (archive.scheme != 'http' && archive.scheme != 'https') ||
        archive == live) {
      return null;
    }
    return archive;
  }
}
