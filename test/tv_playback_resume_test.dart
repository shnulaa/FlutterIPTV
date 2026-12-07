import 'package:flutter/services.dart';
import 'package:flutter_iptv/core/models/channel.dart';
import 'package:flutter_iptv/core/models/tv_playback_resume.dart';
import 'package:flutter_iptv/core/platform/native_player_channel.dart';
import 'package:flutter_iptv/core/services/service_locator.dart';
import 'package:flutter_iptv/features/channels/providers/channel_provider.dart';
import 'package:flutter_iptv/features/favorites/providers/favorites_provider.dart';
import 'package:flutter_iptv/features/settings/providers/settings_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('native resume ignores an older session and standalone catchup',
      () async {
    SharedPreferences.setMockInitialValues({});
    await ServiceLocator.initPrefs();
    final settings = SettingsProvider();
    final channelProvider = ChannelProvider();
    final favorites = FavoritesProvider();
    NativePlayerChannel.setProviders(favorites, channelProvider, settings);

    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const bridge = MethodChannel('com.flutteriptv/native_player');
    final sessionIds = <int>[];
    messenger.setMockMethodCallHandler(bridge, (call) async {
      sessionIds.add(call.arguments['sessionId'] as int);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(bridge, null));

    final first = channel(id: 1);
    final second = channel(id: 2, name: 'Radio');
    for (final item in [first, second]) {
      expect(
        await NativePlayerChannel.launchPlayer(
          url: item.url,
          resumeChannels: [item],
        ),
        isTrue,
      );
    }

    Future<void> confirmPlayback(int sessionId) =>
        messenger.handlePlatformMessage(
          bridge.name,
          bridge.codec.encodeMethodCall(MethodCall('savePlaybackResume', {
            'sessionId': sessionId,
            'channelIndex': 0,
          })),
          (_) {},
        );

    await confirmPlayback(sessionIds.last);
    await confirmPlayback(sessionIds.first);
    expect(
      await NativePlayerChannel.launchPlayer(
        url: 'https://example.com/archive.m3u8',
        resumeChannels: [first],
        isCatchup: true,
      ),
      isTrue,
    );
    await confirmPlayback(sessionIds.last);
    final reopenedSettings = SettingsProvider();
    expect(reopenedSettings.tvPlaybackResume?.channels.single?.id, second.id);
  });

  test('recovers the saved TV channel after its ID and source URL change', () {
    final oldChannel = channel(id: 55);
    final saved = TvPlaybackResume.decode(
      TvPlaybackResume.single(oldChannel).encode(),
    )!;
    final refreshedChannel = channel(id: 106, url: 'https://example.com/new');
    final channels = [
      channel(id: 55, playlistId: 2),
      for (var index = 0; index < 55; index++)
        channel(
            id: 200 + index,
            name: 'Other $index',
            url: 'https://example.com/$index'),
      refreshedChannel,
    ];

    expect(saved.isMultiScreen, isFalse);
    expect(saved.channels.single!.resolve(channels), same(refreshedChannel));
  });

  test('native shortcut resolves the active channel and source only', () async {
    await ServiceLocator.initPrefs();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const bridge = MethodChannel('com.flutteriptv/native_player');
    final sessions = <int>[];
    messenger.setMockMethodCallHandler(bridge, (call) async {
      sessions.add(call.arguments['sessionId'] as int);
      expect(call.arguments['showProgrammeTimeline'], isTrue);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(bridge, null));
    final liveChannel =
        channel(id: 2).addSource('https://example.com/backup.m3u8');
    final selected = <Channel?>[];
    for (var index = 0; index < 2; index++) {
      await NativePlayerChannel.launchPlayer(
        url: liveChannel.url,
        resumeChannels: [channel(id: 1), liveChannel],
        onClosed: selected.add,
      );
    }

    Future<void> openTimeline(int sessionId) => messenger.handlePlatformMessage(
          bridge.name,
          bridge.codec.encodeMethodCall(MethodCall('onPlayerClosed', {
            'sessionId': sessionId,
            'programmeChannelIndex': 1,
            'programmeSourceIndex': 1,
          })),
          (_) {},
        );
    await openTimeline(sessions.first);
    expect(selected, isEmpty);
    await openTimeline(sessions.last);
    expect(selected.single?.id, liveChannel.id);
    expect(selected.single?.currentUrl, liveChannel.sources[1]);
  });

  test('preserves screen positions, empty slots, active screen and sources',
      () {
    final saved = TvPlaybackResume.decode(
      TvPlaybackResume.multi(
        [channel(id: 1), null, channel(id: 2, name: 'Radio'), null],
        [0, 0, 2, 0],
        2,
      ).encode(),
    )!;

    expect(saved.isMultiScreen, isTrue);
    expect(saved.channels.map((c) => c?.id), [1, null, 2, null]);
    expect(saved.sourceIndexes, [0, 0, 2, 0]);
    expect(saved.activeIndex, 2);
  });

  test(
      'does not resolve a deleted channel to another playlist or an ambiguous match',
      () {
    final saved = TvResumeChannel.fromChannel(channel(id: 1));
    expect(saved.resolve([channel(id: 1, playlistId: 2)]), isNull);
    expect(saved.resolve([channel(id: 2), channel(id: 3)]), isNull);
  });

  test('ignores malformed persisted values', () {
    expect(TvPlaybackResume.decode('invalid'), isNull);
    expect(
      TvPlaybackResume.decode(
        '{"multi":true,"channels":[null],"sourceIndexes":["invalid"],"activeIndex":0}',
      ),
      isNull,
    );
  });
}

Channel channel({
  required int id,
  int playlistId = 1,
  String name = 'News',
  String url = 'https://example.com/live',
}) =>
    Channel(
      id: id,
      playlistId: playlistId,
      name: name,
      url: url,
      groupName: 'Local',
    );
