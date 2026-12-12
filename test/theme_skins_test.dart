import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_iptv/core/i18n/app_strings.dart';
import 'package:flutter_iptv/core/platform/platform_detector.dart';
import 'package:flutter_iptv/core/services/service_locator.dart';
import 'package:flutter_iptv/core/theme/app_theme.dart';
import 'package:flutter_iptv/core/theme/color_scheme_manager.dart';
import 'package:flutter_iptv/core/widgets/color_scheme_dialog.dart';
import 'package:flutter_iptv/features/settings/providers/settings_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('new skins keep text and filled controls legible', () {
    const dark = ColorSchemeManager.darkSchemes;
    const light = ColorSchemeManager.lightSchemes;

    expect(dark, hasLength(18));
    expect(light, hasLength(18));
    expect(
        {...dark.map((s) => s.id), ...light.map((s) => s.id)}, hasLength(36));

    final newSkins = [...dark, ...light].where((s) => s.surfaceColor != null);
    expect(newSkins, hasLength(24));
    for (final skin in newSkins) {
      final theme = dark.contains(skin)
          ? AppThemeDynamic.getDarkTheme(skin.id)
          : AppThemeDynamic.getLightTheme(skin.id);
      final colors = theme.colorScheme;
      expect(theme.scaffoldBackgroundColor, skin.backgroundColor);
      expect(colors.surface, skin.surfaceColor);
      expect(theme.cardTheme.color, skin.cardColor);
      for (final background in [
        theme.scaffoldBackgroundColor,
        colors.surface,
        theme.cardColor,
      ]) {
        expect(
            contrast(colors.onSurface, background), greaterThanOrEqualTo(4.5),
            reason: skin.id);
        expect(contrast(colors.onSurfaceVariant, background),
            greaterThanOrEqualTo(4.5),
            reason: skin.id);
        expect(contrast(colors.primary, background), greaterThanOrEqualTo(3),
            reason: skin.id);
      }
      expect(contrast(Colors.white, colors.primaryContainer),
          greaterThanOrEqualTo(4.5),
          reason: skin.id);
      expect(contrast(Colors.white, colors.secondaryContainer),
          greaterThanOrEqualTo(4.5),
          reason: skin.id);
    }

    expect(
      AppThemeDynamic.getDarkTheme('ocean').scaffoldBackgroundColor,
      AppTheme.backgroundColorDark,
    );
    expect(
      AppThemeDynamic.getLightTheme('custom_ff006060').colorScheme.primary,
      const Color(0xFF006060),
    );
    expect(
      contrast(
        Colors.white,
        AppThemeDynamic.getLightTheme('custom_fff8bbd0')
            .colorScheme
            .primaryContainer,
      ),
      greaterThanOrEqualTo(4.5),
    );
  });

  testWidgets(
      'chooses a dark skin by remote and switches to light from the compact picker',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'Lotus IPTV',
      packageName: 'com.flutteriptv.flutter_iptv',
      version: '1.5.32',
      buildNumber: '192',
      buildSignature: '',
    );
    await ServiceLocator.initPrefs();
    final settings = SettingsProvider();
    addTearDown(settings.dispose);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    addTearDown(() => PlatformDetector.setTVMode(false));

    PlatformDetector.setTVMode(true);
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    await tester.pumpWidget(ChangeNotifierProvider.value(
      value: settings,
      child: Consumer<SettingsProvider>(
        builder: (context, settings, _) => MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppThemeDynamic.getLightTheme(settings.lightColorScheme),
          darkTheme: AppThemeDynamic.getDarkTheme(settings.darkColorScheme),
          themeMode:
              settings.themeMode == 'light' ? ThemeMode.light : ThemeMode.dark,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => const ColorSchemeDialog(),
                ),
                child: const Text('Open picker'),
              ),
            ),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('Open picker'));
    await tester.pumpAndSettle();
    expect(find.text('Cinema'), findsOneWidget);
    expect(find.byType(SegmentedButton<Brightness>), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(settings.darkColorScheme, 'cinema');
    expect(ServiceLocator.prefs.getString('dark_color_scheme'), 'cinema');
    // Dialog remains open so users can continue trying other themes
    expect(find.byType(ColorSchemeDialog), findsOneWidget);
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(ColorSchemeDialog), findsNothing);

    PlatformDetector.setTVMode(false);
    await tester.binding.setSurfaceSize(const Size(360, 640));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open picker'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('mint')), findsNothing);
    await tester.tap(find.text('Light'));
    await tester.pumpAndSettle();
    final mint = find.byKey(const ValueKey('mint'));
    await tester.ensureVisible(mint);
    await tester.pumpAndSettle();
    await tester.tap(mint);
    await tester.pumpAndSettle();
    expect(settings.lightColorScheme, 'mint');
    expect(settings.darkColorScheme, 'cinema');
    expect(settings.themeMode, 'light');
    expect(ServiceLocator.prefs.getString('light_color_scheme'), 'mint');
    expect(ServiceLocator.prefs.getString('theme_mode'), 'light');
    // Dialog remains open after picking Mint so user can switch directly to Dark & Custom picker
    expect(find.byType(ColorSchemeDialog), findsOneWidget);
    final theme = Theme.of(tester.element(find.text('Open picker')));
    expect(theme.brightness, Brightness.light);
    expect(theme.scaffoldBackgroundColor,
        AppThemeDynamic.getLightTheme('mint').scaffoldBackgroundColor);

    await tester.tap(find.text('Dark'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Custom Color Picker'));
    await tester.pumpAndSettle();
    final swatches = find.descendant(
      of: find.byType(GridView),
      matching: find.byType(InkWell),
    );
    await tester.tap(swatches.first);
    await tester.pumpAndSettle();
    // Custom color picker remains open so users can keep trying colors live
    expect(find.byType(Dialog), findsNWidgets(2));
    expect(ServiceLocator.prefs.getString('theme_mode'), 'dark');
    expect(
        ServiceLocator.prefs.getString('dark_color_scheme'), 'custom_fff8bbd0');
    expect(ServiceLocator.prefs.getString('light_color_scheme'), 'mint');

    // User can tap a second swatch without reopening the dialog
    await tester.tap(swatches.at(1));
    await tester.pumpAndSettle();
    expect(
        ServiceLocator.prefs.getString('dark_color_scheme'), 'custom_fff48fb1');

    // Closing custom picker returns to ColorSchemeDialog, then closing dismisses all dialogs
    await tester.tap(find.text('Close').last);
    await tester.pumpAndSettle();
    expect(find.byType(ColorSchemeDialog), findsOneWidget);
    await tester.tap(find.text('Close').last);
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

double contrast(Color first, Color second) {
  final a = first.computeLuminance() + 0.05;
  final b = second.computeLuminance() + 0.05;
  return a > b ? a / b : b / a;
}
