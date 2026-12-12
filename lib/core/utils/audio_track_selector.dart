import 'package:media_kit/media_kit.dart';

/// Utilities for filtering, scoring, auto-selecting, and formatting
/// [AudioTrack]s exposed by `media_kit`.
///
/// Primary purpose:
/// 1. Filter out sentinel tracks (`auto`, `no`) for UI display.
/// 2. Detect broken or misprobed broadcast audio tracks (for example,
///    China Audio Vivid `av3a` / `avs3` tracks misprobed by FFmpeg as
///    low-rate `mp3` at 22050 Hz / 8 kbps) and automatically prefer a
///    healthy track (such as `aac` 48 kHz) when available.
/// 3. Format clean, human-readable track titles and technical metadata.
class AudioTrackSelector {
  const AudioTrackSelector._();

  static const Map<String, String> _languageNames = {
    'zh': '中文',
    'zho': '中文',
    'chi': '中文',
    'cmn': '国语',
    'yue': '粤语',
    'en': 'English',
    'eng': 'English',
    'ja': '日本語',
    'jpn': '日本語',
    'ko': '한국어',
    'kor': '한국어',
    'fr': 'Français',
    'fra': 'Français',
    'fre': 'Français',
    'de': 'Deutsch',
    'deu': 'Deutsch',
    'ger': 'Deutsch',
    'es': 'Español',
    'spa': 'Español',
    'ru': 'Русский',
    'rus': 'Русский',
  };

  /// Returns `true` for actual stream audio tracks (excluding `auto` and `no`).
  static bool isRealTrack(AudioTrack track) {
    final id = track.id.trim();
    return id.isNotEmpty && id != 'auto' && id != 'no';
  }

  /// Extracts real audio tracks in stream order, deduplicated by track id.
  static List<AudioTrack> realTracks(Iterable<AudioTrack> tracks) {
    final seen = <String>{};
    final result = <AudioTrack>[];
    for (final track in tracks) {
      if (!isRealTrack(track)) continue;
      if (seen.add(track.id)) {
        result.add(track);
      }
    }
    return result;
  }

  /// Returns the track that libmpv selects by default under `aid=auto`.
  static AudioTrack? defaultActiveTrack(List<AudioTrack> realAudioTracks) {
    if (realAudioTracks.isEmpty) return null;
    for (final track in realAudioTracks) {
      if (track.isDefault == true) return track;
    }
    return realAudioTracks.first;
  }

  /// Returns `true` if [track] looks unsupported or misprobed.
  ///
  /// Examples:
  /// - Empty / `unknown` / `none` codec
  /// - `av3a` / `avs3` Audio Vivid streams without native decoder support
  /// - `mp3`/`mp2`/`mp1` misprobed from `av3a` payload bytes with abnormally
  ///   low sample rate (`<= 24000 Hz`), abnormally low bitrate (`<= 48000 bps`),
  ///   or missing both sample rate and bitrate.
  static bool isSuspiciousTrack(AudioTrack track) {
    final codec = (track.codec ?? '').trim().toLowerCase();
    final decoder = (track.decoder ?? '').trim().toLowerCase();
    final sampleRate = track.samplerate;
    final bitrate = track.bitrate;

    if (codec.isEmpty || codec == 'unknown' || codec == 'none') {
      return true;
    }

    if (codec.contains('av3a') ||
        codec.contains('avs3') ||
        decoder.contains('av3a') ||
        decoder.contains('avs3')) {
      return true;
    }

    final isMpegAudio = codec == 'mp3' ||
        codec == 'mp2' ||
        codec == 'mp1' ||
        codec == 'mpeg' ||
        codec.contains('mp3') ||
        codec.contains('mpeg');

    if (isMpegAudio) {
      if (sampleRate != null && sampleRate > 0 && sampleRate <= 24000) {
        return true;
      }
      if (bitrate != null && bitrate > 0 && bitrate <= 48000) {
        return true;
      }
      if ((sampleRate == null || sampleRate <= 0) &&
          (bitrate == null || bitrate <= 0)) {
        return true;
      }
    }

    return false;
  }

