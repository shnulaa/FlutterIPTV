import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';
import '../i18n/app_strings.dart';
import '../theme/app_theme.dart';
import '../platform/windows_pip_channel.dart';

/// 自动隐藏的Windows标题栏
/// 鼠标移到顶部区域时显示，移开后自动隐藏
class WindowTitleBar extends StatefulWidget {
  static const height = 32.0;

  final String title;
  final Widget? leading;
  final List<Widget>? actions;

  const WindowTitleBar({
    super.key,
    this.title = 'Lotus IPTV',
    this.leading,
    this.actions,
  });

  @override
  State<WindowTitleBar> createState() => _WindowTitleBarState();
}

class _WindowTitleBarState extends State<WindowTitleBar> {
  bool _isVisible = false;
  bool _hasTitleFocus = false;
  Timer? _hideTimer;

  // 触发区域高度（鼠标进入此区域显示标题栏）
  static const double _triggerHeight = 8.0;
  // 标题栏高度
  // 自动隐藏延迟
  static const Duration _hideDelay = Duration(milliseconds: 1500);

  @override
  void initState() {
    super.initState();
    // 监听 mini 模式状态变化
    WindowsPipChannel.pipModeNotifier.addListener(_onPipModeChanged);
    WindowsPipChannel.fullscreenNotifier.addListener(_onPipModeChanged);
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    WindowsPipChannel.pipModeNotifier.removeListener(_onPipModeChanged);
    WindowsPipChannel.fullscreenNotifier.removeListener(_onPipModeChanged);
    super.dispose();
  }

  void _onPipModeChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  void _showTitleBar() {
    _hideTimer?.cancel();
    if (!_isVisible) {
      setState(() => _isVisible = true);
    }
  }

  void _startHideTimer() {
    _hideTimer?.cancel();
    if (_hasTitleFocus) return;
    _hideTimer = Timer(_hideDelay, () {
      if (mounted) {
        setState(() => _isVisible = false);
      }
    });
  }

  void _cancelHideTimer() {
    _hideTimer?.cancel();
  }

  @override
  Widget build(BuildContext context) {
    if (!Platform.isWindows) {
      return const SizedBox.shrink();
    }

    // Mini 模式下完全不显示标题栏
    if (WindowsPipChannel.isInPipMode) {
      return const SizedBox.shrink();
    }
    final strings = AppStrings.of(context);
    final autoHide = WindowsPipChannel.isFullscreen;

    return Stack(
      children: [
        // 触发区域（始终存在，用于检测鼠标进入）
        if (autoHide)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: _triggerHeight,
            child: MouseRegion(
              onEnter: (_) => _showTitleBar(),
              onExit: (_) => _startHideTimer(),
              child: Container(color: Colors.transparent),
            ),
          ),
        // 标题栏（带动画）
        AnimatedPositioned(
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
          top: !autoHide || _isVisible ? 0 : -WindowTitleBar.height,
          left: 0,
          right: 0,
          height: WindowTitleBar.height,
          child: MouseRegion(
            onEnter: (_) => _cancelHideTimer(),
            onExit: (_) {
              if (autoHide) _startHideTimer();
            },
            child: Focus(
              canRequestFocus: false,
              onFocusChange: (focused) {
                _hasTitleFocus = focused;
                if (focused) {
                  _showTitleBar();
                } else {
                  _startHideTimer();
                }
              },
              child: Container(
                height: WindowTitleBar.height,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: Theme.of(context).brightness == Brightness.dark
                        ? [
                            AppTheme.getBackgroundColor(context),
                            AppTheme.getPrimaryColor(context).withOpacity(0.15),
                            AppTheme.getBackgroundColor(context),
                          ]
                        : [
                            AppTheme.getBackgroundColor(context),
                            AppTheme.getBackgroundColor(context)
                                .withOpacity(0.9),
                            AppTheme.getPrimaryColor(context).withOpacity(0.08),
                          ],
                  ),
                  border: Border(
                    bottom: BorderSide(
                      color: AppTheme.getPrimaryColor(context)
                          .withValues(alpha: 0.28),
                    ),
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.3),
                      blurRadius: 4,
                      offset: const Offset(0, 2),
                    ),
                  ],
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onPanStart: (_) => windowManager.startDragging(),
                        onDoubleTap: () async {
                          if (await windowManager.isMaximized()) {
                            await windowManager.unmaximize();
                          } else {
                            await windowManager.maximize();
                          }
                        },
                        child: Row(
                          children: [
                            const SizedBox(width: 12),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(4),
                              child: Image.asset(
                                'assets/icons/app_icon.png',
                                width: 18,
                                height: 18,
                                errorBuilder: (_, __, ___) => Icon(
                                  Icons.live_tv,
                                  size: 18,
                                  color: AppTheme.getPrimaryColor(context),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                widget.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: AppTheme.getTextSecondary(context),
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                  decoration: TextDecoration.none,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    // Window buttons
                    _WindowButton(
                      icon: Icons.remove,
                      tooltip: strings?.minimizeWindow ?? 'Minimize window',
                      onPressed: () => windowManager.minimize(),
                    ),
                    _MaximizeButton(),
                    _WindowButton(
                      icon: Icons.close,
                      tooltip:
                          MaterialLocalizations.of(context).closeButtonTooltip,
                      hoverColor: Colors.red,
                      onPressed: WindowsPipChannel.closeWindow,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _WindowButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  final Color? hoverColor;

  const _WindowButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.hoverColor,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      type: MaterialType.transparency,
      child: IconButton(
        tooltip: tooltip,
        onPressed: onPressed,
        icon: Icon(icon, size: 16),
        style: IconButton.styleFrom(
          fixedSize: const Size(46, 32),
          minimumSize: Size.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          padding: EdgeInsets.zero,
          shape: const RoundedRectangleBorder(),
          foregroundColor: AppTheme.getTextSecondary(context),
          overlayColor: hoverColor ?? Theme.of(context).colorScheme.primary,
        ),
      ),
    );
  }
}

class _MaximizeButton extends StatefulWidget {
  @override
  State<_MaximizeButton> createState() => _MaximizeButtonState();
}

class _MaximizeButtonState extends State<_MaximizeButton> with WindowListener {
  bool _isMaximized = false;
  int _stateVersion = 0;

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    _syncMaximized();
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  Future<void> _syncMaximized() async {
    final version = _stateVersion;
    final value = await windowManager.isMaximized();
    if (mounted && version == _stateVersion) _showMaximized(value);
  }

  void _showMaximized(bool value) {
    _stateVersion++;
    if (mounted && _isMaximized != value) {
      setState(() => _isMaximized = value);
    }
  }

  @override
  void onWindowMaximize() => _showMaximized(true);

  @override
  void onWindowUnmaximize() => _showMaximized(false);

  @override
  void onWindowRestore() => _syncMaximized();

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    return _WindowButton(
      icon: _isMaximized ? Icons.filter_none : Icons.crop_square,
      tooltip: _isMaximized
          ? strings?.restoreWindow ?? 'Restore window'
          : strings?.maximizeWindow ?? 'Maximize window',
      onPressed: () async {
        if (await windowManager.isMaximized()) {
          await windowManager.unmaximize();
        } else {
          await windowManager.maximize();
        }
      },
    );
  }
}
