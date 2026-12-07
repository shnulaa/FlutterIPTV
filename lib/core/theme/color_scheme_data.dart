import 'package:flutter/material.dart';

/// 配色方案数据模型
/// 定义单个配色方案的所有颜色信息
class ColorSchemeData {
  /// 唯一标识符，如 'lotus', 'ocean'
  final String id;
  
  /// 国际化键，如 'colorSchemeLotus'
  final String nameKey;
  
  /// 主色1（渐变起始色）
  final Color primaryColor;
  
  /// 主色2（渐变结束色）
  final Color secondaryColor;
  
  final Color? backgroundColor;
  final Color? surfaceColor;
  final Color? cardColor;
  final Color? mutedTextColor;
  final bool highContrast;
  
  /// 特点描述的国际化键
  final String descriptionKey;
  
  const ColorSchemeData({
    required this.id,
    required this.nameKey,
    required this.primaryColor,
    required this.secondaryColor,
    this.backgroundColor,
    this.surfaceColor,
    this.cardColor,
    this.mutedTextColor,
    this.highContrast = false,
    required this.descriptionKey,
  });

  // Filled controls and gradients use white labels throughout the app.
  Color filledAccent(Color accent, Brightness brightness) {
    final fill = surfaceColor != null && brightness == Brightness.dark
        ? Color.alphaBlend(const Color(0x80000000), accent)
        : accent;
    const maxLuminanceForWhiteText = 1.05 / 4.5 - 0.05;
    return fill.computeLuminance() <= maxLuminanceForWhiteText
        ? fill
        : Color.alphaBlend(const Color(0x90000000), fill);
  }
  
  /// 获取渐变色
  LinearGradient get gradient => LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [primaryColor, secondaryColor],
  );
  
  /// 获取焦点色（通常是主色1）
  Color get focusColor => primaryColor;
  
  /// 获取焦点边框色（主色1的亮色版本）
  Color get focusBorderColor {
    final hsl = HSLColor.fromColor(primaryColor);
    return hsl.withLightness((hsl.lightness + 0.2).clamp(0.0, 1.0)).toColor();
  }
  
  /// 获取柔和渐变（40% 透明度）
  LinearGradient get softGradient => LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [
      primaryColor.withOpacity(0.4),
      secondaryColor.withOpacity(0.4),
    ],
  );
}


// ============ 黑暗模式配色方案 ============

/// Lotus（莲花）- 粉紫渐变，优雅现代的品牌色
const darkLotus = ColorSchemeData(
  id: 'lotus',
  nameKey: 'colorSchemeLotus',
  primaryColor: Color(0xFFE91E8C),
  secondaryColor: Color(0xFF9C27B0),
  descriptionKey: 'colorSchemeDescLotus',
);

/// Ocean（海洋）- 蓝色渐变，冷静专业护眼
const darkOcean = ColorSchemeData(
  id: 'ocean',
  nameKey: 'colorSchemeOcean',
  primaryColor: Color(0xFF0EA5E9),
  secondaryColor: Color(0xFF0284C7),
  descriptionKey: 'colorSchemeDescOcean',
);

/// Forest（森林）- 绿色渐变，自然舒适护眼
const darkForest = ColorSchemeData(
  id: 'forest',
  nameKey: 'colorSchemeForest',
  primaryColor: Color(0xFF10B981),
  secondaryColor: Color(0xFF059669),
  descriptionKey: 'colorSchemeDescForest',
);

/// Sunset（日落）- 橙红渐变，温暖活力醒目
const darkSunset = ColorSchemeData(
  id: 'sunset',
  nameKey: 'colorSchemeSunset',
  primaryColor: Color(0xFFF97316),
  secondaryColor: Color(0xFFDC2626),
  descriptionKey: 'colorSchemeDescSunset',
);

/// Lavender（薰衣草）- 紫色渐变，神秘高贵柔和
const darkLavender = ColorSchemeData(
  id: 'lavender',
  nameKey: 'colorSchemeLavender',
  primaryColor: Color(0xFF8B5CF6),
  secondaryColor: Color(0xFF6D28D9),
  descriptionKey: 'colorSchemeDescLavender',
);

