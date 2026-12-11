import 'dart:convert';
import 'energy_diary.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

abstract final class EnergyWidgetTool {
  static const name = 'update_energy_widget';
  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  static const definition = {
    'type': 'function',
    'function': {
      'name': name,
      'description':
          'Publish the current energy assessment to the Android home widget after an actual assessment in this chat. Use the personal rules and diary already agreed in the workspace. Continue normal diary recording separately. Never publish hypothetical scores. During conversation proactively update the widget when a commitment, completion or useful next action emerges. A reminder or suggestion can be updated without scoring. Put only confirmed plans in hint or daily. Put one concrete next step grounded in the latest conversation, diary and available energy in advice. Do not turn past activity into a plan. Clear completed or superseded text with an empty string.',
      'parameters': {
        'type': 'object',
        'properties': {
          'reference': {
            'type': 'string',
            'description':
                'For a new score, first call read_energy_diary for today with include_rules=true; use its reference.',
          },
          'components': {
            'type': 'array',
            'description':
                'All signed point contributions under the diary rules, including unchanged adjustments. The app computes the total. Distinguish quiet rest from actual sleep and daytime from end-of-day rules.',
            'items': {
              'type': 'object',
              'properties': {
                'label': {
                  'type': 'string',
                  'description': 'Unique component name',
                },
                'points': {'type': 'integer'},
                'basis': {
                  'type': 'string',
                  'description':
                      'Recorded event time and evidence, or an explicitly identified estimate.',
                },
              },
              'required': ['label', 'points', 'basis'],
              'additionalProperties': false,
            },
          },
          'score': {
            'type': 'integer',
            'minimum': 0,
            'maximum': 100,
            'description':
                'Optional cross-check. If supplied, it must equal the computed sum.',
          },
          'hint': {
            'type': 'string',
            'description':
                'Confirmed reminders for today. Use a newline between items in the desired display order, with times when known. The widget shows up to two lines. Empty dismisses the current reminder.',
          },
          'hint_until': {
            'type': 'string',
            'description':
                'With hint, local HH:mm when it stops being useful today. Set for timed events.',
          },
          'advice': {
            'type': 'string',
            'description':
                'Write the exact widget wording in the user language. Choose any label or omit it. The widget adds no prefix and displays hint lines followed by advice lines. Newlines are supported. Empty clears it. Omit when still applicable.',
          },
          'advice_until': {
            'type': 'string',
            'description':
                'With advice, optional local HH:mm when the suggestion expires today.',
          },
          'daily': {
            'type': 'array',
            'description':
                'Replace the agreed daily reminder schedule, ordered by start time, with nonoverlapping same-day local time windows. Empty clears the schedule. Set only after agreement. Reminder text supports newlines.',
            'items': {
              'type': 'object',
              'properties': {
                'start': {'type': 'string', 'description': 'HH:mm inclusive'},
                'end': {'type': 'string', 'description': 'HH:mm exclusive'},
                'text': {'type': 'string', 'minLength': 1},
              },
              'required': ['start', 'end', 'text'],
              'additionalProperties': false,
            },
          },
        },
        'additionalProperties': false,
      },
    },
  };
  static Future<String> assess(
    String id,
    Map<String, dynamic> args,
    EnergyDiary diary,
    String callId,
  ) async {
    if (!args.containsKey('score') && !args.containsKey('components')) {
      return update(id, args);
    }
    final records = await diary.run(EnergyDiary.readName, {
      'include_rules': true,
    }, callId);
    if (records['reference'] == null ||
        args['reference'] != records['reference']) {
      return jsonEncode({
        'error': 'read_current_diary_and_rules',
        'instruction':
            'Read the current evidence, then submit every score component and the returned reference.',
        ...records,
      });
    }
    final items = args['components'];
    if (items is! List || items.isEmpty || items.length > 40) {
      throw const FormatException('Provide all signed score components');
    }
    final labels = <String>{};
    var sum = 0;
    final lines = <String>[];
    for (final item in items) {
      if (item is! Map ||
          item['label'] is! String ||
          item['basis'] is! String ||
          item['points'] is! int) {
        throw const FormatException('Invalid score component');
      }
      final label = (item['label'] as String).trim(),
          basis = (item['basis'] as String).trim();
      final points = item['points'] as int;
      if (label.isEmpty ||
          basis.isEmpty ||
          label.length > 60 ||
          basis.length > 160 ||
          (label + basis).contains(RegExp(r'[\r\n]')) ||
          !labels.add(label) ||
          points.abs() > 100) {
        throw const FormatException('Invalid or duplicate component');
      }
      sum += points;
      lines.add('$label ${points >= 0 ? "+" : ""}$points（$basis）');
    }
    final score = sum.clamp(0, 100);
    if (args.containsKey('score') && args['score'] != score) {
      return jsonEncode({
        'error': 'score_mismatch',
        'computed': score,
        'instruction':
            'Review every item against the timeline; correct any missing item before publishing.',
      });
    }
    final now = DateTime.now();
    if (EnergyDiary.day(now) != records['date']) {
      throw StateError('Date changed; read today’s diary again');
    }
    final saved = await diary.run(EnergyDiary.recordName, {
      'date': records['date'],
      'time': now.toIso8601String().substring(11, 16),
      'event': '精力 $score 分 · ${lines.join("；")}',
    }, '$callId-save');
    if (saved['ok'] != true) return jsonEncode(saved);
    final published = await update(
      id,
      {...args, 'score': score}
        ..remove('components')
        ..remove('reference'),
    );
    return jsonEncode({
      'score': score,
      'diary_saved': true,
      ...jsonDecode(published) as Map,
    });
  }

  static Future<String> update(String id, Map<String, dynamic> args) async =>
      (await const MethodChannel('app.device_tools').invokeMethod<String>(
        'updateEnergyWidget',
        jsonEncode({...args, 'conversation': id}),
      ))!;
}
