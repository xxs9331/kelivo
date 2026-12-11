import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/models/workspace.dart';
import 'package:Kelivo/core/models/workspace_binding.dart';
import 'package:Kelivo/core/services/workspace/workspace_paths.dart';
import 'package:Kelivo/core/services/workspace/workspace_tools_service.dart';
import 'package:Kelivo/features/home/services/energy_diary.dart';
import 'package:Kelivo/features/home/services/energy_widget_tool.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'same-day evidence, threshold, correction and score use a real diary',
    () async {
      final root = await Directory.systemTemp.createTemp('energy-timeline');
      addTearDown(() => root.delete(recursive: true));
      final now = DateTime.now();
      final day = EnergyDiary.day(now);
      final file = File('${root.path}/diary/$day.md');
      await file.parent.create();
      await file.writeAsString('# 已有日记\n');
      await File(
        '${root.path}/energy.md',
      ).writeAsString('当前规则：静卧 +2；日终才结算正餐不足。');
      final ctx = WorkspaceToolContext(
        workspace: Workspace(
          id: 'w',
          name: 'test',
          kind: WorkspaceKind.linked,
          hostPath: root.path,
          createdAt: now,
          updatedAt: now,
        ),
        binding: const WorkspaceBinding(workspaceId: 'w'),
        paths: WorkspacePaths.native(
          workspaceHostRoot: root.path,
          sessionHostDir: '${root.path}/session',
          skillsHostDir: '${root.path}/skills',
        ),
        sessionDir: root,
        outputsDir: root,
      );
      final diary = EnergyDiary(ctx, WorkspaceToolsService(), null);
      await diary.run(EnergyDiary.recordName, {
        'time': '10:13',
        'event': '醒来（本人确认）',
      }, '1');
      await diary.run(EnergyDiary.recordName, {
        'time': '11:38',
        'event': '第一餐',
      }, '2');
      final read = await diary.run(EnergyDiary.readName, {
        'include_rules': true,
        'interval': {'start': '10:13', 'end': '11:38', 'limit_minutes': 90},
      }, '3');
      expect(read['interval'], {'minutes': 85, 'within_limit': true});
      expect(read['diary'], contains('10:13'));
      expect(read['rules'], contains('静卧'));
      final request = {
        'reference': read['reference'],
        'components': [
          for (final entry in {
            '底分': 9,
            '进食': 10,
            '身体': 10,
            '主观': 8,
            '静卧': 2,
          }.entries)
            {'label': entry.key, 'points': entry.value, 'basis': '依据当天记录'},
        ],
      };
      final error = jsonDecode(
        await EnergyWidgetTool.assess(
          'chat',
          {...request, 'score': 37},
          diary,
          '4',
        ),
      );
      expect(error['computed'], 39);
      expect(await file.readAsString(), isNot(contains('精力 37')));
      int? widget;
      const channel = MethodChannel('app.device_tools');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        widget = jsonDecode(call.arguments as String)['score'];
        return '{"updated":true}';
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final saved = jsonDecode(
        await EnergyWidgetTool.assess('chat', request, diary, '5'),
      );
      expect(saved['score'], 39);
      expect(widget, 39);
      final contents = await file.readAsString();
      expect(contents, startsWith('# 已有日记'));
      expect(contents, contains('静卧 +2'));
      expect(contents, contains('精力 39'));
      final stale = jsonDecode(
        await EnergyWidgetTool.assess('chat', request, diary, '6'),
      );
      expect(stale['error'], 'read_current_diary_and_rules');
      await expectLater(
        diary.run(EnergyDiary.readName, {'date': '../../other'}, '7'),
        throwsFormatException,
      );
    },
  );
}