  /// Scores a track for automatic fallback preference.
  /// Higher score means healthier / higher-confidence broadcast audio.
  static int qualityScore(AudioTrack track) {
    if (isSuspiciousTrack(track)) return -1000;

    final codec = (track.codec ?? '').trim().toLowerCase();
    var score = 0;

    if (codec.contains('aac') ||
        codec.contains('mp4a') ||
        codec.contains('eac3') ||
        codec.contains('ec-3') ||
        codec.contains('ac3') ||
        codec.contains('ac-3') ||
        codec.contains('opus') ||
        codec.contains('flac') ||
        codec.contains('dts') ||
        codec.contains('truehd') ||
        codec.contains('alac') ||
        codec.contains('pcm')) {
      score += 220;
    } else if (codec == 'mp2' || codec == 'mp3') {
      score += 120;
    } else {
      score += 100;
    }

    final sampleRate = track.samplerate ?? 0;
    if (sampleRate >= 44100) {
      score += 50;
    } else if (sampleRate >= 32000) {
      score += 30;
    } else if (sampleRate > 0) {
      score += 10;
    }

    final bitrate = track.bitrate ?? 0;
    if (bitrate >= 128000) {
      score += 40;
    } else if (bitrate >= 64000) {
      score += 20;
    }

    final channels = track.channelscount ?? track.audiochannels ?? 0;
    if (channels >= 2) {
      score += 20;
    } else if (channels == 1) {
      score += 5;
    }

    if (track.isDefault == true) {
      score += 10;
    }

    return score;
  }

  /// Selects a healthy replacement audio track ONLY when the currently active
  /// (or default) track is suspicious and a healthy alternative exists.
  ///
  /// Returns `null` for single-track streams or when the active track is
  /// already healthy, preserving normal multi-language defaults.
  static AudioTrack? selectPreferredTrack(
    Iterable<AudioTrack> tracks, {
    AudioTrack? currentTrack,
    String? activeTrackId,
  }) {
    final real = realTracks(tracks);
    if (real.length < 2) return null;

    AudioTrack? active;
    if (activeTrackId != null && activeTrackId.isNotEmpty) {
      for (final track in real) {
        if (track.id == activeTrackId) {
          active = track;
          break;
        }
      }
    }
    if (active == null && currentTrack != null && isRealTrack(currentTrack)) {
      for (final track in real) {
        if (track.id == currentTrack.id) {
          active = track;
          break;
        }
      }
    }
    active ??= defaultActiveTrack(real);
    if (active == null || !isSuspiciousTrack(active)) {
      return null;
    }

    return _bestAlternative(real, excludeId: active.id);
  }

  /// Selects the best alternative healthy track after an audio decode error.
  static AudioTrack? selectFallbackAfterDecodeError(
    Iterable<AudioTrack> tracks, {
    String? failedTrackId,
  }) {
    final real = realTracks(tracks);
    if (real.length < 2) return null;
    final excludeId = (failedTrackId != null && failedTrackId.isNotEmpty)
        ? failedTrackId
        : defaultActiveTrack(real)?.id;
    return _bestAlternative(real, excludeId: excludeId);
  }

  static AudioTrack? _bestAlternative(
    List<AudioTrack> real, {
    String? excludeId,
  }) {
    AudioTrack? best;
    var bestScore = 0;
    for (final candidate in real) {
      if (excludeId != null && candidate.id == excludeId) continue;
      final score = qualityScore(candidate);
      if (score > bestScore) {
        bestScore = score;
        best = candidate;
      }
    }
    return best;
  }

  /// Returns `true` when a player error message indicates an audio decoding error.
  static bool isAudioDecodeError(String error) {
    final lower = error.toLowerCase();
    return lower.contains('error decoding audio') ||
        lower.contains('audio decoder') ||
        lower.contains('audio decoding') ||
        lower.contains('big_values too big') ||
        lower.contains('error while decoding mpeg audio');
  }

