import '../models/channel.dart';

/// Shared URL classification and runtime seekability tracker used to decide
/// whether a stream is truly seekable (VOD / Replay) vs live TV, so progress
/// bar auto-detection stays accurate across HLS, RTSP, HTTP-FLV, HTTP-TS,
/// MP4/MKV, and catchup streams.
class StreamSeekabilityDetector {
  StreamSeekabilityDetector._();

  static const Set<String> _liveSchemes = {
    'rtsp',
    'rtmp',
    'rtmps',
    'mms',
    'mmsh',
    'mmst',
    'udp',
    'rtp',
  };

  static const List<String> _vodExtensions = [
    '.mp4',
    '.mkv',
    '.avi',
    '.mov',
    '.wmv',
    '.m4v',
    '.3gp',
    '.webm',
    '.rmvb',
    '.mpg',
    '.mpeg',
  ];

  static const List<String> _liveStreamExtensions = [
    '.flv',
    '.ts',
  ];

  static bool hasCatchupHint(String url) {
    final lower = url.toLowerCase();
    return lower.contains('playseek=') ||
        lower.contains('starttime=') ||
        lower.contains('endtime=') ||
        lower.contains('timeshift') ||
        lower.contains('/archive-') ||
        lower.contains('begin=') ||
        lower.contains('utc=');
  }

  static bool isDirectVodFileUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    final path = (uri?.path ?? url).toLowerCase();
    for (final ext in _vodExtensions) {
      if (path.endsWith(ext)) return true;
    }
    return false;
  }

  static bool isExplicitLiveProtocolUrl(String url) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    final scheme = uri?.scheme.toLowerCase() ?? '';
    if (_liveSchemes.contains(scheme)) return true;

    final path = (uri?.path ?? trimmed).toLowerCase();
    if (path.contains('/rtp/') ||
        path.contains('/udp/') ||
        path.contains('/pltv/')) {
      return true;
    }
    for (final ext in _liveStreamExtensions) {
      if (path.endsWith(ext)) return true;
    }
    return false;
  }

  static bool isHlsUrl(String url) {
    final lower = url.trim().toLowerCase();
    final uri = Uri.tryParse(lower);
    final path = uri?.path ?? lower;
    return path.endsWith('.m3u8') ||
        path.endsWith('.m3u') ||
        lower.contains('.m3u8?');
  }

  static ChannelType classifyChannel({
    required String url,
    String? groupName,
  }) {
    final group = groupName?.toLowerCase() ?? '';
    final urlLower = url.trim().toLowerCase();

    // 1. Explicit replay / catchup (highest priority)
    if (group.contains('回放') ||
        group.contains('replay') ||
        group.contains('时移') ||
        group.contains('catchup') ||
        group.contains('回看') ||
        hasCatchupHint(urlLower)) {
      return ChannelType.replay;
    }

    // 2. Definitive VOD file extension on URL path (handles ?token=... queries)
    if (isDirectVodFileUrl(urlLower)) {
      return ChannelType.vod;
    }

    // 3. Definitive live streaming protocols / multicast proxies / HTTP-FLV / HTTP-TS
    if (isExplicitLiveProtocolUrl(urlLower) ||
        urlLower.contains('/live/') ||
        urlLower.contains('live.')) {
      return ChannelType.live;
    }

    // 4. Explicit VOD group keywords
    if (group.contains('点播') || group.contains('vod')) {
      return ChannelType.vod;
    }

    // 5. Explicit live TV / camera group keywords
    if (group.contains('直播') ||
        group.contains('live') ||
        group.contains('央视') ||
        group.contains('cctv') ||
        group.contains('卫视') ||
        group.contains('地方') ||
        group.contains('新闻') ||
        group.contains('体育') ||
        group.contains('少儿') ||
        group.contains('监控') ||
        group.contains('摄像头') ||
        group.contains('camera') ||
        group.contains('轮播') ||
        group.contains('港澳') ||
        group.contains('频道') ||
        group.contains('channel') ||
        group.contains('tv')) {
      return ChannelType.live;
    }

    // 6. HLS playlists default to live until runtime confirms finite VOD
    //    (avoids falsely showing progress bars on live movie/music channels).
    if (isHlsUrl(urlLower)) {
      return ChannelType.live;
    }

    // 7. Soft VOD group keywords (only when URL is not HLS / live protocol)
    if (group.contains('电影') ||
        group.contains('movie') ||
        group.contains('电视剧') ||
        group.contains('series') ||
        group.contains('剧集') ||
        group.contains('音乐') ||
        group.contains('music') ||
        group.contains('mv') ||
        group.contains('舞曲') ||
        group.contains('dance') ||
        group.contains('综艺') ||
        group.contains('variety') ||
        group.contains('动漫') ||
        group.contains('anime') ||
        group.contains('纪录片') ||
        group.contains('documentary')) {
      return ChannelType.vod;
    }

    return ChannelType.unknown;
  }

  static bool? parseMpvBool(String raw) {
    final lower = raw.trim().toLowerCase();
    if (lower == 'yes' || lower == 'true' || lower == '1') return true;
    if (lower == 'no' || lower == 'false' || lower == '0') return false;
    return null;
  }
}

/// Stateful per-stream runtime seekability tracker combining static URL/group
/// metadata, libmpv `seekable` / `partially-seekable` properties, and dynamic
/// duration-drift detection (catching live sliding-window HLS streams whose
/// reported duration keeps growing every few seconds).
class StreamSeekabilityTracker {
  static const int maxVodDurationSeconds = 86400; // 24 hours
  static const int minLiveOverrideDurationSeconds = 120; // 2 minutes
  static const int minUnknownDurationSeconds = 60; // 1 minute
  static const int _driftThresholdMs = 1000; // >= 1s increase
  static const int _shortWindowCeilingSeconds = 180; // 3 minutes

