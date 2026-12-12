import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_iptv/core/i18n/app_strings.dart';
import 'package:flutter_iptv/core/services/service_locator.dart';
import 'package:flutter_iptv/core/utils/audio_normalizer.dart';
import 'package:flutter_iptv/features/epg/providers/epg_provider.dart';
import 'package:flutter_iptv/features/multi_screen/providers/multi_screen_provider.dart';
import 'package:flutter_iptv/features/player/providers/player_provider.dart';
import 'package:flutter_iptv/features/settings/providers/dlna_provider.dart';
import 'package:flutter_iptv/features/settings/providers/settings_provider.dart';
import 'package:flutter_iptv/features/settings/screens/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' hide PlayerState;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _VolumeFakePlayer extends PlatformPlayer {
  _VolumeFakePlayer() : super(configuration: const PlayerConfiguration());

  @override
  Future<void> open(Playable playable, {bool play = true}) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setRate(double rate) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await ServiceLocator.initPrefs();
    await ServiceLocator.prefs.clear();
  });

  test('LoudnessGainTracker attenuates loud channels, lifts quiet ones, and ignores silence', () {
    final tracker = LoudnessGainTracker();
    tracker.reset(fastAdapt: true);

    // Simulate loud channel (raw peak ~0.80, e.g. cctv8k at -12 dB)
    var gain = 1.0;
    for (var i = 0; i < 40; i++) {
      final measuredPeak = (0.80 * gain).clamp(0.0, 1.0);
      gain = tracker.update(
        measuredPeak: measuredPeak,
        appliedLinearScale: gain,
        dtSeconds: 0.06,
      );
    }
    expect(gain, lessThan(0.65));
    expect(gain, greaterThanOrEqualTo(LoudnessGainTracker.minGain));

    // Switch channel -> resets gain to 1.0 and adapts fast to quiet channel (raw peak ~0.18, e.g. cctv4k)
    tracker.reset(fastAdapt: true);
    expect(tracker.currentGain, 1.0);
    gain = 1.0;
    for (var i = 0; i < 60; i++) {
      final measuredPeak = (0.18 * gain).clamp(0.0, 1.0);
      gain = tracker.update(
        measuredPeak: measuredPeak,
        appliedLinearScale: gain,
        dtSeconds: 0.06,
      );
    }
    expect(gain, greaterThan(1.5));
    expect(gain, lessThanOrEqualTo(LoudnessGainTracker.maxGain));

    // Near-silence must NOT boost background hiss
    final gainBeforeSilence = gain;
    for (var i = 0; i < 20; i++) {
      gain = tracker.update(
        measuredPeak: 0.002 * gain,
        appliedLinearScale: gain,
        dtSeconds: 0.06,
      );
    }
    expect(gain, closeTo(gainBeforeSilence, 0.001));
  });

  test('WindowsLoudnessController polls peak meter and resets cleanly when disabled', () async {
    var fakeRawPeak = 0.80;
    final gains = <double>[];
    var currentScale = 1.0;
    final controller = WindowsLoudnessController(
      isActive: () => true,
      getAppliedLinearScale: () => currentScale,
      onGainChanged: (g) {
        gains.add(g);
        currentScale = g;
      },
      readPeak: () async => (fakeRawPeak * currentScale).clamp(0.0, 1.0),
    );
    addTearDown(controller.dispose);

    controller.setEnabled(true);
    for (var i = 0; i < 25; i++) {
      await controller.pollOnceForTesting();
    }
    expect(gains, isNotEmpty);
    expect(controller.currentGain, lessThan(0.75));

    controller.setEnabled(false);
    expect(controller.currentGain, 1.0);
    expect(gains.last, 1.0);
  });

  test('SettingsProvider persists and resets volumeNormalization', () async {
    final settings = SettingsProvider();
    expect(settings.volumeNormalization, isFalse);

    await settings.setVolumeNormalization(true);
    expect(settings.volumeNormalization, isTrue);
    expect(ServiceLocator.prefs.getBool('volume_normalization'), isTrue);

    final reloaded = SettingsProvider();
    expect(reloaded.volumeNormalization, isTrue);

    await reloaded.resetSettings();
    expect(reloaded.volumeNormalization, isFalse);
    expect(ServiceLocator.prefs.getBool('volume_normalization'), isFalse);
  });

  test('PlayerProvider and MultiScreenProvider load and toggle volumeNormalization',
      () async {
    await ServiceLocator.prefs.setBool('volume_normalization', true);

    final playerProvider = PlayerProvider.withPlayer(
      Player(platformPlayer: _VolumeFakePlayer()),
      resolveUrl: (url) async => url,
    );
    addTearDown(playerProvider.dispose);

    playerProvider.loadVolumeSettings();
    expect(playerProvider.volumeNormalization, isTrue);

    var playerNotified = 0;
    playerProvider.addListener(() => playerNotified++);
    playerProvider.setVolumeNormalization(false);
    expect(playerProvider.volumeNormalization, isFalse);
    expect(playerNotified, 1);

    final multiScreen = MultiScreenProvider.withPlayers(
      resolveUrl: (url) async => url,
      createPlayer: (_) => Player(platformPlayer: _VolumeFakePlayer()),
    );
    addTearDown(multiScreen.dispose);

    multiScreen.setVolumeSettings(1.0, 0);
    expect(multiScreen.volumeNormalization, isTrue);

    multiScreen.setVolumeNormalization(false);
    expect(multiScreen.volumeNormalization, isFalse);

    multiScreen.setVolumeSettings(1.0, 5, volumeNormalization: true);
    expect(multiScreen.volumeNormalization, isTrue);
  });

  testWidgets(
      'SettingsScreen exposes volume normalization switch and syncs providers',
      (tester) async {
    final settings = SettingsProvider();
    final playerProvider = PlayerProvider.withPlayer(
      Player(platformPlayer: _VolumeFakePlayer()),
      resolveUrl: (url) async => url,
    );
    final multiScreen = MultiScreenProvider.withPlayers(
      resolveUrl: (url) async => url,
      createPlayer: (_) => Player(platformPlayer: _VolumeFakePlayer()),
    );
    final epg = EpgProvider();
    final dlna = DlnaProvider();
    addTearDown(() {
      playerProvider.dispose();
      multiScreen.dispose();
      epg.dispose();
      dlna.dispose();
    });

    await tester.binding.setSurfaceSize(const Size(1280, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: settings),
          ChangeNotifierProvider.value(value: playerProvider),
          ChangeNotifierProvider.value(value: multiScreen),
          ChangeNotifierProvider.value(value: epg),
          ChangeNotifierProvider.value(value: dlna),
        ],
        child: const MaterialApp(
          locale: Locale('zh'),
          localizationsDelegates: [
            AppStrings.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: [Locale('zh'), Locale('en')],
          home: Scaffold(body: SettingsScreen(embedded: true)),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Expand Playback section if collapsed, then scroll to 音量平衡.
    final playbackHeader = find.text('播放');
    if (playbackHeader.evaluate().isNotEmpty &&
        find.text('音量平衡').evaluate().isEmpty) {
      await tester.tap(playbackHeader.first);
      await tester.pumpAndSettle();
    }

    await tester.scrollUntilVisible(
      find.text('音量平衡'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    expect(find.text('音量平衡'), findsOneWidget);
    expect(find.textContaining('未实现'), findsNothing);
    expect(settings.volumeNormalization, isFalse);

    await tester.tap(find.text('音量平衡'));
    await tester.pumpAndSettle();

    expect(settings.volumeNormalization, isTrue);
    expect(playerProvider.volumeNormalization, isTrue);
    expect(multiScreen.volumeNormalization, isTrue);
  });
}
