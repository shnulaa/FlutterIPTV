import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import '../../../core/i18n/app_strings.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/audio_track_selector.dart';

/// Reusable audio track selector UI used in player settings sheets
/// (Windows / Desktop / Mobile single-screen & multi-screen).
class AudioTrackSelectorSection extends StatelessWidget {
  final List<AudioTrack> audioTracks;
  final AudioTrack selectedTrack;
  final AudioTrack? activeTrack;
  final bool isAutoSelectedHealthy;
  final ValueChanged<AudioTrack> onSelectTrack;

  const AudioTrackSelectorSection({
    super.key,
    required this.audioTracks,
    required this.selectedTrack,
    this.activeTrack,
    this.isAutoSelectedHealthy = false,
    required this.onSelectTrack,
  });

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final strings = AppStrings.of(context);
    final trackPrefix = strings?.audioTrackItem ?? '音轨';

    final isAutoSelected = selectedTrack.id == 'auto';
    String? autoSubtitle;
    if (isAutoSelected && activeTrack != null) {
      final activeIndex =
          audioTracks.indexWhere((track) => track.id == activeTrack!.id);
      if (activeIndex >= 0) {
        final summary = AudioTrackSelector.formatTrackSummary(
          activeTrack!,
          ordinal: activeIndex + 1,
          trackPrefix: trackPrefix,
        );
        autoSubtitle = (strings?.audioTrackCurrent ?? '当前: {track}')
            .replaceFirst('{track}', summary);
      }
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              Icons.audiotrack_rounded,
              size: 16,
              color: colors.onSurfaceVariant,
            ),
            const SizedBox(width: 6),
            Text(
              strings?.audioTrack ?? '音轨选择',
              style: TextStyle(
                color: colors.onSurfaceVariant,
                fontSize: 14,
                fontWeight: FontWeight.w500,
              ),
            ),
            if (isAutoSelectedHealthy) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: colors.primaryContainer,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  strings?.audioTrackAutoSelected ?? '已自动优选',
                  style: TextStyle(
                    color: colors.onPrimaryContainer,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 10),
        if (audioTracks.isEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: AppTheme.getCardColor(context),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: colors.outlineVariant.withValues(alpha: 0.4),
              ),
            ),
            child: Text(
              strings?.noAudioTracks ?? '暂无可选音轨',
              style: TextStyle(
                color: colors.onSurfaceVariant,
                fontSize: 13,
              ),
            ),
          )
        else ...[
          _buildTrackTile(
            context: context,
            title: strings?.audioTrackAuto ?? '自动',
            subtitle: autoSubtitle,
            isSelected: isAutoSelected,
            isSuspicious: false,
            onTap: () => onSelectTrack(AudioTrack.auto()),
          ),
          for (var i = 0; i < audioTracks.length; i++) ...[
            const SizedBox(height: 8),
            _buildTrackTile(
              context: context,
              title: AudioTrackSelector.formatTrackTitle(
                audioTracks[i],
                ordinal: i + 1,
                trackPrefix: trackPrefix,
              ),
              subtitle: AudioTrackSelector.formatTrackDetails(audioTracks[i]),
              isSelected:
                  !isAutoSelected && selectedTrack.id == audioTracks[i].id,
              isSuspicious:
                  AudioTrackSelector.isSuspiciousTrack(audioTracks[i]),
              onTap: () => onSelectTrack(audioTracks[i]),
            ),
          ],
        ],
      ],
    );
  }

  Widget _buildTrackTile({
    required BuildContext context,
    required String title,
    String? subtitle,
    required bool isSelected,
    required bool isSuspicious,
    required VoidCallback onTap,
  }) {
    final colors = Theme.of(context).colorScheme;
    final strings = AppStrings.of(context);
    final hasSubtitle = subtitle != null && subtitle.isNotEmpty;

    return Material(
      color: isSelected
          ? colors.primaryContainer.withValues(alpha: 0.5)
          : AppTheme.getCardColor(context),
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: isSelected
                  ? colors.primary
                  : colors.outlineVariant.withValues(alpha: 0.35),
              width: isSelected ? 1.5 : 1,
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: isSelected
                                  ? colors.onPrimaryContainer
                                  : colors.onSurface,
                              fontSize: 14,
                              fontWeight:
                                  isSelected ? FontWeight.w600 : FontWeight.w500,
                            ),
                          ),
                        ),
                        if (isSuspicious) ...[
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1.5,
                            ),
                            decoration: BoxDecoration(
                              color: colors.errorContainer,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              strings?.audioTrackAbnormal ?? '异常',
                              style: TextStyle(
                                color: colors.onErrorContainer,
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    if (hasSubtitle) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: isSelected
                              ? colors.onPrimaryContainer.withValues(alpha: 0.8)
                              : colors.onSurfaceVariant,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (isSelected) ...[
                const SizedBox(width: 10),
                Icon(
                  Icons.check_circle_rounded,
                  size: 18,
                  color: colors.primary,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
