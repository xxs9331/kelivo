import 'dart:convert';
import 'package:fl_chart/fl_chart.dart';
import '../../../shared/markdown/markdown_with_code_highlight.dart';
import '../../../shared/widgets/app_selection_area.dart';
import '../services/energy_diary.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import '../services/tool_handler_service.dart';

typedef EnergyReading = ({int minute, int score, String evidence});

List<EnergyReading> energyReadings(String text) {
  final entries = <EnergyReading>[];
  final pattern = RegExp(
    r'^[ \t]*[-*][ \t]+([01]\d|2[0-3]):([0-5]\d)[ \t]*[·•][ \t]*精力[ \t]*(\d{1,3})[ \t]*分(?:[ \t]*[·•][ \t]*(.*))?[ \t]*$',
  );
  final heading = RegExp(r'^#{1,6}\s+(.+?)\s*#*$');
  final tableTime = RegExp(r'^([01]?\d|2[0-3])[:：]([0-5]\d)$');
  final tableScore = RegExp(
    r'^(\d{1,3})\s*(?:分|/\s*100)?\s*(?:[（(]?\s*[ABCD]\s*档?\s*[）)]?)?$',
    caseSensitive: false,
  );
  var energySection = false;
  var timeColumn = -1, scoreColumn = -1;
  for (final raw in const LineSplitter().convert(text)) {
    final line = raw.trim();
    final title = heading.firstMatch(line);
    if (title != null) {
      energySection = title[1]!.contains('精力');
      timeColumn = scoreColumn = -1;
      continue;
    }
    if (energySection && line.contains('|')) {
      final cells = line
          .replaceFirst(RegExp(r'^\|'), '')
          .replaceFirst(RegExp(r'\|$'), '')
          .split(RegExp(r'(?<!\\)\|'))
          .map((cell) => cell.replaceAll('**', '').trim())
          .toList();
      if (cells.contains('时间')) {
        timeColumn = cells.indexOf('时间');
        scoreColumn = cells.indexWhere(
          (c) => const {'分数', '精力', '精力分数', '评分'}.contains(c),
        );
        continue;
      }
      if (timeColumn < 0 ||
          scoreColumn < 0 ||
          timeColumn >= cells.length ||
          scoreColumn >= cells.length) {
        continue;
      }
      final time = tableTime.firstMatch(cells[timeColumn]);
      final score = tableScore.firstMatch(cells[scoreColumn]);
      if (time == null || score == null || int.parse(score[1]!) > 100) continue;
      entries.add((
        minute: int.parse(time[1]!) * 60 + int.parse(time[2]!),
        score: int.parse(score[1]!),
        evidence: [
          for (var i = 0; i < cells.length; i++)
            if (i != timeColumn && i != scoreColumn && cells[i].isNotEmpty)
              cells[i],
        ].join(' · '),
      ));
      continue;
    }
    timeColumn = scoreColumn = -1;
    final match = pattern.firstMatch(line);
    if (match == null) continue;
    final minute = int.parse(match[1]!) * 60 + int.parse(match[2]!);
    final score = int.parse(match[3]!);
    if (score <= 100) {
      entries.add((minute: minute, score: score, evidence: match[4] ?? ''));
    }
  }
  final ordered = entries.indexed.toList()
    ..sort(
      (a, b) => a.$2.minute == b.$2.minute
          ? a.$1.compareTo(b.$1)
          : a.$2.minute.compareTo(b.$2.minute),
    );
  return [for (final item in ordered) item.$2];
}

Future<void> showEnergyPanel(BuildContext context) {
  final openDiary = ToolHandlerService(contextProvider: context).diaryForCall;
  var closing = false;
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (page) {
        Future<void> close() async {
          if (closing) return;
          closing = true;
          try {
            await const MethodChannel(
              'app.device_tools',
            ).invokeMethod<bool>('backgroundEnergyPage');
          } finally {
            if (page.mounted && ModalRoute.of(page)?.isCurrent == true) {
              Navigator.pop(page);
            }
            closing = false;
          }
        }

        return PopScope<void>(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) close();
          },
          child: Scaffold(
            appBar: AppBar(leading: CloseButton(onPressed: close)),
            body: SafeArea(child: EnergyPanel(openDiary: openDiary)),
          ),
        );
      },
    ),
  );
}

class EnergyPanel extends StatefulWidget {
  const EnergyPanel({super.key, required this.openDiary});
  final Future<EnergyDiary> Function(String) openDiary;
  @override
  State<EnergyPanel> createState() => _EnergyPanelState();
}

