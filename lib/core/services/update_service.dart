import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:version/version.dart';
import 'package:path_provider/path_provider.dart';
import '../constants/github_proxy_presets.dart';
import '../models/app_update.dart';
import 'service_locator.dart';

class UpdateService {
  UpdateService({
    Future<Directory> Function()? temporaryDirectory,
    Uri? versionUri,
    Duration downloadTimeout = const Duration(seconds: 30),
    Duration checkTimeout = const Duration(seconds: 12),
    String? Function()? githubProxyProvider,
    List<String>? fallbackProxies,
  })  : _temporaryDirectory = temporaryDirectory ?? getTemporaryDirectory,
        _customVersionUri = versionUri,
        _downloadTimeout = downloadTimeout,
        _checkTimeout = checkTimeout,
        _githubProxyProvider = githubProxyProvider,
        _fallbackProxies = fallbackProxies;

  final Future<Directory> Function() _temporaryDirectory;
  final Uri? _customVersionUri;
  final Duration _downloadTimeout;
  final Duration _checkTimeout;
  final String? Function()? _githubProxyProvider;
  final List<String>? _fallbackProxies;

  static const String _rawVersionJsonUrl =
      'https://raw.githubusercontent.com/shnulaa/FlutterIPTV/main/docs/version.json';
  static const String _githubReleasesUrl =
      'https://github.com/shnulaa/FlutterIPTV/releases';
  static const String _updateUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

  // 检查更新的间隔时间（小时）
  static const int _checkUpdateInterval = 24;
  static const String _lastUpdateCheckKey = 'last_update_check';

  String? _lastError;
  String? get lastError => _lastError;

  String get _preferredProxy {
    final override = _githubProxyProvider?.call();
    if (override != null) {
      return GithubProxyPresets.normalizeProxy(override);
    }
    return ServiceLocator.settings?.githubProxy ??
        GithubProxyPresets.defaultProxy;
  }

  List<Uri> _resolveVersionUris() {
    final customUri = _customVersionUri;
    if (customUri != null) {
      return [customUri];
    }
    return GithubProxyPresets.buildCandidateUris(
      _rawVersionJsonUrl,
      preferredProxy: _preferredProxy,
      fallbackProxies: _fallbackProxies,
    );
  }

  /// 检查是否有可用更新
  Future<AppUpdate?> checkForUpdates({bool forceCheck = false}) async {
    _lastError = null;
    try {
      ServiceLocator.log.d('UPDATE: 开始检查更新...');

      // 检查是否需要检查更新（除非强制检查）
      if (!forceCheck) {
        final lastCheck = await _getLastUpdateCheckTime();
        final now = DateTime.now();
        if (lastCheck != null &&
            now.difference(lastCheck).inHours < _checkUpdateInterval) {
          ServiceLocator.log.d('UPDATE: 距离上次检查不足24小时，跳过本次检查');
          return null;
        }
      }

      // 获取当前应用版本
      final currentVersion = await getCurrentVersion();
      ServiceLocator.log.d('UPDATE: 当前应用版本: $currentVersion');

      // 获取最新发布信息
      final latestRelease = await _fetchLatestRelease();
      if (latestRelease == null) {
        final detail = _lastError;
        ServiceLocator.log.w('UPDATE: 无法获取最新发布信息 ($detail)');
        if (forceCheck) {
          throw HttpException(
            detail != null && detail.isNotEmpty
                ? '无法获取最新版本信息 ($detail)'
                : '无法获取最新版本信息',
          );
        }
        return null;
      }

      ServiceLocator.log.d('UPDATE: 最新发布版本: ${latestRelease.version}');

      // 比较版本号
      if (_isNewerVersion(latestRelease.version, currentVersion)) {
        ServiceLocator.log.d('UPDATE: 发现新版本可用！');
        await _saveLastUpdateCheckTime();
        return latestRelease;
      } else {
        ServiceLocator.log.d('UPDATE: 已是最新版本');
        await _saveLastUpdateCheckTime();
        return null;
      }
    } catch (e) {
      ServiceLocator.log.w('UPDATE: 检查更新时发生错误: $e');
      if (forceCheck) rethrow;
      return null;
    }
  }

  /// 获取当前应用版本
  Future<String> getCurrentVersion() async {
    try {
      final packageInfo = await PackageInfo.fromPlatform();
      return packageInfo.version;
    } catch (e) {
      ServiceLocator.log.d('UPDATE: 获取当前版本失败: $e');
      return '0.0.0';
    }
  }

  /// 从配置的 GitHub 镜像节点（含自动回退）获取最新发布信息
  Future<AppUpdate?> _fetchLatestRelease() async {
    final candidates = _resolveVersionUris();
    String? lastError;

    for (final uri in candidates) {
      try {
        ServiceLocator.log.d('UPDATE: 尝试获取版本信息: $uri');

        final response = await http.get(
          uri,
          headers: const {
            'User-Agent': _updateUserAgent,
            'Accept': 'application/json, text/plain, */*',
            'Cache-Control': 'no-cache',
          },
        ).timeout(_checkTimeout);

        if (response.statusCode == 200) {
          final body = utf8.decode(response.bodyBytes, allowMalformed: true);
          final decoded = json.decode(body);
          if (decoded is Map<String, dynamic> &&
              decoded['version'] is String &&
              (decoded['version'] as String).isNotEmpty) {
            _lastError = null;
            return await AppUpdate.fromVersionJsonAsync(decoded);
          }
          lastError = '无效版本信息 (${uri.host})';
          ServiceLocator.log.w('UPDATE: $lastError');
        } else {
          lastError = 'HTTP ${response.statusCode} (${uri.host})';
          ServiceLocator.log.w('UPDATE: 获取版本信息失败: $lastError');
        }
      } catch (e) {
        lastError = _formatError(e, uri);
        ServiceLocator.log.w('UPDATE: 获取发布信息出错 ($uri): $e');
      }
    }

    _lastError = lastError;
    return null;
  }

