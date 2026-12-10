import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../../core/i18n/app_strings.dart';
import '../../../core/models/channel.dart';
import '../../../core/navigation/app_router.dart';
import '../../../core/services/catchup_service.dart';
import '../../../core/services/epg_service.dart';
import '../../settings/providers/settings_provider.dart';
import '../providers/epg_provider.dart';

class EpgScreen extends StatefulWidget {
  const EpgScreen({super.key, this.channel, this.fromPlayer = false});

  final Channel? channel;
  final bool fromPlayer;

  @override
  State<EpgScreen> createState() => _EpgScreenState();
}

class _EpgScreenState extends State<EpgScreen> {
  final _scroll = ScrollController();
  final _nowMarker = GlobalKey();
  late DateTime _day = DateUtils.dateOnly(DateTime.now());
  bool _jumpToNow = true;
  Timer? _clock;
  CatchupService? _lookup;

  @override
  void initState() {
    super.initState();
    _clock =
        Timer.periodic(const Duration(seconds: 30), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _clock?.cancel();
    _lookup?.close();
    _scroll.dispose();
    super.dispose();
  }

  void _selectDay(DateTime day, {bool jumpToNow = false}) {
    _lookup?.close();
    setState(() {
      _lookup = null;
      _day = day;
      _jumpToNow = jumpToNow;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  Future<void> _play(Channel channel, {Uri? archive, String? programme}) async {
    if (ModalRoute.of(context)?.isCurrent != true) return;
    if (widget.fromPlayer && archive == null) {
      Navigator.of(context).pop(true);
      return;
    }
    await Navigator.of(context).pushNamed(AppRouter.player, arguments: {
      'channelUrl': archive?.toString() ?? channel.url,
      'channelId': archive == null ? channel.id : null,
      'channelName': programme ?? channel.name,
      'channelLogo': channel.logoUrl,
      'isMultiScreen': false,
      'isCatchup': archive != null,
      'initialSourceIndex': archive == null ? channel.currentSourceIndex : 0,
    });
  }

  Future<void> _playArchive(Channel channel, EpgProgram programme) async {
    if (_lookup != null) return;
    final service = CatchupService();
    setState(() => _lookup = service);
    final userAgent = context.read<SettingsProvider>().userAgent;
    Uri? archive;
    var sameLookup = false;
    try {
      archive = await service.findArchive(
        CatchupService.urlsFor(
            channel, programme.start, programme.end, DateTime.now()),
        programme.start,
        userAgent: userAgent,
      );
    } finally {
      service.close();
      sameLookup = mounted && identical(_lookup, service);
      if (sameLookup) setState(() => _lookup = null);
    }
    if (!sameLookup || !mounted || ModalRoute.of(context)?.isCurrent != true)
      return;
    if (archive == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(AppStrings.of(context)!.timelineNoArchive),
      ));
      return;
    }
    await _play(channel, archive: archive, programme: programme.title);
  }

  void _programmeDetails(EpgProgram programme, String time) {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(programme.title),
        content: SingleChildScrollView(
          child: Text([
            time,
            if (programme.description?.isNotEmpty == true)
              programme.description!
          ].join('\n\n')),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context),
            child: Text(MaterialLocalizations.of(context).closeButtonLabel),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context)!;
    final channel = widget.channel;
    final epg = context.watch<EpgProvider>();
    final material = MaterialLocalizations.of(context);
    final colors = Theme.of(context).colorScheme;
    final now = DateTime.now();
    final today = DateUtils.dateOnly(now);
    final firstDay = DateUtils.dateOnly(now.subtract(EpgService.historyWindow));
    final lastDay = DateUtils.dateOnly(now.add(EpgService.futureWindow));
    final date = _day.isBefore(firstDay) ? firstDay : _day;
    final programmes = channel == null
        ? const <EpgProgram>[]
        : epg.getProgramsInRange(channel.epgId, channel.name, date,
            DateUtils.addDaysToDate(date, 1));
    final onToday = DateUtils.isSameDay(date, today);
    final nowIndex = onToday
        ? programmes.indexWhere((programme) => programme.end.isAfter(now))
        : -1;
    if (_jumpToNow && nowIndex >= 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final marker = _nowMarker.currentContext;
        if (!mounted || !_jumpToNow || marker == null) return;
        _jumpToNow = false;
        Scrollable.ensureVisible(marker, alignment: 0.18);
      });
    }

