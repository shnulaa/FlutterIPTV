import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../theme/app_theme.dart';

/// A widget that provides D-Pad focus support for TV and desktop navigation
class TVFocusable extends StatefulWidget {
  final Widget child;
  final Widget Function(BuildContext context, bool isFocused, Widget child)? builder;
  final VoidCallback? onSelect;
  final VoidCallback? onFocus;
  final VoidCallback? onBlur;
  final VoidCallback? onLeft;
  final VoidCallback? onRight;
  final VoidCallback? onUp;
  final VoidCallback? onDown;
  final bool autofocus;
  final bool enabled;
  final FocusNode? focusNode;
  final double focusScale;
  final bool showFocusBorder;
  final BorderRadius? borderRadius;

  const TVFocusable({
    super.key,
    required this.child,
    this.builder,
    this.onSelect,
    this.onFocus,
    this.onBlur,
    this.onLeft,
    this.onRight,
    this.onUp,
    this.onDown,
    this.autofocus = false,
    this.enabled = true,
    this.focusNode,
    this.focusScale = 1.05,
    this.showFocusBorder = true,
    this.borderRadius,
  });

  @override
  State<TVFocusable> createState() => _TVFocusableState();
}

class _TVFocusableState extends State<TVFocusable> {
  late FocusNode _focusNode;
  bool _ownsFocusNode = false;
  bool _isFocused = false;

  @override
  void initState() {
    super.initState();
    _ownsFocusNode = widget.focusNode == null;
    _focusNode = widget.focusNode ?? FocusNode();
  }

  @override
  void didUpdateWidget(covariant TVFocusable oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      if (_ownsFocusNode) {
        _focusNode.dispose();
      }
      _ownsFocusNode = widget.focusNode == null;
      _focusNode = widget.focusNode ?? FocusNode();
    }
  }

  @override
  void dispose() {
    if (_ownsFocusNode) {
      _focusNode.dispose();
    }
    super.dispose();
  }

  void _handleFocusChange(bool hasFocus) {
    if (!mounted || _isFocused == hasFocus) return;
    setState(() => _isFocused = hasFocus);

    if (hasFocus) {
      widget.onFocus?.call();
    } else {
      widget.onBlur?.call();
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;

    final key = event.logicalKey;

    // Handle selection
    if (key == LogicalKeyboardKey.select || key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.space) {
      widget.onSelect?.call();
      return KeyEventResult.handled;
    }

    // Handle directional navigation callbacks
    if (key == LogicalKeyboardKey.arrowLeft) {
      if (widget.onLeft != null) {
        widget.onLeft!();
        return KeyEventResult.handled;
      }
      // 不拦截左键，让系统默认处理（移动到左边的元素）
      // 如果左边没有元素了，系统会自动移到菜单
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.arrowRight && widget.onRight != null) {
      widget.onRight!();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp && widget.onUp != null) {
      widget.onUp!();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown && widget.onDown != null) {
      widget.onDown!();
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final focusedChild = widget.builder != null
        ? widget.builder!(context, _isFocused, widget.child)
        : widget.child;

    return Focus(
      focusNode: _focusNode,
      autofocus: widget.autofocus,
      canRequestFocus: widget.enabled,
      onFocusChange: _handleFocusChange,
      onKeyEvent: _handleKeyEvent,
      child: GestureDetector(
        onTap: widget.onSelect,
        child: MouseRegion(
          cursor: widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
          onEnter: (_) {
            if (!_focusNode.hasFocus && widget.enabled) {
              _focusNode.requestFocus();
            }
          },
          child: RepaintBoundary(
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                // 仅在焦点状态变化时触发隐式缩放动画，避免每帧重建卡片子树
                AnimatedScale(
                  scale: _isFocused ? widget.focusScale : 1.0,
                  duration: const Duration(milliseconds: 120),
                  curve: Curves.easeOutCubic,
                  child: focusedChild,
                ),
                // 焦点边框（不缩放，贴合原始尺寸）
                if (widget.showFocusBorder && _isFocused)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: Container(
                        decoration: BoxDecoration(
                          borderRadius: widget.borderRadius ?? BorderRadius.circular(AppTheme.radiusMedium),
                          border: Border.all(
                            color: AppTheme.getPrimaryColor(context),
                            width: 3,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: AppTheme.getPrimaryColor(context).withAlpha(102),
                              blurRadius: 16,
                              spreadRadius: 2,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A FocusTraversalGroup that uses a grid-based traversal policy
/// suitable for TV interfaces
class TVFocusTraversalGroup extends StatelessWidget {
  final Widget child;
  final FocusTraversalPolicy? policy;

  const TVFocusTraversalGroup({
    super.key,
    required this.child,
    this.policy,
  });

  @override
  Widget build(BuildContext context) {
    return FocusTraversalGroup(
      policy: policy ?? ReadingOrderTraversalPolicy(),
      child: child,
    );
  }
}

/// Custom traversal policy optimized for grid layouts
class GridTraversalPolicy extends ReadingOrderTraversalPolicy {
  final int crossAxisCount;

  GridTraversalPolicy({required this.crossAxisCount});
}