  /// 比较版本号，判断是否为新版本
  bool _isNewerVersion(String newVersion, String currentVersion) {
    try {
      final newVer = Version.parse(newVersion);
      final currentVer = Version.parse(currentVersion);
      return newVer > currentVer;
    } catch (e) {
      ServiceLocator.log.d('UPDATE: 版本号比较失败: $e');
      return false;
    }
  }

  /// 打开下载页面
  Future<bool> openDownloadPage() async {
    try {
      final uri = Uri.parse(_githubReleasesUrl);
      ServiceLocator.log.d('UPDATE: 打开下载页面: $_githubReleasesUrl');
      return await launchUrl(
        uri,
        mode: LaunchMode.externalApplication,
      );
    } catch (e) {
      ServiceLocator.log.d('UPDATE: 打开下载页面失败: $e');
      return false;
    }
  }

  Future<File?> downloadUpdate(
    AppUpdate update, {
    void Function(double)? onProgress,
    Future<void>? cancel,
  }) async {
    if (update.downloadUrl.isEmpty) return null;
    _lastError = null;

    var cancelled = false;
    cancel?.whenComplete(() => cancelled = true);

    final candidates = GithubProxyPresets.buildCandidateUris(
      update.downloadUrl,
      preferredProxy: _preferredProxy,
      fallbackProxies: _fallbackProxies,
    );

    String? lastError;

    for (final uri in candidates) {
      if (cancelled) return null;

      final client = http.Client();
      Directory? destination;
      IOSink? sink;
      var finished = false;

      try {
        ServiceLocator.log.d('UPDATE: 尝试下载更新: $uri');
        final request = http.AbortableRequest('GET', uri, abortTrigger: cancel)
          ..headers['User-Agent'] = _updateUserAgent;
        final response = await client.send(request).timeout(_downloadTimeout);
        if (response.statusCode != 200) {
          throw HttpException('HTTP ${response.statusCode}', uri: uri);
        }

        destination = await (await _temporaryDirectory())
            .createTemp('flutteriptv-update-');
        final extension = Platform.isWindows ? 'exe' : 'apk';
        final file = File('${destination.path}/flutteriptv-update.$extension');
        final encoding = response.headers['content-encoding'];
        final expectedBytes = encoding == null || encoding == 'identity'
            ? response.contentLength
            : null;
        var receivedBytes = 0;
        sink = file.openWrite();
        await sink
            .addStream(response.stream.timeout(_downloadTimeout).map((chunk) {
          receivedBytes += chunk.length;
          if (expectedBytes != null && expectedBytes > 0) {
            onProgress
                ?.call((receivedBytes / expectedBytes).clamp(0, 1).toDouble());
          }
          return chunk;
        }));
        await sink.close();
        sink = null;
        if (receivedBytes == 0 ||
            (expectedBytes != null && receivedBytes != expectedBytes)) {
          throw const FormatException('Update download is incomplete');
        }
        finished = true;
        _lastError = null;
        return file;
      } on http.RequestAbortedException {
        return null;
      } catch (error) {
        if (cancelled) return null;
        lastError = _formatError(error, uri);
        ServiceLocator.log.w('UPDATE: 下载更新失败 ($uri): $error');
      } finally {
        client.close();
        if (sink != null) {
          try {
            await sink.close();
          } catch (error) {
            ServiceLocator.log.w('UPDATE: 关闭下载文件失败: $error');
          }
        }
        if (!finished && destination != null) {
          try {
            // The directory was created for this transfer and contains only its file.
            for (final entity in await destination.list().toList()) {
              if (entity is File) await entity.delete();
            }
            await destination.delete();
          } catch (error) {
            ServiceLocator.log.w('UPDATE: 清理未完成下载失败: $error');
          }
        }
      }
    }

    _lastError = lastError;
    return null;
  }

  String _formatError(Object error, Uri uri) {
    final host = uri.host.isEmpty ? uri.toString() : uri.host;
    if (error is TimeoutException) {
      return '请求超时 ($host)';
    }
    if (error is HttpException) {
      return '${error.message} ($host)';
    }
    if (error is HandshakeException) {
      return 'SSL证书验证失败 ($host)';
    }
    if (error is SocketException) {
      return '网络连接失败 ($host)';
    }
    if (error is FormatException) {
      return '响应内容异常 ($host)';
    }
    return '$error ($host)';
  }

  /// 获取上次检查更新的时间
  Future<DateTime?> _getLastUpdateCheckTime() async {
    try {
      final prefs = ServiceLocator.prefs;
      final timestamp = prefs.getInt(_lastUpdateCheckKey);
      if (timestamp != null) {
        return DateTime.fromMillisecondsSinceEpoch(timestamp);
      }
      return null;
    } catch (e) {
      ServiceLocator.log.d('UPDATE: 获取上次检查时间失败: $e');
      return null;
    }
  }

  /// 保存上次检查更新的时间
  Future<void> _saveLastUpdateCheckTime() async {
    try {
      final prefs = ServiceLocator.prefs;
      await prefs.setInt(
          _lastUpdateCheckKey, DateTime.now().millisecondsSinceEpoch);
      ServiceLocator.log.d('UPDATE: 保存检查时间: ${DateTime.now()}');
    } catch (e) {
      ServiceLocator.log.d('UPDATE: 保存检查时间失败: $e');
    }
  }
}