class _EnergyPanelState extends State<EnergyPanel> {
  final today = DateUtils.dateOnly(DateTime.now());
  final days = <DateTime, String>{};
  final errors = <DateTime, String>{};
  Map<String, dynamic> snapshot = {};
  late DateTime selected = today;
  int? selectedReading;
  bool week = false;
  bool loading = true;
  String? failure;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final raw = await const MethodChannel(
        'app.device_tools',
      ).invokeMethod<String>('getEnergyPanel');
      if (!mounted) return;
      setState(() => snapshot = jsonDecode(raw!) as Map<String, dynamic>);
      final id = snapshot['conversation'] as String? ?? '';
      if (id.isEmpty) return;
      final diary = await widget.openDiary(id);
      for (var i = 0; i < 7 && mounted; i++) {
        final date = DateTime(today.year, today.month, today.day - i);
        try {
          final text = await diary.readPanelDay(date);
          if (mounted) setState(() => days[date] = text);
        } catch (error) {
          if (mounted) setState(() => errors[date] = error.toString());
        }
      }
    } catch (error) {
      if (mounted) setState(() => failure = error.toString());
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> _edit() async {
    final old = Map.of(snapshot);
    final values = {
      'hint': old['hint'] as String? ?? '',
      'advice': old['advice'] as String? ?? '',
    };
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('桌面文字'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final key in values.keys)
                TextFormField(
                  initialValue: values[key],
                  minLines: 1,
                  maxLines: 4,
                  decoration: InputDecoration(
                    labelText: key == 'hint' ? '提醒' : '建议',
                  ),
                  onChanged: (value) => values[key] = value,
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (result != true || !mounted) return;
    final changes = <String, dynamic>{};
    for (final key in values.keys) {
      if (values[key] == (old[key] ?? '')) continue;
      changes[key] = values[key];
      final until = old['${key}_until'];
      if (until != null && until != '24:00') changes['${key}_until'] = until;
    }
    if (changes.isEmpty) return;
    try {
      await const MethodChannel(
        'app.device_tools',
      ).invokeMethod<String>('editEnergyPanel', jsonEncode(changes));
      if (mounted) setState(() => snapshot.addAll(changes));
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('保存失败 · $error')));
      }
    }
  }

  String label(DateTime date) => '${date.month}/${date.day}';
  String clock(int minute) =>
      '${(minute ~/ 60).toString().padLeft(2, '0')}:${(minute % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final allDays = List.generate(
      7,
      (i) => DateTime(today.year, today.month, today.day - 6 + i),
    );
    final readings = energyReadings(days[selected] ?? '');
    final series = [
      for (final date in allDays) energyReadings(days[date] ?? ''),
    ];
    final score = snapshot['score'];
    final index = (selectedReading ?? readings.length - 1).clamp(
      -1,
      readings.length - 1,
    );
    final reading = index < 0 ? null : readings[index];
    final scores = readings.map((r) => r.score).toList()..sort();
    final mean = scores.isEmpty
        ? null
        : scores.reduce((a, b) => a + b) / scores.length;
    final delta = index > 0
        ? readings[index].score - readings[index - 1].score
        : null;
    final color = theme.colorScheme.primary;
    final rightText = [
      snapshot['hint'],
      snapshot['advice'],
    ].whereType<String>().where((v) => v.isNotEmpty).join('\n');
    final hasData = week
        ? series.any((d) => d.isNotEmpty)
        : readings.isNotEmpty;
    final error = failure ?? (week ? null : errors[selected]);
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
      children: [
        Row(
          children: [
            Expanded(child: Text('精力', style: theme.textTheme.headlineSmall)),
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Text('单日')),
                ButtonSegment(value: true, label: Text('近 7 天')),
              ],
              selected: {week},
              showSelectedIcon: false,
              onSelectionChanged: (s) => setState(() => week = s.first),
            ),
          ],
        ),
        const SizedBox(height: 18),
        Text(
          week
              ? '${label(selected)} 均分'
              : '${label(selected)} · ${reading == null ? '当前精力' : clock(reading.minute)}',
          style: theme.textTheme.labelLarge,
        ),
        Text(
          week
              ? (mean?.toStringAsFixed(mean == mean.roundToDouble() ? 0 : 1) ??
                    '—')
              : (reading?.score.toString() ??
                    (selected == today ? score?.toString() : null) ??
                    '待评估'),
          style: theme.textTheme.displayMedium?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 14),
        Text(
          week
              ? (scores.isEmpty
                    ? '当日暂无评估'
                    : '${scores.length} 次评估 · ${scores.first}–${scores.last} 分')
              : '${selected == today ? '今天' : label(selected)}的评估记录',
          style: theme.textTheme.titleMedium,
        ),
        const SizedBox(height: 12),
        SizedBox(
          height: 184,
          child: _EnergyChart(
            days: week ? series : [readings],
            week: week,
            selection: week ? allDays.indexOf(selected) : index,
            select: (i) => setState(() {
              if (week) {
                selected = allDays[i];
                selectedReading = null;
              } else {
                selectedReading = i;
              }
            }),
            labels: allDays.map(label).toList(),
            color: color,
            ink: theme.colorScheme.onSurfaceVariant,
            grid: theme.colorScheme.outlineVariant,
          ),
        ),
        if (!hasData)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Text(
              loading && error == null
                  ? '正在读取评估记录…'
                  : error != null
                  ? '当日日记暂不可读'
                  : '暂无已记录的评分',
            ),
          ),
        if (week && errors.isNotEmpty)
          Text('部分日期的日记暂不可读', style: theme.textTheme.bodySmall),
        if (week && readings.isNotEmpty)
          TextButton(
            onPressed: () => setState(() => week = false),
            child: const Text('查看当天'),
          )
        else if (!week && reading != null)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              '${clock(reading.minute)} · ${reading.score} 分${delta == null ? "" : " · 较上次 ${delta > 0 ? "+" : ""}$delta"}',
            ),
            subtitle: reading.evidence.isEmpty ? null : Text(reading.evidence),
          ),
        const Divider(height: 28),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(rightText.isEmpty ? '编辑桌面文字' : rightText),
          trailing: const Icon(LucideIcons.pencil),
          onTap: snapshot.isEmpty ? null : _edit,
        ),
        if (days[selected]?.trim().isNotEmpty == true)
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: Text('${label(selected)} 日记'),
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: AppSelectionArea(
                  child: MarkdownWithCodeHighlight(
                    text: days[selected]!,
                    useBlockRendering: true,
                  ),
                ),
              ),
            ],
          ),
      ],
    );
  }
}