/// Midnight（午夜）- 深蓝渐变，深邃专注低调
const darkMidnight = ColorSchemeData(
  id: 'midnight',
  nameKey: 'colorSchemeMidnight',
  primaryColor: Color(0xFF1E40AF),
  secondaryColor: Color(0xFF1E3A8A),
  descriptionKey: 'colorSchemeDescMidnight',
);

const darkCinema = ColorSchemeData(
  id: 'cinema',
  nameKey: 'colorSchemeCinema',
  primaryColor: Color(0xFFF4BB63),
  secondaryColor: Color(0xFFE58D94),
  backgroundColor: Color(0xFF100D14),
  surfaceColor: Color(0xFF19131F),
  cardColor: Color(0xFF251B2B),
  mutedTextColor: Color(0xFFBCACBF),
  descriptionKey: 'colorSchemeDescCinema',
);

const darkAurora = ColorSchemeData(
  id: 'aurora',
  nameKey: 'colorSchemeAurora',
  primaryColor: Color(0xFF79EDC2),
  secondaryColor: Color(0xFF83B8FF),
  backgroundColor: Color(0xFF071817),
  surfaceColor: Color(0xFF0D2424),
  cardColor: Color(0xFF17322F),
  mutedTextColor: Color(0xFFA8C5C0),
  descriptionKey: 'colorSchemeDescAurora',
);

const darkGraphite = ColorSchemeData(
  id: 'graphite',
  nameKey: 'colorSchemeGraphite',
  primaryColor: Color(0xFFD4DCE6),
  secondaryColor: Color(0xFFA7B5C8),
  backgroundColor: Color(0xFF121416),
  surfaceColor: Color(0xFF1C2024),
  cardColor: Color(0xFF292E34),
  mutedTextColor: Color(0xFFB5BCC6),
  descriptionKey: 'colorSchemeDescGraphite',
);

const darkCopper = ColorSchemeData(
  id: 'copper',
  nameKey: 'colorSchemeCopper',
  primaryColor: Color(0xFFFFAE85),
  secondaryColor: Color(0xFFDE9B78),
  backgroundColor: Color(0xFF1B100C),
  surfaceColor: Color(0xFF291B14),
  cardColor: Color(0xFF38271E),
  mutedTextColor: Color(0xFFCAB2A5),
  descriptionKey: 'colorSchemeDescCopper',
);

const darkHighContrast = ColorSchemeData(
  id: 'high-contrast-dark',
  nameKey: 'colorSchemeHighContrast',
  primaryColor: Color(0xFFFFDF63),
  secondaryColor: Color(0xFFFFC46B),
  backgroundColor: Colors.black,
  surfaceColor: Color(0xFF101010),
  cardColor: Color(0xFF1A1A1A),
  mutedTextColor: Color(0xFFE3E3E3),
  highContrast: true,
  descriptionKey: 'colorSchemeDescHighContrastDark',
);

// ============ 明亮模式配色方案 ============

/// Lotus Light（莲花亮色）- 粉紫渐变 + 浅灰白背景
const lightLotus = ColorSchemeData(
  id: 'lotus-light',
  nameKey: 'colorSchemeLotusLight',
  primaryColor: Color(0xFFDB2777),
  secondaryColor: Color(0xFF7C3AED),
  backgroundColor: Color(0xFFF5F5F5),
  descriptionKey: 'colorSchemeDescLotusLight',
);

/// Sky（天空）- 天蓝渐变 + 浅蓝白背景
const lightSky = ColorSchemeData(
  id: 'sky',
  nameKey: 'colorSchemeSky',
  primaryColor: Color(0xFF0284C7),
  secondaryColor: Color(0xFF0369A1),
  backgroundColor: Color(0xFFF0F9FF),
  descriptionKey: 'colorSchemeDescSky',
);

