import 'dart:convert';

import 'package:Kelivo/core/services/tts/network_tts.dart';
import 'package:Kelivo/core/services/tts/qwen_realtime_tts.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../support/qwen_realtime_test_socket.dart';

void main() {
  QwenTtsOptions options({String model = 'qwen3-tts-flash-2025-11-27'}) =>
      QwenTtsOptions(
        enabled: true,
        name: 'Qwen',
        baseUrl: 'https://dashscope.aliyuncs.com',
        languageType: 'Auto',
        apiKey: 'test-key',
        model: model,
        voice: 'Cherry',
      );

  test(
    'paragraphs share one synthesis context and preserve split PCM samples',
    () async {
      final socket = QwenRealtimeTestSocket();
      String? url;
      Map<String, dynamic>? capturedHeaders;
      final session = await QwenRealtimeTtsSession.connect(
        options(),
        connector: (address, {headers}) async {
          url = address;
          capturedHeaders = headers;
          return socket;
        },
      );
      final audio = session.audio.toList();
      session.append('第一段。');
      socket.emit({
        'type': 'response.audio.delta',
        'delta': base64Encode([1, 2, 3]),
      });
      socket.emit({
        'type': 'response.done',
        'response': {'status': 'completed'},
      });
      session.append(' 第二段。');
      socket.emit({
        'type': 'response.audio.delta',
        'delta': base64Encode([4, 5, 6]),
      });
      await session.finish();
      expect(await audio, [
        [1, 2],
        [3, 4, 5, 6],
      ]);
      expect(Uri.parse(url!).scheme, 'wss');
      expect(
        Uri.parse(url!).queryParameters['model'],
        'qwen3-tts-flash-realtime',
      );
      expect(capturedHeaders!['Authorization'], 'Bearer test-key');
      expect(socket.sent.map((e) => e['type']), [
        'session.update',
        'input_text_buffer.append',
        'input_text_buffer.append',
        'session.finish',
      ]);
      expect((socket.sent.first['session'] as Map)['voice'], 'Cherry');
      expect((socket.sent.first['session'] as Map)['mode'], 'server_commit');
    },
  );

  test(
    'long appends respect the limit without splitting surrogate pairs',
    () async {
      final socket = QwenRealtimeTestSocket();
      final session = await QwenRealtimeTtsSession.connect(
        options(),
        connector: (_, {headers}) async => socket,
      );
      final text = '${'字' * 599}😀${'尾' * 602}';
      session.append(text);
      final parts = socket.sent
          .where((e) => e['type'] == 'input_text_buffer.append')
          .map((e) => e['text'] as String)
          .toList();
      expect(parts.join(), text);
      expect(parts.every((part) => part.length <= 600), isTrue);
      expect(parts.first.length, 599);
      await session.cancel();
      expect(() => session.append('late'), throwsStateError);
    },
  );

  test(
    'incompatible server format fails the handshake and closes the socket',
    () async {
      final socket = QwenRealtimeTestSocket()..responseFormat = 'mp3';
      await expectLater(
        QwenRealtimeTtsSession.connect(
          options(),
          connector: (_, {headers}) async => socket,
        ),
        throwsFormatException,
      );
      expect(socket.closed, isTrue);
    },
  );

  test(
    'WAV headers are rejected instead of turning into audible PCM noise',
    () async {
      final socket = QwenRealtimeTestSocket();
      final session = await QwenRealtimeTtsSession.connect(
        options(),
        connector: (_, {headers}) async => socket,
      );
      final audio = expectLater(
        session.audio,
        emitsInOrder([emitsError(isA<FormatException>()), emitsDone]),
      );
      socket.emit({
        'type': 'response.audio.delta',
        'delta': base64Encode(ascii.encode('RIFF')),
      });
      await audio;
      await expectLater(session.finish(), throwsFormatException);
    },
  );

  test('incomplete final sample and early disconnect fail the reply', () async {
    for (final disconnect in [false, true]) {
      final socket = QwenRealtimeTestSocket();
      final session = await QwenRealtimeTtsSession.connect(
        options(),
        connector: (_, {headers}) async => socket,
      );
      final audio = expectLater(
        session.audio,
        emitsInOrder([emitsError(anything), emitsDone]),
      );
      if (disconnect) {
        await socket.close();
      } else {
        socket.emit({
          'type': 'response.audio.delta',
          'delta': base64Encode([1]),
        });
      }
      await expectLater(session.finish(), throwsA(anything));
      await audio;
    }
  });

  test('Qwen settings preserve the continuous-speech opt-out', () {
    final enabled = options();
    expect(enabled.useRealtime, isTrue);
    final disabled =
        TtsServiceOptions.fromJson({...enabled.toJson(), 'useRealtime': false})
            as QwenTtsOptions;
    expect(disabled.useRealtime, isFalse);
    expect(
      (TtsServiceOptions.fromJson(disabled.toJson()) as QwenTtsOptions)
          .useRealtime,
      isFalse,
    );
  });
}