  ChannelType _channelType = ChannelType.unknown;
  bool _isExplicitCatchup = false;
  bool _isExplicitLiveProtocol = false;
  bool _isDirectVodFile = false;

  Duration _duration = Duration.zero;
  Duration? _lastPositiveDuration;
  int _durationGrowthCount = 0;
  bool _isDynamicLiveWindow = false;

  bool? _mpvSeekable;
  bool? _mpvPartiallySeekable;

  ChannelType get channelType => _channelType;
  bool get isDynamicLiveWindow => _isDynamicLiveWindow;
  bool? get mpvSeekable => _mpvSeekable;
  bool? get mpvPartiallySeekable => _mpvPartiallySeekable;

  void reset({
    Channel? channel,
    String? url,
    bool isCatchup = false,
  }) {
    final effectiveUrl = url ?? channel?.currentUrl ?? '';
    _isExplicitCatchup =
        isCatchup || StreamSeekabilityDetector.hasCatchupHint(effectiveUrl);
    _isExplicitLiveProtocol =
        StreamSeekabilityDetector.isExplicitLiveProtocolUrl(effectiveUrl);
    _isDirectVodFile =
        StreamSeekabilityDetector.isDirectVodFileUrl(effectiveUrl);
    _channelType = _isExplicitCatchup
        ? ChannelType.replay
        : (channel != null
            ? StreamSeekabilityDetector.classifyChannel(
                url: effectiveUrl,
                groupName: channel.groupName,
              )
            : (effectiveUrl.isNotEmpty
                ? StreamSeekabilityDetector.classifyChannel(url: effectiveUrl)
                : ChannelType.unknown));

    _duration = Duration.zero;
    _lastPositiveDuration = null;
    _durationGrowthCount = 0;
    _isDynamicLiveWindow = false;
    _mpvSeekable = null;
    _mpvPartiallySeekable = null;
  }

  /// Record a player duration update. Returns `true` if effective seekability
  /// or live-window state changed.
  bool onDurationChanged(Duration duration) {
    final before = isSeekable;
    _duration = duration;

    if (duration > Duration.zero) {
      final prev = _lastPositiveDuration;
      if (prev != null) {
        final deltaMs = duration.inMilliseconds - prev.inMilliseconds;
        if (deltaMs >= _driftThresholdMs) {
          _durationGrowthCount++;
          // A rolling live HLS window (typically 12s-60s) grows every segment;
          // flag immediately on short windows or after 2 consecutive growths.
          if (_durationGrowthCount >= 2 ||
              (_durationGrowthCount >= 1 &&
                  duration.inSeconds < _shortWindowCeilingSeconds &&
                  !_isDirectVodFile)) {
            _isDynamicLiveWindow = true;
          }
          _lastPositiveDuration = duration;
        } else if (deltaMs <= -_driftThresholdMs) {
          _lastPositiveDuration = duration;
        }
      } else {
        _lastPositiveDuration = duration;
      }
    }

    return before != isSeekable;
  }

  bool onMpvSeekableChanged(bool? seekable) {
    if (_mpvSeekable == seekable) return false;
    final before = isSeekable;
    _mpvSeekable = seekable;
    return before != isSeekable;
  }

  bool onMpvPartiallySeekableChanged(bool? partiallySeekable) {
    if (_mpvPartiallySeekable == partiallySeekable) return false;
    final before = isSeekable;
    _mpvPartiallySeekable = partiallySeekable;
    return before != isSeekable;
  }

  bool get hasValidFiniteDuration =>
      _duration.inSeconds > 0 && _duration.inSeconds <= maxVodDurationSeconds;

  /// True when the active stream is genuinely seekable (finite VOD or archive).
  bool get isSeekable {
    if (!hasValidFiniteDuration) return false;

    // Runtime signals from libmpv / duration drift always override optimistic guesses.
    if (_mpvSeekable == false) return false;
    if (_mpvPartiallySeekable == true) return false;
    if (_isDynamicLiveWindow) return false;

    // Non-catchup RTSP/RTMP/UDP/RTP/HTTP-FLV/HTTP-TS live protocols are never seekable.
    if (_isExplicitLiveProtocol && !_isExplicitCatchup) {
      return false;
    }

    // Explicit VOD file, replay, or catchup with stable finite duration.
    if (_isDirectVodFile ||
        _isExplicitCatchup ||
        _channelType == ChannelType.vod ||
        _channelType == ChannelType.replay) {
      return true;
    }

    // Static live hint (e.g. .m3u8): only promote to seekable VOD when libmpv
    // explicitly confirms non-cache seekability and duration is >= 2 minutes.
    if (_channelType == ChannelType.live) {
      return _mpvSeekable == true &&
          _mpvPartiallySeekable == false &&
          _duration.inSeconds >= minLiveOverrideDurationSeconds;
    }

    // Unknown channel type: allow immediately when libmpv confirms full
    // seekability, or fallback to >= 60s stable duration when mpv metadata is absent.
    if (_mpvSeekable == true && _mpvPartiallySeekable == false) {
      return true;
    }
    return _duration.inSeconds >= minUnknownDurationSeconds;
  }

  bool shouldShowProgressBar(String progressBarMode) {
    if (progressBarMode == 'never') return false;
    if (progressBarMode == 'always') return hasValidFiniteDuration;
    return isSeekable;
  }
}
