import 'package:flutter_iptv/core/models/channel.dart';
import 'package:flutter_iptv/core/utils/stream_seekability_detector.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('StreamSeekabilityDetector & Channel.type classification', () {
    test('classifies RTSP cameras, HTTP-FLV, HTTP-TS, and multicast proxies as live',
        () {
      final rtspCamera = Channel(
        playlistId: 1,
        name: '水星摄像头',
        groupName: '监控',
        url: 'rtsp://admin:%28User1234%29@192.168.50.224:554/stream1',
      );
      expect(rtspCamera.type, ChannelType.live);
      expect(rtspCamera.isSeekable, isFalse);

      final httpFlv = Channel(
        playlistId: 1,
        name: '测试直播',
        groupName: '电影',
        url: 'http://live.example.com/ch1.flv',
      );
      expect(httpFlv.type, ChannelType.live);

      final rtpProxy = Channel(
        playlistId: 1,
        name: 'CCTV1',
        groupName: 'Uncategorized',
        url: 'http://192.168.1.1:4022/rtp/239.0.0.1:5000',
      );
      expect(rtpProxy.type, ChannelType.live);
    });

    test('does not misclassify live HLS channels in movie/music groups as VOD', () {
      final liveMovieChannel = Channel(
        playlistId: 1,
        name: 'CHC动作电影',
        groupName: '电影',
        url: 'http://192.168.50.10:8889/cctv6.m3u8',
      );
      expect(liveMovieChannel.type, ChannelType.live);
      expect(liveMovieChannel.isSeekable, isFalse);
    });

    test('classifies VOD files with query tokens and catchup URLs accurately', () {
      final mp4WithToken = Channel(
        playlistId: 1,
        name: 'Demo Movie',
        groupName: '频道',
        url: 'https://cdn.example.com/movies/sample.mp4?token=abc123',
      );
      expect(mp4WithToken.type, ChannelType.vod);
      expect(mp4WithToken.isSeekable, isTrue);

      final catchupUrl = Channel(
        playlistId: 1,
        name: 'CCTV-1',
        groupName: '央视',
        url: 'http://192.168.50.10:8889/cctv1.m3u8?playseek=20261212180000-20261212183000',
      );
      expect(catchupUrl.type, ChannelType.replay);
      expect(catchupUrl.isSeekable, isTrue);
    });
  });

  group('StreamSeekabilityTracker runtime detection', () {
    test('rejects live HLS rolling window when duration keeps growing', () {
      final tracker = StreamSeekabilityTracker();
      tracker.reset(
        url: 'http://192.168.50.10:8889/cctv1.m3u8?playseek=20261212180000-20261212183000',
        isCatchup: true,
      );
      // Initial 16s segment window
      tracker.onDurationChanged(const Duration(seconds: 16));
      // Next live segment arrives -> window grows to 20s
      tracker.onDurationChanged(const Duration(seconds: 20));
      expect(tracker.isDynamicLiveWindow, isTrue);
      expect(tracker.isSeekable, isFalse);
      expect(tracker.shouldShowProgressBar('auto'), isFalse);
    });

    test('rejects streams when libmpv reports seekable=no or partially-seekable=yes',
        () {
      final tracker = StreamSeekabilityTracker();
      tracker.reset(
        url: 'https://example.com/movie.m3u8',
        channel: Channel(
          playlistId: 1,
          name: 'VOD',
          groupName: '点播',
          url: 'https://example.com/movie.m3u8',
        ),
      );
      tracker.onDurationChanged(const Duration(minutes: 45));
      expect(tracker.isSeekable, isTrue);

      // libmpv reports partially-seekable (cache-only live stream)
      tracker.onMpvSeekableChanged(true);
      tracker.onMpvPartiallySeekableChanged(true);
      expect(tracker.isSeekable, isFalse);

      // True non-cache VOD confirmed
      tracker.onMpvPartiallySeekableChanged(false);
      expect(tracker.isSeekable, isTrue);

      // Non-seekable stream
      tracker.onMpvSeekableChanged(false);
      expect(tracker.isSeekable, isFalse);
    });

    test('promotes genuine finite VOD HLS in live/TV groups once libmpv confirms seekable',
        () {
      final tracker = StreamSeekabilityTracker();
      tracker.reset(
        channel: Channel(
          playlistId: 1,
          name: 'Feature Film',
          groupName: '电影',
          url: 'https://cdn.example.com/vod/film.m3u8',
        ),
      );
      // Static classification is live until runtime confirms
      tracker.onDurationChanged(const Duration(minutes: 95));
      expect(tracker.isSeekable, isFalse);

      // libmpv confirms genuine non-cache seekable finite VOD
      tracker.onMpvSeekableChanged(true);
      tracker.onMpvPartiallySeekableChanged(false);
      expect(tracker.isSeekable, isTrue);
      expect(tracker.shouldShowProgressBar('auto'), isTrue);
    });

    test('hides progress bar on RTSP camera even if a non-zero duration is reported',
        () {
      final tracker = StreamSeekabilityTracker();
      tracker.reset(
        channel: Channel(
          playlistId: 1,
          name: '水星摄像头',
          groupName: '监控',
          url: 'rtsp://admin:%28User1234%29@192.168.50.224:554/stream1',
        ),
      );
      tracker.onDurationChanged(const Duration(seconds: 15));
      expect(tracker.isSeekable, isFalse);
      expect(tracker.shouldShowProgressBar('auto'), isFalse);
    });

    test('respects progressBarMode auto / always / never and direct short VOD clips',
        () {
      final tracker = StreamSeekabilityTracker();
      tracker.reset(url: 'https://cdn.example.com/clip.mp4?auth=1');
      tracker.onDurationChanged(const Duration(seconds: 30));

      expect(tracker.isSeekable, isTrue);
      expect(tracker.shouldShowProgressBar('auto'), isTrue);
      expect(tracker.shouldShowProgressBar('always'), isTrue);
      expect(tracker.shouldShowProgressBar('never'), isFalse);

      // Unknown stream with short 20s live buffer stays hidden in auto, shown in always
      tracker.reset(url: 'http://192.168.50.10:8889/unknown_stream');
      tracker.onDurationChanged(const Duration(seconds: 20));
      expect(tracker.shouldShowProgressBar('auto'), isFalse);
      expect(tracker.shouldShowProgressBar('always'), isTrue);
      expect(tracker.shouldShowProgressBar('never'), isFalse);
    });
  });
}