    return Shortcuts(
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.select): ActivateIntent(),
      },
      child: Scaffold(
        appBar: AppBar(title: Text(strings.programmeTimeline)),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 960),
            child: Column(
              children: [
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(channel?.name ?? '',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleLarge),
                      ),
                      if (channel != null)
                        FilledButton.icon(
                          onPressed:
                              _lookup == null ? () => _play(channel) : null,
                          icon: const Icon(Icons.live_tv),
                          label: Text(strings.timelineLive),
                        ),
                    ],
                  ),
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    IconButton(
                      tooltip: strings.timelinePreviousDay,
                      onPressed: date.isAfter(firstDay)
                          ? () => _selectDay(DateUtils.addDaysToDate(date, -1))
                          : null,
                      icon: const Icon(Icons.chevron_left),
                    ),
                    Text(material.formatMediumDate(date)),
                    IconButton(
                      tooltip: strings.timelineNextDay,
                      onPressed: date.isBefore(lastDay)
                          ? () => _selectDay(DateUtils.addDaysToDate(date, 1))
                          : null,
                      icon: const Icon(Icons.chevron_right),
                    ),
                    TextButton(
                      onPressed: () => _selectDay(today, jumpToNow: true),
                      child: Text(strings.timelineToday),
                    ),
                  ],
                ),
                if (_lookup != null) const LinearProgressIndicator(),
                const Divider(height: 1),
                Expanded(
                  child: programmes.isEmpty
                      ? Center(
                          child: epg.isLoading
                              ? const CircularProgressIndicator()
                              : Text(
                                  epg.error == null
                                      ? strings.timelineNoProgrammes
                                      : strings.timelineGuideLoadFailed,
                                  textAlign: TextAlign.center,
                                ),
                        )
                      : Scrollbar(
                          controller: _scroll,
                          child: SingleChildScrollView(
                            controller: _scroll,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            child: Column(
                              children: [
                                for (final (index, programme)
                                    in programmes.indexed)
                                  _programmeRow(
                                    channel!,
                                    programme,
                                    now,
                                    strings,
                                    material,
                                    colors,
                                    isNowAnchor: index == nowIndex,
                                  ),
                              ],
                            ),
                          ),
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _programmeRow(
    Channel channel,
    EpgProgram programme,
    DateTime now,
    AppStrings strings,
    MaterialLocalizations material,
    ColorScheme colors, {
    required bool isNowAnchor,
  }) {
    final future = programme.start.isAfter(now);
    final airing = !future && programme.end.isAfter(now);
    final time = [
      material
          .formatTimeOfDay(TimeOfDay.fromDateTime(programme.start.toLocal())),
      material.formatTimeOfDay(TimeOfDay.fromDateTime(programme.end.toLocal())),
    ].join(' – ');
    final canReplay =
        CatchupService.urlsFor(channel, programme.start, programme.end, now)
            .isNotEmpty;
    final status = airing
        ? strings.timelineOnNow
        : future
            ? strings.timelineUpcoming
            : strings.timelineAired;
    return Column(
      key: isNowAnchor ? _nowMarker : null,
      children: [
        if (isNowAnchor)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Row(
              children: [
                Text(strings.timelineNow,
                    style: TextStyle(color: colors.primary)),
                const SizedBox(width: 8),
                Expanded(child: Divider(thickness: 2, color: colors.primary)),
              ],
            ),
          ),
        ListTile(
          selected: airing,
          selectedTileColor: colors.primaryContainer.withValues(alpha: 0.34),
          leading: Icon(
            airing ? Icons.sensors : Icons.circle_outlined,
            size: airing ? 24 : 14,
          ),
          title: Text(programme.title),
          subtitle: Text('$time · $status'),
          onTap: _lookup != null
              ? null
              : () {
                  if (airing) {
                    _play(channel);
                  } else if (canReplay) {
                    _playArchive(channel, programme);
                  } else {
                    _programmeDetails(programme, time);
                  }
                },
          trailing: canReplay
              ? TextButton(
                  onPressed: _lookup == null
                      ? () => _playArchive(channel, programme)
                      : null,
                  child: Text(airing
                      ? strings.timelineStartOver
                      : strings.timelineReplay),
                )
              : null,
        ),
      ],
    );
  }
}
