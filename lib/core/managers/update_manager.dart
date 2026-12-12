import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/app_update.dart';
import '../services/update_service.dart';
import '../widgets/update_dialog.dart';
import '../services/service_locator.dart';

class UpdateManager {
  static final UpdateManager _instance = UpdateManager._internal();
  factory UpdateManager() => _instance;
  UpdateManager._internal();

  final UpdateService _updateService = UpdateService();

  // Android 安装 APK 的 MethodChannel
  static const _installChannel = MethodChannel('com.flutteriptv/install');

  /// 检查更新并显示更新对话框
  Future<void> checkAndShowUpdateDialog(BuildContext context,
      {bool forceCheck = false}) async {
    try {
      ServiceLocator.log.d('UPDATE_MANAGER: 开始检查更新...');

      final update =
          await _updateService.checkForUpdates(forceCheck: forceCheck);

      if (update != null && context.mounted) {
        ServiceLocator.log.d('UPDATE_MANAGER: 发现新版本，显示更新对话框');
        await _showUpdateDialog(context, update);
      } else {
        ServiceLocator.log.d('UPDATE_MANAGER: 没有发现新版本');
      }
    } catch (e) {
      ServiceLocator.log.d('UPDATE_MANAGER: 检查更新时发生错误: $e');
    }
  }

