import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../features/settings/providers/settings_provider.dart';
import '../i18n/app_strings.dart';
import '../platform/platform_detector.dart';
import '../theme/app_theme.dart';
import '../theme/color_scheme_data.dart';
import '../theme/color_scheme_manager.dart';
import 'color_scheme_card.dart';
import 'custom_color_picker_dialog.dart';

class ColorSchemeDialog extends StatefulWidget {
  const ColorSchemeDialog({super.key});

  @override
  State<ColorSchemeDialog> createState() => _ColorSchemeDialogState();
}

class _ColorSchemeDialogState extends State<ColorSchemeDialog> {
  Brightness? _browsingBrightness;
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();
    final strings = AppStrings.of(context);
    final theme = Theme.of(context);
    final canBrowseBoth = !PlatformDetector.isTV;
    final brightness = _browsingBrightness ?? theme.brightness;
    final isDark = brightness == Brightness.dark;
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
        maxHeight: MediaQuery.sizeOf(context).width >= 760 && !canBrowseBoth
            ? 580
            : 640,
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
            if (canBrowseBoth) ...[
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: SegmentedButton<Brightness>(
                  segments: [
                    ButtonSegment(
                      value: Brightness.dark,
                      icon: const Icon(Icons.dark_mode_outlined),
                      label: Text(strings?.themeDark ?? 'Dark'),
                    ),
                    ButtonSegment(
                      value: Brightness.light,
                      icon: const Icon(Icons.light_mode_outlined),
                      label: Text(strings?.themeLight ?? 'Light'),
                    ),
                  ],
                  selected: {brightness},
                  showSelectedIcon: false,
                  onSelectionChanged: (selection) {
                    if (_scroll.hasClients) _scroll.jumpTo(0);
                    setState(() => _browsingBrightness = selection.single);
                  },
                ),
              ),
              const SizedBox(height: 10),
            ],
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  const gap = 12.0;
                  final width = constraints.maxWidth;
                  final columns = width >= 680 ? 4 : (width >= 420 ? 3 : 2);
                  final cardWidth = (width - gap * (columns - 1)) / columns;
                  return Scrollbar(
                    controller: _scroll,
                    child: SingleChildScrollView(
                      controller: _scroll,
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
                                  brightness: brightness,
                                  isSelected: scheme.id == activeId,
                                  onTap: () => _apply(
                                      context, settings, scheme, brightness),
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
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    autofocus: activeId.startsWith('custom_'),
                    onPressed: () async {
                      await showDialog<bool>(
                        context: context,
                        builder: (context) => CustomColorPickerDialog(
                          brightness: brightness,
                          switchMode: brightness != theme.brightness,
                        ),
                      );
                    },
                    icon: const Icon(Icons.palette_outlined),
                    label: Text(
                      strings?.customColorPicker ?? 'Custom Color Picker',
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(
                    MaterialLocalizations.of(context).closeButtonLabel,
                  ),
                ),
              ],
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
    Brightness brightness,
  ) {
    settings.setThemeSkin(
      scheme.id,
      brightness,
      switchMode: brightness != Theme.of(context).brightness,
    );
  }
}
