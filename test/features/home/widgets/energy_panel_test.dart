import 'dart:convert';
import 'package:Kelivo/features/home/services/energy_diary.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/shared/markdown/markdown_with_code_highlight.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:markstream/markstream.dart';
import 'package:provider/provider.dart';
import '../../../support/business_test_harness.dart';
import 'package:Kelivo/features/home/widgets/energy_panel.dart';
import 'package:flutter_test/flutter_test.dart';

class _Diary extends Fake implements EnergyDiary {
  @override
  Future<String> readPanelDay(DateTime date) async {
    final today = DateUtils.dateOnly(DateTime.now());
    if (date == today) {
      return '''# 今日日记
## 今天
设备给 71 分。
## 精力
底分 34。

| 时间 | 发生了什么 | 加减 | 分数 |
| --- | --- | --- | --- |
| 09:42 | 醒来后报状态 | 身体 15 | 65 B |
| 11:35 | 吃完早饭 | 进食 4→15 | 76 B |
| 14:04 | 静卧 | 静卧 +2 | 78 B |
''';
    }
    if (date.day == DateTime(today.year, today.month, today.day - 2).day) {
      return '- 11:00 · 精力 60 分';
    }
    return '';
  }
}

void main() {
  testWidgets(
    'daily and weekly lines use timed readings and the diary renders Markdown',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(480, 1200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const channel = MethodChannel('app.device_tools');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (_) async => jsonEncode({'conversation': 'c', 'score': 40}),
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      final settings = SettingsProvider(createBusinessTestPreferences());
      await settings.loaded;
      addTearDown(settings.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: settings,
          child: MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(body: EnergyPanel(openDiary: (_) async => _Diary())),
          ),
        ),
      );
      await tester.pumpAndSettle();
      List<FlSpot> spots() => tester
          .widget<LineChart>(find.byType(LineChart))
          .data
          .lineBarsData
          .single
          .spots;
      expect(spots(), [
        FlSpot(582 / 60, 65),
        FlSpot(695 / 60, 76),
        FlSpot(844 / 60, 78),
      ]);
      await tester.tap(find.text('近 7 天'));
      await tester.pumpAndSettle();
      expect(spots().map((p) => p.isNull() ? null : p.y), [60, null, 73]);
      final diary = find.textContaining(' 日记').last;
      await tester.ensureVisible(diary);
      await tester.tap(diary);
      await tester.pumpAndSettle();
      expect(find.byType(MarkdownWithCodeHighlight), findsOneWidget);
      expect(find.byType(MarkstreamView), findsOneWidget);
      await tester.drag(find.byType(ListView).first, const Offset(0, -600));
      await tester.pumpAndSettle();
      expect(find.byType(MarkstreamTableBlock), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'keeps actual same-minute assessments in diary order and excludes plans',
    () {
      const diary = '''
- 13:30 · 精力 41 分 · 午后记录
- 08:00 · 精力 73 分 · 首次评估
- 08:00 · 精力 69 分 · 追加评估
- 09:00 · 计划把精力恢复到 80 分
- 14:00 · 精力 101 分 · 无效
''';
      final points = energyReadings(diary);
      expect(points.map((r) => r.score), [73, 69, 41]);
      expect(points.last.minute, 810);
      expect(energyReadings('当天没有精力评估'), isEmpty);
    },
  );
}
