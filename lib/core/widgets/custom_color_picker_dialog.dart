import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../theme/app_theme.dart';
import '../i18n/app_strings.dart';
import '../platform/platform_detector.dart';
import '../../features/settings/providers/settings_provider.dart';
import 'tv_focusable.dart';
import '../services/service_locator.dart';

/// 自定义颜色选择器对话框
/// 支持丰富多色系调色板 + HSL 精细调节 + HEX 输入，点击颜色实时预览应用且不自动关闭对话框
class CustomColorPickerDialog extends StatefulWidget {
  const CustomColorPickerDialog({
    super.key,
    required this.brightness,
    required this.switchMode,
  });

  final Brightness brightness;
  final bool switchMode;

  @override
  State<CustomColorPickerDialog> createState() =>
      _CustomColorPickerDialogState();
}

class _CustomColorPickerDialogState extends State<CustomColorPickerDialog> {
  Color _selectedColor = const Color(0xFFB39DDB);
  late HSLColor _hsl;
  final FocusNode _firstColorFocusNode = FocusNode();
  final TextEditingController _hexController = TextEditingController();
  bool _hasApplied = false;

  // 80 色全色系调色板（柔和粉彩 / 绯红玫粉 / 紫罗兰靛蓝 / 晴空深海 / 青碧翡翠 / 暖阳金橙 / 复古质感 / 极简莫兰迪）
  static const List<Color> _presetColors = [
    // 1. 柔和粉彩（保留首色兼容历史）
    Color(0xFFF8BBD0),
    Color(0xFFF48FB1),
    Color(0xFFE1BEE7),
    Color(0xFFCE93D8),
    Color(0xFFD1C4E9),
    Color(0xFFB39DDB),
    Color(0xFFBBDEFB),
    Color(0xFF81D4FA),
    Color(0xFFB2DFDB),
    Color(0xFFFFE0B2),

    // 2. 绯红与玫粉
    Color(0xFFFF1744),
    Color(0xFFE11D48),
    Color(0xFFF43F5E),
    Color(0xFFFB7185),
    Color(0xFFEC4899),
    Color(0xFFE91E8C),
    Color(0xFFFF4FD8),
    Color(0xFFD946EF),
    Color(0xFFBE185D),
    Color(0xFF9F1239),

    // 3. 紫罗兰与靛蓝
    Color(0xFFC084FC),
    Color(0xFFA855F7),
    Color(0xFF9333EA),
    Color(0xFF8B5CF6),
    Color(0xFF7C3AED),
    Color(0xFF6D28D9),
    Color(0xFF6366F1),
    Color(0xFF4F46E5),
    Color(0xFF4338CA),
    Color(0xFF3730A3),

    // 4. 晴空与深海蓝
    Color(0xFF60A5FA),
    Color(0xFF3B82F6),
    Color(0xFF2563EB),
    Color(0xFF1D4ED8),
    Color(0xFF1E40AF),
    Color(0xFF38BDF8),
    Color(0xFF0EA5E9),
    Color(0xFF0284C7),
    Color(0xFF06B6D4),
    Color(0xFF0891B2),

    // 5. 青碧与翡翠绿
    Color(0xFF22D3EE),
    Color(0xFF2DD4BF),
    Color(0xFF14B8A6),
    Color(0xFF0D9488),
    Color(0xFF0F766E),
    Color(0xFF34D399),
    Color(0xFF10B981),
    Color(0xFF059669),
    Color(0xFF22C55E),
    Color(0xFF16A34A),

    // 6. 嫩芽与暖阳金橙
    Color(0xFF84CC16),
    Color(0xFF65A30D),
    Color(0xFFFACC15),
    Color(0xFFEAB308),
    Color(0xFFF59E0B),
    Color(0xFFD97706),
    Color(0xFFF97316),
    Color(0xFFEA580C),
    Color(0xFFEF4444),
    Color(0xFFDC2626),

    // 7. 复古流金与质感深色
    Color(0xFFE6C27A),
    Color(0xFFD4A373),
    Color(0xFFC89D54),
    Color(0xFFB45309),
    Color(0xFF9A3412),
    Color(0xFF7C2D12),
    Color(0xFF881337),
    Color(0xFF581C87),
    Color(0xFF1E3A8A),
    Color(0xFF134E4A),

    // 8. 极简莫兰迪与中性灰
    Color(0xFFE2E8F0),
    Color(0xFFCBD5E1),
    Color(0xFF94A3B8),
    Color(0xFF64748B),
    Color(0xFF475569),
    Color(0xFF334155),
    Color(0xFFA8A29E),
    Color(0xFF78716C),
    Color(0xFF57534E),
    Color(0xFF27272A),
  ];

