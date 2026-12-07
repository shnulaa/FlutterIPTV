import 'dart:convert';

import 'channel.dart';

/// Identifies a channel even after a playlist refresh replaces its database ID.
class TvResumeChannel {
  TvResumeChannel.fromChannel(Channel channel)
      : id = channel.id,
        playlistId = channel.playlistId,
        name = channel.name,
        group = channel.groupName,
        epgId = channel.epgId,
        url = channel.url;

  TvResumeChannel._fromJson(Map<String, dynamic> json)
      : id = json['id'] as int?,
        playlistId = json['playlistId'] as int,
        name = json['name'] as String,
        group = json['group'] as String?,
        epgId = json['epgId'] as String?,
        url = json['url'] as String;

  final int? id;
  final int playlistId;
  final String name;
  final String? group;
  final String? epgId;
  final String url;

  Map<String, dynamic> toJson() => {
        'id': id,
        'playlistId': playlistId,
        'name': name,
        'group': group,
        'epgId': epgId,
        'url': url,
      };

  Channel? resolve(List<Channel> channels) {
    final candidates = channels.where((c) => c.playlistId == playlistId);
    final byId =
        id == null ? null : _unique(candidates.where((c) => c.id == id));
    if (byId != null) return byId;

    final byNameAndGroup = candidates
        .where((c) => c.name == name && (c.groupName ?? '') == (group ?? ''));
    return _unique(byNameAndGroup.where((c) => c.url == url)) ??
        _unique(byNameAndGroup) ??
        (epgId == null || epgId!.isEmpty
            ? null
            : _unique(candidates.where((c) => c.epgId == epgId))) ??
        (url.isEmpty ? null : _unique(candidates.where((c) => c.url == url)));
  }

  Channel? _unique(Iterable<Channel> matches) {
    final iterator = matches.iterator;
    if (!iterator.moveNext()) return null;
    final channel = iterator.current;
    return iterator.moveNext() ? null : channel;
  }
}

/// The last confirmed TV playback state, written as one preferences value.
class TvPlaybackResume {
  TvPlaybackResume.single(Channel channel)
      : isMultiScreen = false,
        channels = [TvResumeChannel.fromChannel(channel)],
        sourceIndexes = const [],
        activeIndex = 0;

  TvPlaybackResume.multi(
    List<Channel?> channels,
    this.sourceIndexes,
    this.activeIndex,
  )   : isMultiScreen = true,
        channels = channels
            .map((channel) =>
                channel == null ? null : TvResumeChannel.fromChannel(channel))
            .toList();

  TvPlaybackResume._fromJson(Map<String, dynamic> json)
      : isMultiScreen = json['multi'] as bool,
        channels = (json['channels'] as List)
            .map((channel) => channel == null
                ? null
                : TvResumeChannel._fromJson(channel as Map<String, dynamic>))
            .toList(),
        sourceIndexes = (json['sourceIndexes'] as List)
            .map((source) => source as int)
            .toList(),
        activeIndex = json['activeIndex'] as int;

  final bool isMultiScreen;
  final List<TvResumeChannel?> channels;
  final List<int> sourceIndexes;
  final int activeIndex;

  String encode() => jsonEncode({
        'multi': isMultiScreen,
        'channels': channels.map((channel) => channel?.toJson()).toList(),
        'sourceIndexes': sourceIndexes,
        'activeIndex': activeIndex,
      });

  static TvPlaybackResume? decode(String? encoded) {
    if (encoded == null) return null;
    try {
      return TvPlaybackResume._fromJson(
          jsonDecode(encoded) as Map<String, dynamic>);
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }
}
