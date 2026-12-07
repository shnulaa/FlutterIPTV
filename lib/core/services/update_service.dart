import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:version/version.dart';
import 'package:path_provider/path_provider.dart';
import '../models/app_update.dart';
import 'service_locator.dart';

class UpdateService {
  UpdateService({
    Future<Directory> Function()? temporaryDirectory,
    Uri? versionUri,
    Duration downloadTimeout = const Duration(seconds: 15),
  })  : _temporaryDirectory = temporaryDirectory ?? getTemporaryDirectory,
        _versionUri = versionUri ?? Uri.parse(_versionJsonUrl),
        _downloadTimeout = downloadTimeout;

  final Future<Directory> Function() _temporaryDirectory;
  final Uri _versionUri;
  final Duration _downloadTimeout;
  // 使用 GitHub Pages 静态文件，无请求次数限制
  // static const String _versionJsonUrl = 'https://shnulaa.github.io/FlutterIPTV/version.json';
  // static const String _githubReleasesUrl = 'https://github.com/shnulaa/FlutterIPTV/releases';

  static const String _versionJsonUrl =
      'https://hk.gh-proxy.org/https://raw.githubusercontent.com/shnulaa/FlutterIPTV/main/docs/version.json';
  static const String _githubReleasesUrl =
      'https://github.com/shnulaa/FlutterIPTV/releases';

  // 检查更新的间隔时间（小时）
  static const int _checkUpdateInterval = 24;
  static const String _lastUpdateCheckKey = 'last_update_check';

  /// 检查是否有可用更新
  Future<AppUpdate?> checkForUpdates({bool forceCheck = false}) async {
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
        ServiceLocator.log.d('UPDATE: 无法获取最新发布信息');
        if (forceCheck) throw const HttpException('无法获取最新版本信息');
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
      ServiceLocator.log.d('UPDATE: 检查更新时发生错误: $e');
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

  /// 从 GitHub Pages 获取最新发布信息
  Future<AppUpdate?> _fetchLatestRelease() async {
    try {
      final userAgent = ServiceLocator.settings?.userAgent ?? 'Wget/1.21.3';
      ServiceLocator.log.d('UPDATE: 检查更新 User-Agent: $userAgent');

      final response = await http.get(
        _versionUri,
        headers: {
          'User-Agent': userAgent,
          'Cache-Control': 'no-cache',
        },
      ).timeout(const Duration(seconds: 10));

      if (response.statusCode == 200) {
        final Map<String, dynamic> data = json.decode(response.body);
        // 使用异步方法获取正确的下载链接
        return await AppUpdate.fromVersionJsonAsync(data);
      } else {
        ServiceLocator.log.d('UPDATE: 获取版本信息失败，状态码: ${response.statusCode}');
      }
    } catch (e) {
      ServiceLocator.log.d('UPDATE: 获取发布信息时发生错误: $e');
    }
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
    final client = http.Client();
    Directory? destination;
    IOSink? sink;
    var finished = false;

    try {
      final uri = Uri.parse(update.downloadUrl);
      final request = http.AbortableRequest('GET', uri, abortTrigger: cancel)
        ..headers['User-Agent'] =
            ServiceLocator.settings?.userAgent ?? 'Wget/1.21.3';
      final response = await client.send(request).timeout(_downloadTimeout);
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode}', uri: uri);
      }

      destination =
          await (await _temporaryDirectory()).createTemp('flutteriptv-update-');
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
      return file;
    } on http.RequestAbortedException {
      return null;
    } catch (error) {
      ServiceLocator.log.w('UPDATE: 下载更新失败: $error');
      return null;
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
