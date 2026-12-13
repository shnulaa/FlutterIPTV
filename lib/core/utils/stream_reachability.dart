import 'dart:async';
import 'dart:io';

import 'package:media_kit/media_kit.dart';

/// Result of a fast TCP reachability pre-check for socket-based streams (RTSP/RTMP).
class StreamReachabilityResult {
  final bool reachable;
  final String? error;
  final int elapsedMs;

  const StreamReachabilityResult({
    required this.reachable,
    this.error,
    this.elapsedMs = 0,
  });

  const StreamReachabilityResult.ok({this.elapsedMs = 0})
      : reachable = true,
        error = null;

  const StreamReachabilityResult.failed(this.error, {this.elapsedMs = 0})
      : reachable = false;
}

class StreamHostPort {
  final String scheme;
  final String host;
  final int port;

  const StreamHostPort({
    required this.scheme,
    required this.host,
    required this.port,
  });
}

/// Utilities for guarding socket-based streams (RTSP/RTMP) against blocking
/// OS TCP connect timeouts and stale cross-channel libmpv errors.
class StreamReachability {
  static const Duration defaultConnectTimeout = Duration(milliseconds: 2500);
  static const int rtspLavfTimeoutUs = 5000000; // 5s in microseconds

  static const Set<String> _socketSchemes = {'rtsp', 'rtsps', 'rtmp', 'rtmps'};
  static const Set<String> _rtspSchemes = {'rtsp', 'rtsps'};

  static const List<String> _defaultLavfOptions = [
    'seg_max_retry=5',
    'strict=experimental',
    'allowed_extensions=ALL',
    'protocol_whitelist=[udp,rtp,tcp,tls,data,file,http,https,crypto]',
  ];

  /// Strips optional IPTV `$label` suffix and `|Header=...` trailer.
  static String stripPlayUrlDecorations(String rawUrl) {
    final withoutLabel = rawUrl.split('\$').first.trim();
    final pipeIdx = withoutLabel.indexOf('|');
    if (pipeIdx > 0 && withoutLabel.substring(pipeIdx + 1).contains('=')) {
      return withoutLabel.substring(0, pipeIdx).trim();
    }
    return withoutLabel;
  }

  static String extractScheme(String rawUrl) {
    final clean = stripPlayUrlDecorations(rawUrl);
    final idx = clean.indexOf('://');
    if (idx <= 0) return '';
    return clean.substring(0, idx).toLowerCase();
  }

  static bool isSocketStreamUrl(String rawUrl) =>
      _socketSchemes.contains(extractScheme(rawUrl));

  static bool isRtspUrl(String rawUrl) =>
      _rtspSchemes.contains(extractScheme(rawUrl));

  static int defaultPortForScheme(String scheme) {
    return switch (scheme.toLowerCase()) {
      'rtsp' => 554,
      'rtsps' => 322,
      'rtmp' => 1935,
      'rtmps' => 443,
      'https' => 443,
      'http' => 80,
      _ => 0,
    };
  }

  /// Extracts scheme, host, and port from a stream URL, tolerating credentials
  /// with special characters such as parentheses (e.g. `admin:(User1234)@host`).
  static StreamHostPort? extractHostPort(String rawUrl) {
    final clean = stripPlayUrlDecorations(rawUrl);
    final scheme = extractScheme(clean);
    if (scheme.isEmpty) return null;

    final parsed = Uri.tryParse(clean);
    if (parsed != null && parsed.host.isNotEmpty) {
      final port = parsed.hasPort && parsed.port > 0
          ? parsed.port
          : defaultPortForScheme(scheme);
      return StreamHostPort(scheme: scheme, host: parsed.host, port: port);
    }

    // Fallback manual authority parse when userinfo contains characters that
    // fail strict RFC 3986 Uri.tryParse.
    final afterScheme = clean.substring(scheme.length + 3);
    final authorityEnd = afterScheme.indexOf(RegExp(r'[/?#]'));
    final authority = authorityEnd >= 0
        ? afterScheme.substring(0, authorityEnd)
        : afterScheme;
    if (authority.isEmpty) return null;

    final atIdx = authority.lastIndexOf('@');
    final hostPort = atIdx >= 0 ? authority.substring(atIdx + 1) : authority;
    if (hostPort.isEmpty) return null;

    String host;
    int port = defaultPortForScheme(scheme);
    if (hostPort.startsWith('[')) {
      final closeBracket = hostPort.indexOf(']');
      if (closeBracket <= 1) return null;
      host = hostPort.substring(1, closeBracket);
      if (closeBracket + 1 < hostPort.length &&
          hostPort[closeBracket + 1] == ':') {
        port = int.tryParse(hostPort.substring(closeBracket + 2)) ?? port;
      }
    } else {
      final colonIdx = hostPort.lastIndexOf(':');
      if (colonIdx > 0) {
        final parsedPort = int.tryParse(hostPort.substring(colonIdx + 1));
        if (parsedPort != null && parsedPort > 0) {
          host = hostPort.substring(0, colonIdx);
          port = parsedPort;
        } else {
          host = hostPort;
        }
      } else {
        host = hostPort;
      }
    }

    if (host.isEmpty) return null;
    return StreamHostPort(scheme: scheme, host: host, port: port);
  }

