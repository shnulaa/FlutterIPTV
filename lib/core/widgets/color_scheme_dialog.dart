import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../features/settings/providers/settings_provider.dart';
import '../i18n/app_strings.dart';
import '../theme/app_theme.dart';
import '../theme/color_scheme_data.dart';
import '../theme/color_scheme_manager.dart';
import 'color_scheme_card.dart';
import 'custom_color_picker_dialog.dart';

class ColorSchemeDialog extends StatelessWidget {
  const ColorSchemeDialog({super.key});

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();
    final strings = AppStrings.of(context);
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final schemes = isDark
        ? ColorSchemeManager.darkSchemes
        : ColorSchemeManager.lightSchemes;
    final activeId =
        isDark ? settings.darkColorScheme : settings.lightColorScheme;
    final title = strings?.selectColorScheme ?? 'Choose a theme skin';

    return Dialog(
      backgroundColor: AppTheme.getSurfaceColor(context),
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      constraints: BoxConstraints(
        maxWidth: 920,
        maxHeight: MediaQuery.sizeOf(context).width >= 760 ? 580 : 640,
      ),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 12, 18, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                    child: Text(title, style: theme.textTheme.headlineMedium)),
                IconButton(
                  tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  const gap = 12.0;
                  final width = constraints.maxWidth;
                  final columns = width >= 680 ? 4 : (width >= 420 ? 3 : 2);
                  final cardWidth = (width - gap * (columns - 1)) / columns;
                  return Scrollbar(
                    child: SingleChildScrollView(
                      primary: true,
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: FocusTraversalGroup(
                        child: Wrap(
                          spacing: gap,
                          runSpacing: gap,
                          children: [
                            for (final scheme in schemes)
                              SizedBox(
                                width: cardWidth,
                                child: ColorSchemeCard(
                                  key: ValueKey(scheme.id),
                                  scheme: scheme,
                                  isSelected: scheme.id == activeId,
                                  onTap: () =>
                                      _apply(context, settings, scheme, isDark),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              autofocus: activeId.startsWith('custom_'),
              onPressed: () => showDialog<void>(
                context: context,
                builder: (context) => const CustomColorPickerDialog(),
              ),
              icon: const Icon(Icons.palette_outlined),
              label: Text(strings?.customColorPicker ?? 'Custom Color Picker'),
            ),
          ],
        ),
      ),
    );
  }

  void _apply(
    BuildContext context,
    SettingsProvider settings,
    ColorSchemeData scheme,
    bool isDark,
  ) {
    final strings = AppStrings.of(context);
    final name = AppStrings.themeLabel(context, scheme.nameKey, scheme.id);
    final messenger = ScaffoldMessenger.of(context);

    if (isDark) {
      settings.setDarkColorScheme(scheme.id);
    } else {
      settings.setLightColorScheme(scheme.id);
    }

    Navigator.pop(context);
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          (strings?.colorSchemeChanged ?? 'Color scheme changed to: {scheme}')
              .replaceFirst('{scheme}', name),
        ),
      ),
    );
  }
}