  /// 手动检查更新
  Future<void> manualCheckForUpdate(BuildContext context) async {
    try {
      ServiceLocator.log.d('UPDATE_MANAGER: 手动检查更新...');

      // 显示加载提示
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Row(
            children: [
              SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
                ),
              ),
              SizedBox(width: 16),
              Text('正在检查更新...'),
            ],
          ),
          duration: Duration(seconds: 2),
        ),
      );

      final update = await _updateService.checkForUpdates(forceCheck: true);

      // 隐藏加载提示
      if (context.mounted) {
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
      }

      if (update != null && context.mounted) {
        ServiceLocator.log.d('UPDATE_MANAGER: 发现新版本，显示更新对话框');
        await _showUpdateDialog(context, update);
      } else if (context.mounted) {
        ServiceLocator.log.d('UPDATE_MANAGER: 已是最新版本');
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('已是最新版本'),
            backgroundColor: Colors.green,
          ),
        );
      }
    } catch (e) {
      ServiceLocator.log.d('UPDATE_MANAGER: 手动检查更新时发生错误: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('检查更新失败: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  /// 显示更新对话框
  Future<void> _showUpdateDialog(BuildContext context, AppUpdate update) async {
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => UpdateDialog(
        update: update,
        onUpdate: () => Navigator.of(context).pop(true),
        onCancel: () {
          Navigator.of(context).pop();
          ServiceLocator.log.d('UPDATE_MANAGER: 用户选择稍后更新');
        },
      ),
    );
    if (confirmed == true && context.mounted) {
      await _handleUpdate(context, update);
    }
  }

  /// 处理更新操作
  Future<void> _handleUpdate(BuildContext context, AppUpdate update) async {
    try {
      ServiceLocator.log.d('UPDATE_MANAGER: 用户选择立即更新');

      if (Platform.isAndroid) {
        await _downloadAndInstallAndroid(context, update);
      } else if (Platform.isWindows) {
        await _downloadAndInstallWindows(context, update);
      } else {
        // 其他平台打开下载页面
        await _updateService.openDownloadPage();
      }
    } catch (e) {
      ServiceLocator.log.d('UPDATE_MANAGER: 处理更新时发生错误: $e');
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('更新失败: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  /// Android 下载并安装 APK
  Future<void> _downloadAndInstallAndroid(
      BuildContext context, AppUpdate update) async {
    double progress = 0;
    bool cancelled = false;
    void Function(void Function())? dialogSetState;
    BuildContext? dialogContext;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        dialogContext = ctx;
        return StatefulBuilder(
          builder: (context, setState) {
            dialogSetState = setState;
            return AlertDialog(
              title: const Text('下载更新'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  LinearProgressIndicator(value: progress),
                  const SizedBox(height: 16),
                  Text('${(progress * 100).toStringAsFixed(1)}%'),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () {
                    cancelled = true;
                    Navigator.of(ctx).pop();
                  },
                  child: const Text('取消'),
                ),
              ],
            );
          },
        );
      },
    );

    try {
      final file = await _updateService.downloadUpdate(
        update,
        onProgress: (p) {
          if (!cancelled && dialogSetState != null) {
            progress = p;
            dialogSetState!(() {});
          }
        },
      );

      if (cancelled) {
        ServiceLocator.log.d('UPDATE_MANAGER: 用户取消下载');
        // 删除未完成的下载文件
        if (file != null && await file.exists()) {
          await _discardDownload(file);
        }
        return;
      }

      // 关闭下载对话框
      if (dialogContext != null && dialogContext!.mounted) {
        Navigator.of(dialogContext!).pop();
      }

      if (file != null) {
        ServiceLocator.log.d('UPDATE_MANAGER: 下载完成，开始安装: ${file.path}');
        await _installApk(file.path);

        // 安装启动后删除缓存文件（延迟删除，确保安装程序已读取文件）
        Future.delayed(const Duration(seconds: 5), () async {
          try {
            if (await file.exists()) {
              await _discardDownload(file);
              ServiceLocator.log.d('UPDATE_MANAGER: 已删除安装缓存文件');
            }
          } catch (e) {
            ServiceLocator.log.d('UPDATE_MANAGER: 删除缓存文件失败: $e');
          }
        });
      } else {
        final detail = _updateService.lastError;
        throw Exception(
          detail != null && detail.isNotEmpty ? '下载失败 ($detail)' : '下载失败',
        );
      }
    } catch (e) {
      ServiceLocator.log.d('UPDATE_MANAGER: 下载失败: $e');
      if (dialogContext != null && dialogContext!.mounted) {
        Navigator.of(dialogContext!).pop();
      }
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('下载失败: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  /// 调用原生方法安装 APK
  Future<void> _installApk(String filePath) async {
    try {
      await _installChannel.invokeMethod('installApk', {'filePath': filePath});
    } catch (e) {
      ServiceLocator.log.d('UPDATE_MANAGER: 安装 APK 失败: $e');
      rethrow;
    }
  }

  Future<void> _downloadAndInstallWindows(
      BuildContext context, AppUpdate update) async {
    final navigator = Navigator.of(context, rootNavigator: true);
    final cancel = Completer<void>();
    final progress = ValueNotifier<double?>(null);
    var transferFinished = false;
    final route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('下载更新'),
        content: ValueListenableBuilder<double?>(
          valueListenable: progress,
          builder: (context, value, _) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              LinearProgressIndicator(value: value),
              if (value != null) ...[
                const SizedBox(height: 16),
                Text('${(value * 100).toStringAsFixed(1)}%'),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
        ],
      ),
    );
    final dismissed = navigator.push(route).whenComplete(() {
      if (!transferFinished && !cancel.isCompleted) cancel.complete();
    });

    File? file;
    try {
      file = await _updateService.downloadUpdate(
        update,
        cancel: cancel.future,
        onProgress: (value) => progress.value = value,
      );
    } finally {
      transferFinished = true;
      if (navigator.mounted && route.isActive) navigator.removeRoute(route);
      await dismissed;
      progress.dispose();
    }
    if (cancel.isCompleted || !context.mounted) {
      if (file != null) await _discardDownload(file);
      return;
    }
    if (file == null) {
      final detail = _updateService.lastError;
      throw StateError(
        detail != null && detail.isNotEmpty ? '下载失败 ($detail)' : '下载失败',
      );
    }

    final install = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('下载完成'),
        content: const Text('是否立即运行安装程序？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('稍后'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('立即安装'),
          ),
        ],
      ),
    );
    if (install != true) {
      await _discardDownload(file);
      return;
    }

    try {
      await Process.start(file.path, [], mode: ProcessStartMode.detached);
    } catch (_) {
      await _discardDownload(file);
      rethrow;
    }
    exit(0);
  }

  Future<void> _discardDownload(File file) async {
    try {
      if (await file.exists()) await file.delete();
      await file.parent.delete();
    } catch (error) {
      ServiceLocator.log.w('UPDATE: 清理下载文件失败: $error');
    }
  }

  /// 获取当前应用版本
  Future<String> getCurrentVersion() async {
    try {
      return await _updateService.getCurrentVersion();
    } catch (e) {
      ServiceLocator.log.d('UPDATE_MANAGER: 获取当前版本失败: $e');
      return '0.0.0';
    }
  }
}