  /// Formats a concise uppercase codec display string (e.g. `AAC`, `EAC3`, `MP3`).
  static String formatCodec(AudioTrack track) {
    final raw = (track.codec ?? '').trim();
    if (raw.isEmpty) return '';
    final lower = raw.toLowerCase();
    if (lower.contains('aac') || lower.contains('mp4a')) return 'AAC';
    if (lower.contains('eac3') || lower.contains('ec-3')) return 'EAC3';
    if (lower.contains('ac3') || lower.contains('ac-3')) return 'AC3';
    if (lower.contains('opus')) return 'Opus';
    if (lower.contains('flac')) return 'FLAC';
    if (lower.contains('dts')) return 'DTS';
    if (lower.contains('truehd')) return 'TrueHD';
    if (lower.contains('av3a') || lower.contains('avs3')) return 'AV3A';
    if (lower == 'mp2' || lower.contains('mp2')) return 'MP2';
    if (lower == 'mp3' || lower.contains('mp3')) return 'MP3';
    if (lower.startsWith('pcm')) return 'PCM';
    final upper = raw.toUpperCase();
    return upper.length > 10 ? upper.substring(0, 10) : upper;
  }

  /// Formats the primary title for an audio track (title, language, or numbered label).
  static String formatTrackTitle(
    AudioTrack track, {
    required int ordinal,
    String trackPrefix = '音轨',
  }) {
    final title = (track.title ?? '').trim();
    if (title.isNotEmpty) return title;

    final lang = (track.language ?? '').trim().toLowerCase();
    if (lang.isNotEmpty && lang != 'und' && lang != 'unknown') {
      final mapped = _languageNames[lang];
      if (mapped != null) return mapped;
      final base = lang.split(RegExp(r'[-_]')).first;
      return _languageNames[base] ?? lang.toUpperCase();
    }

    return '$trackPrefix $ordinal';
  }

  /// Formats technical metadata for an audio track, e.g. `AAC · 2ch · 48kHz · 256kbps`.
  static String formatTrackDetails(AudioTrack track) {
    final parts = <String>[];
    final codec = formatCodec(track);
    if (codec.isNotEmpty) {
      parts.add(codec);
    }

    final channelCount = track.channelscount ?? track.audiochannels;
    if (channelCount != null && channelCount > 0) {
      parts.add('${channelCount}ch');
    } else {
      final channels = (track.channels ?? '').trim();
      if (channels.isNotEmpty) {
        parts.add(channels);
      }
    }

    final sampleRate = track.samplerate;
    if (sampleRate != null && sampleRate > 0) {
      final khz = sampleRate / 1000.0;
      final formatted =
          sampleRate % 1000 == 0 ? khz.toStringAsFixed(0) : khz.toStringAsFixed(1);
      parts.add('${formatted}kHz');
    }

    final bitrate = track.bitrate;
    if (bitrate != null && bitrate > 0) {
      final kbps = (bitrate / 1000.0).round();
      if (kbps > 0) {
        parts.add('${kbps}kbps');
      }
    }

    return parts.join(' · ');
  }

  /// Formats a single-line summary combining title and technical details.
  static String formatTrackSummary(
    AudioTrack track, {
    required int ordinal,
    String trackPrefix = '音轨',
  }) {
    final title = formatTrackTitle(
      track,
      ordinal: ordinal,
      trackPrefix: trackPrefix,
    );
    final details = formatTrackDetails(track);
    if (details.isEmpty) return title;
    return '$title · $details';
  }

  /// Returns `true` if two lists of real [AudioTrack]s differ in identity or metadata.
  static bool trackListsDiffer(List<AudioTrack> a, List<AudioTrack> b) {
    if (a.length != b.length) return true;
    for (var i = 0; i < a.length; i++) {
      final left = a[i];
      final right = b[i];
      if (left.id != right.id ||
          left.title != right.title ||
          left.language != right.language ||
          left.codec != right.codec ||
          left.decoder != right.decoder ||
          left.channelscount != right.channelscount ||
          left.channels != right.channels ||
          left.samplerate != right.samplerate ||
          left.bitrate != right.bitrate ||
          left.isDefault != right.isDefault) {
        return true;
      }
    }
    return false;
  }
}