  @override
  void initState() {
    super.initState();
    _loadCurrentCustomColor();
    _hsl = HSLColor.fromColor(_selectedColor);
    _syncHexText(_selectedColor);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && PlatformDetector.isTV) {
        _firstColorFocusNode.requestFocus();
      }
    });
  }

  void _loadCurrentCustomColor() {
    final settings = context.read<SettingsProvider>();
    final isDarkMode = widget.brightness == Brightness.dark;
    final currentSchemeId =
        isDarkMode ? settings.darkColorScheme : settings.lightColorScheme;

    if (currentSchemeId.startsWith('custom_')) {
      try {
        final colorHex = currentSchemeId.substring(7);
        final colorValue = int.parse(colorHex, radix: 16);
        _selectedColor = Color(colorValue);
      } catch (e) {
        ServiceLocator.log.d('Failed to parse custom color: $e');
      }
    }
  }

  void _syncHexText(Color color) {
    final hex = color.value
        .toRadixString(16)
        .padLeft(8, '0')
        .substring(2)
        .toUpperCase();
    if (_hexController.text.toUpperCase() != hex) {
      _hexController.text = hex;
    }
  }

  @override
  void dispose() {
    _firstColorFocusNode.dispose();
    _hexController.dispose();
    super.dispose();
  }

  void _selectAndApply(Color color, {bool updateHsl = true}) {
    final opaque = color.withAlpha(0xFF);
    setState(() {
      _selectedColor = opaque;
      if (updateHsl) {
        _hsl = HSLColor.fromColor(opaque);
      }
      _hasApplied = true;
    });
    _syncHexText(opaque);
    _applyColorLive(opaque);
  }

  void _applyHsl(HSLColor nextHsl) {
    final color = nextHsl.toColor().withAlpha(0xFF);
    setState(() {
      _hsl = nextHsl;
      _selectedColor = color;
      _hasApplied = true;
    });
    _syncHexText(color);
    _applyColorLive(color);
  }

  void _applyColorLive(Color color) {
    final settings = context.read<SettingsProvider>();
    final customSchemeId =
        'custom_${color.value.toRadixString(16).padLeft(8, '0')}';

    settings.setThemeSkin(
      customSchemeId,
      widget.brightness,
      switchMode: widget.switchMode,
    );
  }

  void _onHexSubmitted(String raw) {
    final clean = raw.trim().replaceFirst('#', '');
    if (clean.length != 6) return;
    final parsed = int.tryParse('FF$clean', radix: 16);
    if (parsed == null) return;
    _selectAndApply(Color(parsed));
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    final isTV = PlatformDetector.isTV;
    final screenSize = MediaQuery.sizeOf(context);
    final crossAxisCount = screenSize.width >= 540 ? 10 : 8;

    return PopScope(
      canPop: true,
      child: Dialog(
        backgroundColor: AppTheme.getSurfaceColor(context),
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
        ),
        child: Container(
          constraints: BoxConstraints(
            maxWidth: 640,
            maxHeight: screenSize.height * 0.86,
          ),
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 标题栏
              Row(
                children: [
                  Expanded(
                    child: Text(
                      strings?.customColorPicker ?? 'Custom Color Picker',
                      style: TextStyle(
                        color: AppTheme.getTextPrimary(context),
                        fontSize: 19,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  TVFocusable(
                    onSelect: () => Navigator.pop(context, _hasApplied),
                    focusScale: 1.0,
                    showFocusBorder: false,
                    builder: (context, isFocused, child) {
                      return Container(
                        decoration: BoxDecoration(
                          color: isFocused
                              ? AppTheme.getFocusBackgroundColor(context)
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: child,
                      );
                    },
                    child: IconButton(
                      tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
                      icon: const Icon(Icons.close_rounded),
                      onPressed: () => Navigator.pop(context, _hasApplied),
                      color: AppTheme.getTextMuted(context),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),

              // 当前选中颜色预览 + HEX 输入
              _buildColorPreview(isTV),
              const SizedBox(height: 12),

              // 非 TV 端提供 HSL 精细调色滑块（支持任意颜色微调）
              if (!isTV) ...[
                _buildHslSliders(),
                const SizedBox(height: 12),
              ],

              // 80 色丰富预设调色板
              Expanded(
                child: _buildColorPalette(crossAxisCount),
              ),

              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      isTV
                          ? '按 OK 实时切换颜色 · 按返回键关闭'
                          : (strings?.colorLivePreviewHint ??
                              '点击色块或拖动滑块实时生效，可继续选择'),
                      style: TextStyle(
                        color: AppTheme.getTextMuted(context),
                        fontSize: 12,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 12),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, _hasApplied),
                    child: Text(
                      MaterialLocalizations.of(context).closeButtonLabel,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildColorPreview(bool isTV) {
    final contrast = _getContrastColor(_selectedColor);
    final hexLabel =
        '#${_selectedColor.value.toRadixString(16).padLeft(8, '0').substring(2).toUpperCase()}';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            _selectedColor,
            _hsl.withHue((_hsl.hue + 20) % 360).toColor(),
          ],
        ),
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: _selectedColor.withOpacity(0.32),
            blurRadius: 14,
            spreadRadius: 1,
          ),
        ],
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  AppStrings.of(context)?.selectedColor ?? 'Selected Color',
                  style: TextStyle(
                    color: contrast.withOpacity(0.85),
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  hexLabel,
                  style: TextStyle(
                    color: contrast,
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    fontFamily: 'monospace',
                  ),
                ),
              ],
            ),
          ),
          if (!isTV)
            SizedBox(
              width: 118,
              child: TextField(
                controller: _hexController,
                maxLength: 6,
                style: TextStyle(
                  color: contrast,
                  fontFamily: 'monospace',
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
                decoration: InputDecoration(
                  isDense: true,
                  counterText: '',
                  prefixText: '#',
                  prefixStyle: TextStyle(
                    color: contrast.withOpacity(0.8),
                    fontFamily: 'monospace',
                    fontWeight: FontWeight.bold,
                  ),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  filled: true,
                  fillColor: contrast == Colors.white
                      ? Colors.black.withOpacity(0.22)
                      : Colors.white.withOpacity(0.45),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: BorderSide.none,
                  ),
                ),
                onChanged: (v) {
                  if (v.trim().length == 6) _onHexSubmitted(v);
                },
                onSubmitted: _onHexSubmitted,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildHslSliders() {
    final textStyle = TextStyle(
      color: AppTheme.getTextSecondary(context),
      fontSize: 12,
      fontWeight: FontWeight.w500,
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // 色相滑块（彩虹渐变背景）
        Row(
          children: [
            SizedBox(
              width: 42,
              child: Text(
                AppStrings.of(context)?.colorHue ?? '色相',
                style: textStyle,
              ),
            ),
            Expanded(
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Container(
                    height: 8,
                    margin: const EdgeInsets.symmetric(horizontal: 12),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(4),
                      gradient: const LinearGradient(
                        colors: [
                          Color(0xFFFF0000),
                          Color(0xFFFFFF00),
                          Color(0xFF00FF00),
                          Color(0xFF00FFFF),
                          Color(0xFF0000FF),
                          Color(0xFFFF00FF),
                          Color(0xFFFF0000),
                        ],
                      ),
                    ),
                  ),
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 8,
                      activeTrackColor: Colors.transparent,
                      inactiveTrackColor: Colors.transparent,
                      thumbColor: Colors.white,
                      thumbShape:
                          const RoundSliderThumbShape(enabledThumbRadius: 7),
                      overlayShape:
                          const RoundSliderOverlayShape(overlayRadius: 14),
                    ),
                    child: Slider(
                      value: _hsl.hue.clamp(0.0, 360.0),
                      min: 0,
                      max: 360,
                      onChanged: (h) => _applyHsl(_hsl.withHue(h)),
                    ),
                  ),
                ],
              ),
            ),
            SizedBox(
              width: 36,
              child: Text(
                '${_hsl.hue.round()}°',
                textAlign: TextAlign.end,
                style: textStyle,
              ),
            ),
          ],
        ),
        // 饱和度 + 亮度并排，紧凑不占空间
        Row(
          children: [
            SizedBox(
              width: 42,
              child: Text(
                AppStrings.of(context)?.colorSaturation ?? '饱和',
                style: textStyle,
              ),
            ),
            Expanded(
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 4,
                  activeTrackColor: _selectedColor,
                  thumbColor: _selectedColor,
                  thumbShape:
                      const RoundSliderThumbShape(enabledThumbRadius: 6),
                  overlayShape:
                      const RoundSliderOverlayShape(overlayRadius: 12),
                ),
                child: Slider(
                  value: _hsl.saturation.clamp(0.0, 1.0),
                  min: 0.0,
                  max: 1.0,
                  onChanged: (s) => _applyHsl(_hsl.withSaturation(s)),
                ),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 32,
              child: Text(
                AppStrings.of(context)?.colorLightness ?? '亮度',
                style: textStyle,
              ),
            ),
            Expanded(
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 4,
                  activeTrackColor: _selectedColor,
                  thumbColor: _selectedColor,
                  thumbShape:
                      const RoundSliderThumbShape(enabledThumbRadius: 6),
                  overlayShape:
                      const RoundSliderOverlayShape(overlayRadius: 12),
                ),
                child: Slider(
                  value: _hsl.lightness.clamp(0.15, 0.88),
                  min: 0.15,
                  max: 0.88,
                  onChanged: (l) => _applyHsl(_hsl.withLightness(l)),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildColorPalette(int crossAxisCount) {
    return FocusTraversalGroup(
      child: GridView.builder(
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: crossAxisCount,
          crossAxisSpacing: 8,
          mainAxisSpacing: 8,
          childAspectRatio: 1.0,
        ),
        itemCount: _presetColors.length,
        itemBuilder: (context, index) {
          final color = _presetColors[index];
          final isSelected = color.value == _selectedColor.value;

          return TVFocusable(
            focusNode: index == 0 ? _firstColorFocusNode : null,
            autofocus: index == 0 && PlatformDetector.isTV,
            onSelect: () => _selectAndApply(color),
            focusScale: 1.0,
            showFocusBorder: false,
            builder: (context, isFocused, child) {
              final isLightColor = _isLightColor(color);
              final borderColor = isLightColor ? Colors.black : Colors.white;

              return AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                decoration: BoxDecoration(
                  color: color,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: isSelected
                        ? borderColor
                        : isFocused
                            ? borderColor.withOpacity(0.85)
                            : Colors.black.withOpacity(0.12),
                    width: isSelected
                        ? 3
                        : isFocused
                            ? 2
                            : 1,
                  ),
                  boxShadow: [
                    if (isFocused || isSelected)
                      BoxShadow(
                        color: color.withOpacity(0.45),
                        blurRadius: isFocused ? 12 : 8,
                        spreadRadius: 1,
                      ),
                  ],
                ),
                child: child,
              );
            },
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: () => _selectAndApply(color),
                borderRadius: BorderRadius.circular(10),
                child: Center(
                  child: isSelected
                      ? Icon(
                          Icons.check_rounded,
                          color: _getContrastColor(color),
                          size: 20,
                        )
                      : null,
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  bool _isLightColor(Color color) {
    final luminance =
        (0.299 * color.red + 0.587 * color.green + 0.114 * color.blue) / 255;
    return luminance > 0.7;
  }

  Color _getContrastColor(Color color) {
    final luminance =
        (0.299 * color.red + 0.587 * color.green + 0.114 * color.blue) / 255;
    return luminance > 0.55 ? Colors.black : Colors.white;
  }
}
