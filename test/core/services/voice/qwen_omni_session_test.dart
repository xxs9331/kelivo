import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:Kelivo/core/services/voice/qwen_omni_session.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../support/qwen_realtime_test_socket.dart';

void main() {
  final endpoint = Uri.https('test.invalid', '/api-ws/v1/realtime').replace(
    scheme: 'wss',
    queryParameters: {'model': 'qwen3.8-omni-flash-realtime'},
  );
  test(
    'Omni negotiates duplex PCM and sends one cancellation per response',
    () async {
      final wire = QwenRealtimeTestSocket();
      final session = await QwenOmniSession.connect(
        endpoint: endpoint,
        apiKey: 'fixture',
        instructions: 'chat',
        connector: (url, {headers}) async {
          expect(url, endpoint.toString());
          expect(headers?['Authorization'], 'Bearer fixture');
          return wire;
        },
      );
      addTearDown(session.close);
      final config = wire.sent.single['session'];
      expect(config['turn_detection']['type'], 'semantic_vad');
      expect(config['audio']['input']['format']['sample_rate'], 16000);
      expect(config['audio']['output']['format']['sample_rate'], 24000);
      expect(
        config['input_audio_transcription']['model'],
        'qwen3-asr-flash-realtime',
      );

      session.appendAudio(Uint8List.fromList([0, 1]));
      expect(wire.sent.last['audio'], base64Encode([0, 1]));

      final events = StreamIterator(session.events);
      addTearDown(events.cancel);
      wire.emit({
        'type': 'response.created',
        'response': {'id': 'r1'},
      });
      await events.moveNext();
      wire.emit({
        'type': 'response.audio.delta',
        'response_id': 'r1',
        'delta': base64Encode([1]),
      });
      wire.emit({
        'type': 'response.audio.delta',
        'response_id': 'r1',
        'delta': base64Encode([2]),
      });
      await events.moveNext();
      expect(events.current['delta'], isA<Uint8List>());
      expect(events.current['delta'], [1, 2]);
      session.cancelResponse();
      session.cancelResponse();
      wire.emit({
        'type': 'response.audio.delta',
        'response_id': 'r1',
        'delta': base64Encode([3, 4]),
      });
      wire.emit({
        'type': 'response.done',
        'response': {'id': 'r1', 'status': 'cancelled'},
      });
      expect(await events.moveNext(), isTrue);
      expect(events.current['type'], 'response.done');
      session.cancelResponse();
      expect(
        wire.sent.where((event) => event['type'] == 'response.cancel'),
        hasLength(1),
      );
      session.submitToolResult('tool-1', '{"value":4}');
      expect(wire.sent.last['item'], {
        'type': 'function_call_output',
        'call_id': 'tool-1',
        'output': '{"value":4}',
      });
      session.requestResponse();
      expect(wire.sent.last['type'], 'response.create');
    },
  );

  test(
    'Token Plan negotiates the Audio 3.0 voice and smart turns with tools',
    () async {
      final wire = QwenRealtimeTestSocket();
      const tools = [
        {
          'type': 'function',
          'function': {'name': 'read_chat_history'},
        },
      ];
      final session = await QwenOmniSession.connect(
        endpoint: Uri.parse(
          'wss://token-plan.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime?model=qwen-audio-3.0-realtime-plus',
        ),
        apiKey: 'sk-sp-fixture',
        instructions: 'chat',
        tools: tools,
        connector: (url, {headers}) async => wire,
      );
      addTearDown(session.close);
      expect(wire.sent.single['session'], {
        'modalities': ['text', 'audio'],
        'instructions': 'chat',
        'turn_detection': {'type': 'smart_turn_v2'},
        'voice': 'longanqian',
        'input_audio_format': 'pcm',
        'output_audio_format': 'pcm',
        'tools': tools,
      });
    },
  );

  test('server errors reach the call and close its socket', () async {
    final wire = QwenRealtimeTestSocket();
    final session = await QwenOmniSession.connect(
      endpoint: endpoint,
      apiKey: 'test',
      instructions: 'chat',
      connector: (url, {headers}) async => wire,
    );
    final result = expectLater(
      session.events,
      emitsInOrder([emitsError(isA<StateError>()), emitsDone]),
    );
    wire.emit({
      'type': 'error',
      'error': {'code': 'quota_exceeded'},
    });
    await result;
    expect(wire.closed, isTrue);
    await session.close();
  });
}
