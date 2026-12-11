import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/features/home/services/built_in_tool_names.dart';
import 'package:Kelivo/features/home/services/energy_widget_tool.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'widget updates are bound to the chat that made the tool call',
    () async {
      const channel = MethodChannel('app.device_tools');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'updateEnergyWidget');
        expect(jsonDecode(call.arguments as String), {
          'score': 78,
          'hint': '19:00 支部党员大会\n18:30 先吃晚饭',
          'advice': '提前看看会议议程',
          'conversation': 'current-chat',
        });
        return '{"updated":true}';
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      expect(BuiltInToolNames.all, contains(EnergyWidgetTool.name));
      expect(
        await EnergyWidgetTool.update('current-chat', {
          'score': 78,
          'hint': '19:00 支部党员大会\n18:30 先吃晚饭',
          'advice': '提前看看会议议程',
          'conversation': 'other-chat',
        }),
        '{"updated":true}',
      );
    },
  );
}