/// Spring（春天）- 草绿渐变 + 浅绿白背景
const lightSpring = ColorSchemeData(
  id: 'spring',
  nameKey: 'colorSchemeSpring',
  primaryColor: Color(0xFF059669),
  secondaryColor: Color(0xFF047857),
  backgroundColor: Color(0xFFF0FDF4),
  descriptionKey: 'colorSchemeDescSpring',
);

/// Coral（珊瑚）- 珊瑚橙渐变 + 浅橙白背景
const lightCoral = ColorSchemeData(
  id: 'coral',
  nameKey: 'colorSchemeCoral',
  primaryColor: Color(0xFFEA580C),
  secondaryColor: Color(0xFFC2410C),
  backgroundColor: Color(0xFFFFF7ED),
  descriptionKey: 'colorSchemeDescCoral',
);

/// Violet（紫罗兰）- 紫罗兰渐变 + 浅紫白背景
const lightViolet = ColorSchemeData(
  id: 'violet',
  nameKey: 'colorSchemeViolet',
  primaryColor: Color(0xFF7C3AED),
  secondaryColor: Color(0xFF6D28D9),
  backgroundColor: Color(0xFFFAF5FF),
  descriptionKey: 'colorSchemeDescViolet',
);

/// Classic（经典）- 灰蓝渐变 + 纯白背景
const lightClassic = ColorSchemeData(
  id: 'classic',
  nameKey: 'colorSchemeClassic',
  primaryColor: Color(0xFF475569),
  secondaryColor: Color(0xFF334155),
  backgroundColor: Color(0xFFFFFFFF),
  descriptionKey: 'colorSchemeDescClassic',
);

const lightSand = ColorSchemeData(
  id: 'sand',
  nameKey: 'colorSchemeSand',
  primaryColor: Color(0xFF7C3D21),
  secondaryColor: Color(0xFF6D4829),
  backgroundColor: Color(0xFFF1E7D7),
  surfaceColor: Color(0xFFFAF1E3),
  cardColor: Color(0xFFFFF8EE),
  mutedTextColor: Color(0xFF685447),
  descriptionKey: 'colorSchemeDescSand',
);

const lightMint = ColorSchemeData(
  id: 'mint',
  nameKey: 'colorSchemeMint',
  primaryColor: Color(0xFF145E51),
  secondaryColor: Color(0xFF305876),
  backgroundColor: Color(0xFFE4F1EA),
  surfaceColor: Color(0xFFF1F8F3),
  cardColor: Color(0xFFFAFFFC),
  mutedTextColor: Color(0xFF435F56),
  descriptionKey: 'colorSchemeDescMint',
);

const lightGlacier = ColorSchemeData(
  id: 'glacier',
  nameKey: 'colorSchemeGlacier',
  primaryColor: Color(0xFF254D80),
  secondaryColor: Color(0xFF463E75),
  backgroundColor: Color(0xFFE7EEF8),
  surfaceColor: Color(0xFFF1F5FC),
  cardColor: Color(0xFFFCFDFF),
  mutedTextColor: Color(0xFF4F5C70),
  descriptionKey: 'colorSchemeDescGlacier',
);

const lightRose = ColorSchemeData(
  id: 'rose',
  nameKey: 'colorSchemeRose',
  primaryColor: Color(0xFF873A54),
  secondaryColor: Color(0xFF694575),
  backgroundColor: Color(0xFFF4E7EA),
  surfaceColor: Color(0xFFFCF1F4),
  cardColor: Color(0xFFFFF9FC),
  mutedTextColor: Color(0xFF69515A),
  descriptionKey: 'colorSchemeDescRose',
);

const lightHighContrast = ColorSchemeData(
  id: 'high-contrast-light',
  nameKey: 'colorSchemeHighContrast',
  primaryColor: Color(0xFF183D89),
  secondaryColor: Color(0xFF181818),
  backgroundColor: Colors.white,
  surfaceColor: Color(0xFFF7F7F7),
  cardColor: Color(0xFFEDEDED),
  mutedTextColor: Color(0xFF303030),
  highContrast: true,
  descriptionKey: 'colorSchemeDescHighContrastLight',
);