  /// Performs a fast bounded TCP connect probe for RTSP/RTMP streams so
  /// unreachable LAN cameras fail quickly without wedging player internals.
  static Future<StreamReachabilityResult> probeSocketUrl(
    String rawUrl, {
    Duration timeout = defaultConnectTimeout,
  }) async {
    final sw = Stopwatch()..start();
    final endpoint = extractHostPort(rawUrl);
    if (endpoint == null || endpoint.host.isEmpty || endpoint.port <= 0) {
      sw.stop();
      return StreamReachabilityResult.failed(
        'Invalid stream address',
        elapsedMs: sw.elapsedMilliseconds,
      );
    }

    Socket? socket;
    try {
      socket = await Socket.connect(
        endpoint.host,
        endpoint.port,
        timeout: timeout,
      );
      sw.stop();
      return StreamReachabilityResult.ok(elapsedMs: sw.elapsedMilliseconds);
    } on TimeoutException {
      sw.stop();
      return StreamReachabilityResult.failed(
        '连接超时 (${endpoint.host}:${endpoint.port})',
        elapsedMs: sw.elapsedMilliseconds,
      );
    } on SocketException catch (e) {
      sw.stop();
      final detail = e.message.isNotEmpty ? e.message : 'Host unreachable';
      return StreamReachabilityResult.failed(
        '$detail (${endpoint.host}:${endpoint.port})',
        elapsedMs: sw.elapsedMilliseconds,
      );
    } catch (e) {
      sw.stop();
      return StreamReachabilityResult.failed(
        '$e',
        elapsedMs: sw.elapsedMilliseconds,
      );
    } finally {
      try {
        socket?.destroy();
      } catch (_) {}
    }
  }

  /// Configures libmpv's `demuxer-lavf-o` before opening a stream so RTSP
  /// connections enforce a bounded FFmpeg socket timeout (mpv intentionally
  /// skips `--network-timeout` for RTSP), while keeping HTTP/HLS defaults intact.
  static Future<void> configureMpvDemuxerOptions(
    Player? player,
    String url,
  ) async {
    final platform = player?.platform;
    if (platform is! NativePlayer) return;

    final options = isRtspUrl(url)
        ? <String>['timeout=$rtspLavfTimeoutUs', ..._defaultLavfOptions]
        : _defaultLavfOptions;
    try {
      await platform.setProperty('demuxer-lavf-o', options.join(','));
    } catch (_) {}
  }

  /// Detects a stale FFmpeg/libmpv transport error belonging to a different host
  /// than the currently active stream (e.g. an aborted RTSP connect error
  /// arriving milliseconds after switching to the next channel).
  static bool isStaleForeignHostError(String error, String? activeStreamUrl) {
    if (activeStreamUrl == null || activeStreamUrl.isEmpty) return false;
    final activeHost = extractHostPort(activeStreamUrl)?.host.toLowerCase();
    if (activeHost == null || activeHost.isEmpty) return false;

    final match = RegExp(
      r'\b(?:tcp|rtsp|rtsps|rtmp|rtmps|http|https)://(?:[^@\s/]+@)?(\[[^\]]+\]|[^:/?\s]+)',
      caseSensitive: false,
    ).firstMatch(error);
    if (match == null) return false;

    var errorHost = (match.group(1) ?? '').toLowerCase();
    if (errorHost.startsWith('[') && errorHost.endsWith(']')) {
      errorHost = errorHost.substring(1, errorHost.length - 1);
    }
    if (errorHost.isEmpty) return false;
    return errorHost != activeHost;
  }
}
