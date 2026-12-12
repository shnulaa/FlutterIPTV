import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_iptv/core/i18n/app_strings.dart';
import 'package:flutter_iptv/core/models/channel.dart';
import 'package:flutter_iptv/core/services/service_locator.dart';
import 'package:flutter_iptv/core/utils/audio_track_selector.dart';
import 'package:flutter_iptv/features/multi_screen/providers/multi_screen_provider.dart';
import 'package:flutter_iptv/features/player/providers/player_provider.dart';
import 'package:flutter_iptv/features/player/widgets/audio_track_selector_section.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' hide PlayerState;
import 'package:shared_preferences/shared_preferences.dart';

class _AudioFakePlayer extends PlatformPlayer {
  _AudioFakePlayer() : super(configuration: const PlayerConfiguration());

  final List<String> openedUrls = <String>[];
  final List<String> selectedAudioTrackIds = <String>[];

  void emitAudioTracks(List<AudioTrack> audioTracks) {
    final full = [AudioTrack.auto(), AudioTrack.no(), ...audioTracks];
    state = state.copyWith(tracks: Tracks(audio: full));
    tracksController.add(state.tracks);
  }

  void emitError(String error) => errorController.add(error);

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    openedUrls.add((playable as Media).uri);
    state = state.copyWith(
      playing: play,
      width: 3840,
      height: 2160,
    );
    playingController.add(play);
  }

  @override
  Future<void> stop() async {
    state = state.copyWith(playing: false);
    playingController.add(false);
  }

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setRate(double rate) async {
    state = state.copyWith(rate: rate);
  }

  @override
  Future<void> setAudioTrack(AudioTrack track) async {
    selectedAudioTrackIds.add(track.id);
    state = state.copyWith(track: state.track.copyWith(audio: track));
    trackController.add(state.track);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await ServiceLocator.initPrefs();
  });

  const cctv8kBrokenTrack = AudioTrack(
    '1',
    null,
    null,
    codec: 'mp3',
    channelscount: 2,
    channels: 'stereo',
    samplerate: 22050,
    bitrate: 8000,
  );
  const cctv8kHealthyAacTrack = AudioTrack(
    '2',
    null,
    null,
    codec: 'aac',
    channelscount: 2,
    channels: 'stereo',
    samplerate: 48000,
    bitrate: 255996,
  );

  group('AudioTrackSelector', () {
    test('detects cctv8k misprobed av3a/mp3 track and prefers healthy AAC', () {
      expect(AudioTrackSelector.isSuspiciousTrack(cctv8kBrokenTrack), isTrue);
      expect(
        AudioTrackSelector.isSuspiciousTrack(cctv8kHealthyAacTrack),
        isFalse,
      );

      final preferred = AudioTrackSelector.selectPreferredTrack([
        AudioTrack.auto(),
        AudioTrack.no(),
        cctv8kBrokenTrack,
        cctv8kHealthyAacTrack,
      ]);
      expect(preferred, isNotNull);
      expect(preferred!.id, '2');
    });

    test('detects av3a/avs3 and unknown codecs as suspicious', () {
      const av3a = AudioTrack('1', null, null, codec: 'av3a', samplerate: 48000);
      const unknown = AudioTrack('2', null, null, codec: 'unknown');
      const eac3 = AudioTrack(
        '3',
        null,
        null,
        codec: 'eac3',
        channelscount: 6,
        samplerate: 48000,
        bitrate: 384000,
      );

      expect(AudioTrackSelector.isSuspiciousTrack(av3a), isTrue);
      expect(AudioTrackSelector.isSuspiciousTrack(unknown), isTrue);
      expect(AudioTrackSelector.isSuspiciousTrack(eac3), isFalse);

      final preferred = AudioTrackSelector.selectPreferredTrack([
        av3a,
        unknown,
        eac3,
      ]);
      expect(preferred?.id, '3');
    });

    test('preserves healthy default track on normal multi-language stream', () {
      const zhTrack = AudioTrack(
        '1',
        null,
        'chi',
        codec: 'aac',
        channelscount: 2,
        samplerate: 48000,
        bitrate: 128000,
      );
      const enTrack = AudioTrack(
        '2',
        null,
        'eng',
        codec: 'aac',
        channelscount: 2,
        samplerate: 48000,
        bitrate: 256000,
      );

      expect(AudioTrackSelector.isSuspiciousTrack(zhTrack), isFalse);
      expect(
        AudioTrackSelector.selectPreferredTrack([zhTrack, enTrack]),
        isNull,
      );
    });

    test('does not switch on single-track streams', () {
      expect(
        AudioTrackSelector.selectPreferredTrack([cctv8kBrokenTrack]),
        isNull,
      );
    });

    test('formats titles, languages, and technical metadata cleanly', () {
      expect(
        AudioTrackSelector.formatTrackTitle(
          cctv8kHealthyAacTrack,
          ordinal: 2,
          trackPrefix: '音轨',
        ),
        '音轨 2',
      );
      expect(
        AudioTrackSelector.formatTrackDetails(cctv8kHealthyAacTrack),
        'AAC · 2ch · 48kHz · 256kbps',
      );
      expect(
        AudioTrackSelector.formatTrackDetails(cctv8kBrokenTrack),
        'MP3 · 2ch · 22.1kHz · 8kbps',
      );

      const cantonese = AudioTrack(
        '2',
        null,
        'yue',
        codec: 'aac',
        channelscount: 2,
        samplerate: 48000,
      );
      expect(
        AudioTrackSelector.formatTrackTitle(cantonese, ordinal: 2),
        '粤语',
      );
    });
  });

  group('PlayerProvider audio track selection', () {
    test(
      'auto-switches cctv8k to healthy AAC, respects manual override, and resets aid on next channel',
      () async {
        final fake = _AudioFakePlayer();
        final provider = PlayerProvider.withPlayer(
          Player(platformPlayer: fake),
          resolveUrl: (url) async => url,
        );
        addTearDown(provider.dispose);

        await provider.playUrl('http://192.168.50.10:8889/cctv8k.m3u8');
        fake.emitAudioTracks([cctv8kBrokenTrack, cctv8kHealthyAacTrack]);
        await Future<void>.delayed(Duration.zero);

        expect(provider.audioTracks, hasLength(2));
        expect(provider.selectedAudioTrack.id, '2');
        expect(provider.isAutoSelectedHealthyAudioTrack, isTrue);
        expect(fake.selectedAudioTrackIds, ['2']);

        // User manually picks track 1 -> must not be overridden on next tracks event
        await provider.setAudioTrack(cctv8kBrokenTrack, userInitiated: true);
        expect(provider.selectedAudioTrack.id, '1');
        expect(provider.isAutoSelectedHealthyAudioTrack, isFalse);

        fake.emitAudioTracks([cctv8kBrokenTrack, cctv8kHealthyAacTrack]);
        await Future<void>.delayed(Duration.zero);
        expect(provider.selectedAudioTrack.id, '1');

        // Switching to a new channel resets mpv aid back to auto before open
        await provider.playUrl('http://192.168.50.10:8889/cctv1.m3u8');
        expect(fake.selectedAudioTrackIds.last, 'auto');
        expect(provider.selectedAudioTrack.id, 'auto');
        expect(provider.audioTracks, isEmpty);
      },
    );

    test('falls back to alternative track on audio decode error', () async {
      final fake = _AudioFakePlayer();
      final provider = PlayerProvider.withPlayer(
        Player(platformPlayer: fake),
        resolveUrl: (url) async => url,
      );
      addTearDown(provider.dispose);

      await provider.playUrl('http://192.168.50.10:8889/live.m3u8');
      const track1 = AudioTrack(
        '1',
        null,
        null,
        codec: 'mp3',
        channelscount: 2,
        samplerate: 48000,
        bitrate: 128000,
      );
      fake.emitAudioTracks([track1, cctv8kHealthyAacTrack]);
      await Future<void>.delayed(Duration.zero);
      expect(fake.selectedAudioTrackIds, isEmpty);

      fake.emitError('Error decoding audio: big_values too big');
      await Future<void>.delayed(Duration.zero);

      expect(provider.hasError, isFalse);
      expect(provider.selectedAudioTrack.id, '2');
      expect(fake.selectedAudioTrackIds, ['2']);
    });
  });

  group('MultiScreenProvider audio track auto-selection', () {
    test('auto-switches suspicious track and resets aid on channel change',
        () async {
      final fakes = <_AudioFakePlayer>[];
      final provider = MultiScreenProvider.withPlayers(
        resolveUrl: (url) async => url,
        createPlayer: (_) {
          final fake = _AudioFakePlayer();
          fakes.add(fake);
          return Player(platformPlayer: fake);
        },
      );
      addTearDown(provider.dispose);

      final cctv8k = Channel(
        playlistId: 1,
        name: 'CCTV8K',
        url: 'http://192.168.50.10:8889/cctv8k.m3u8',
      );
      await provider.playChannelOnScreen(0, cctv8k, skipHistory: true);
      fakes.first.emitAudioTracks([cctv8kBrokenTrack, cctv8kHealthyAacTrack]);
      await Future<void>.delayed(Duration.zero);

      expect(provider.getScreen(0).audioTracks, hasLength(2));
      expect(provider.getScreen(0).selectedAudioTrack.id, '2');
      expect(fakes.first.selectedAudioTrackIds, ['2']);

      final cctv1 = Channel(
        playlistId: 1,
        name: 'CCTV1',
        url: 'http://192.168.50.10:8889/cctv1.m3u8',
      );
      await provider.playChannelOnScreen(0, cctv1, skipHistory: true);
      expect(fakes.first.selectedAudioTrackIds.last, 'auto');
      expect(provider.getScreen(0).selectedAudioTrack.id, 'auto');
    });
  });

  group('AudioTrackSelectorSection widget', () {
    testWidgets('renders auto + tracks + abnormal/auto-selected badges and handles selection',
        (tester) async {
      AudioTrack? tapped;
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: const [
            AppStrings.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: const [Locale('zh'), Locale('en')],
          home: Scaffold(
            body: AudioTrackSelectorSection(
              audioTracks: const [cctv8kBrokenTrack, cctv8kHealthyAacTrack],
              selectedTrack: cctv8kHealthyAacTrack,
              activeTrack: cctv8kHealthyAacTrack,
              isAutoSelectedHealthy: true,
              onSelectTrack: (track) => tapped = track,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('音轨选择'), findsOneWidget);
      expect(find.text('已自动优选'), findsOneWidget);
      expect(find.text('自动'), findsOneWidget);
      expect(find.text('音轨 1'), findsOneWidget);
      expect(find.text('异常'), findsOneWidget);
      expect(find.text('音轨 2'), findsOneWidget);
      expect(find.text('AAC · 2ch · 48kHz · 256kbps'), findsOneWidget);

      await tester.tap(find.text('自动'));
      await tester.pump();
      expect(tapped?.id, 'auto');

      await tester.tap(find.text('音轨 1'));
      await tester.pump();
      expect(tapped?.id, '1');
    });
  });
}