class _EnergyChart extends StatelessWidget {
  const _EnergyChart({
    required this.days,
    required this.week,
    required this.labels,
    required this.selection,
    required this.select,
    required this.color,
    required this.ink,
    required this.grid,
  });
  final List<List<EnergyReading>> days;
  final List<String> labels;
  final int selection;
  final ValueChanged<int> select;
  final bool week;
  final Color color, ink, grid;

  @override
  Widget build(BuildContext context) {
    final spots = <FlSpot>[];
    for (var day = 0; day < days.length; day++) {
      if (days[day].isEmpty) continue;
      if (day > 0 && days[day - 1].isEmpty && spots.isNotEmpty) {
        spots.add(FlSpot.nullSpot);
      }
      if (week) {
        final sum = days[day].fold<int>(0, (total, r) => total + r.score);
        spots.add(FlSpot(day.toDouble(), sum / days[day].length));
        continue;
      }
      for (final reading in days[day]) {
        final hours = reading.minute / 60;
        spots.add(FlSpot(hours, reading.score.toDouble()));
      }
    }
    const hidden = AxisTitles(sideTitles: SideTitles(showTitles: false));
    final style = TextStyle(color: ink, fontSize: 11);
    return LineChart(
      LineChartData(
        minX: week
            ? 0
            : spots.fold<double>(
                6,
                (v, p) => p.x < v ? p.x.floorToDouble() : v,
              ),
        maxX: week
            ? 6
            : spots.fold<double>(
                22,
                (v, p) => p.x > v ? p.x.ceilToDouble() : v,
              ),
        minY: 0,
        maxY: 100,
        borderData: FlBorderData(show: false),
        gridData: FlGridData(
          drawVerticalLine: false,
          horizontalInterval: 25,
          getDrawingHorizontalLine: (_) => FlLine(color: grid, strokeWidth: 1),
        ),
        titlesData: FlTitlesData(
          topTitles: hidden,
          rightTitles: hidden,
          leftTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              interval: 25,
              reservedSize: 32,
              getTitlesWidget: (value, meta) =>
                  Text(value.toInt().toString(), style: style),
            ),
          ),
          bottomTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              interval: week ? 1 : 4,
              reservedSize: 26,
              getTitlesWidget: (value, meta) {
                if (week && value >= 7) return const SizedBox.shrink();
                return SideTitleWidget(
                  meta: meta,
                  child: Text(
                    week ? labels[value.toInt()] : '${value.toInt()}时',
                    style: style,
                  ),
                );
              },
            ),
          ),
        ),
        lineTouchData: LineTouchData(
          touchSpotThreshold: 48,
          touchCallback: (event, response) {
            final points = response?.lineBarSpots;
            if (!event.isInterestedForInteractions ||
                points == null ||
                points.isEmpty) {
              return;
            }
            final p = points.first;
            final next = week ? p.x.toInt() : p.spotIndex;
            if (next != selection) select(next);
          },
          touchTooltipData: LineTouchTooltipData(
            fitInsideHorizontally: true,
            fitInsideVertically: true,
            getTooltipItems: (points) => points.map((p) {
              final position = week ? (p.x - p.x.floor()) * 1440 : p.x * 60;
              final minute = position.round().clamp(0, 1439);
              final time =
                  '${(minute ~/ 60).toString().padLeft(2, '0')}:${(minute % 60).toString().padLeft(2, '0')}';
              return LineTooltipItem(
                week
                    ? '${labels[p.x.toInt()]} · 均分 ${p.y.toStringAsFixed(1)}'
                    : '$time · ${p.y.toInt()} 分',
                const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                ),
              );
            }).toList(),
          ),
        ),
        lineBarsData: [
          if (spots.isNotEmpty)
            LineChartBarData(
              spots: spots,
              color: color,
              barWidth: 3,
              isStrokeCapRound: true,
              dotData: FlDotData(
                getDotPainter: (spot, percent, bar, index) =>
                    FlDotCirclePainter(
                      radius: (week ? spot.x.toInt() : index) == selection
                          ? 6
                          : 3,
                      color: color,
                      strokeWidth: 1,
                      strokeColor: Theme.of(context).colorScheme.surface,
                    ),
              ),
            ),
        ],
      ),
      duration: Duration.zero,
    );
  }
}
