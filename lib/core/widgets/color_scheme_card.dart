import 'package:flutter/material.dart';

import '../i18n/app_strings.dart';
import '../theme/app_theme.dart';
import '../theme/color_scheme_data.dart';
import 'tv_focusable.dart';

class ColorSchemeCard extends StatelessWidget {
  const ColorSchemeCard({
    super.key,
    required this.scheme,
    required this.isSelected,
    required this.onTap,
  });

  final ColorSchemeData scheme;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final name = AppStrings.themeLabel(context, scheme.nameKey, scheme.id);
    final description =
        AppStrings.themeLabel(context, scheme.descriptionKey, '');
    final borderRadius = BorderRadius.circular(14);

    return Semantics(
      button: true,
      selected: isSelected,
      child: TVFocusable(
        onSelect: onTap,
        autofocus: isSelected,
        focusScale: 1.0,
        showFocusBorder: false,
        builder: (context, isFocused, child) {
          final borderColor = isFocused || isSelected
              ? theme.colorScheme.primary
              : AppTheme.getGlassBorderColor(context);
          return DecoratedBox(
            decoration: BoxDecoration(
              color: isFocused
                  ? Color.alphaBlend(theme.focusColor, theme.cardColor)
                  : theme.cardColor,
              borderRadius: borderRadius,
              border: Border.all(color: borderColor, width: isFocused ? 3 : 1),
            ),
            child: child,
          );
        },
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ExcludeSemantics(
                child: _SchemePreview(
                  background: scheme.backgroundColor ??
                      (isDark
                          ? AppTheme.backgroundColorDark
                          : AppTheme.backgroundColorLight),
                  surface: scheme.surfaceColor ??
                      (isDark
                          ? AppTheme.surfaceColorDark
                          : AppTheme.surfaceColorLight),
                  card: scheme.cardColor ??
                      (isDark
                          ? AppTheme.cardColorDark
                          : AppTheme.cardColorLight),
                  gradient: LinearGradient(
                    colors: [
                      scheme.filledAccent(
                          scheme.primaryColor, theme.brightness),
                      scheme.filledAccent(
                          scheme.secondaryColor, theme.brightness),
                    ],
                  ),
                  accent: scheme.primaryColor,
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                  if (isSelected)
                    Icon(
                      Icons.check_circle_rounded,
                      size: 18,
                      color: theme.colorScheme.primary,
                    ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                description,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SchemePreview extends StatelessWidget {
  const _SchemePreview({
    required this.background,
    required this.surface,
    required this.card,
    required this.gradient,
    required this.accent,
  });

  final Color background;
  final Color surface;
  final Color card;
  final Gradient gradient;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final outline = AppTheme.getGlassBorderColor(context);
    return Container(
      height: 66,
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        color: background,
        border: Border.all(color: outline),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            width: 20,
            padding: const EdgeInsets.all(4),
            decoration: BoxDecoration(
              color: surface,
              borderRadius: BorderRadius.circular(4),
            ),
            alignment: Alignment.topCenter,
            child: _previewBlock(height: 5, color: accent),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _previewBlock(height: 12, gradient: gradient),
                const SizedBox(height: 5),
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                          child: _previewBlock(color: card, outline: outline)),
                      const SizedBox(width: 4),
                      Expanded(child: _previewBlock(color: card)),
                      const SizedBox(width: 4),
                      Expanded(child: _previewBlock(color: card)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _previewBlock({
    double? height,
    Color? color,
    Color? outline,
    Gradient? gradient,
  }) {
    return Container(
      height: height,
      decoration: BoxDecoration(
        color: color,
        gradient: gradient,
        border: outline == null ? null : Border.all(color: outline),
        borderRadius: BorderRadius.circular(3),
      ),
    );
  }
}
