import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/features/home/services/voice_call_runtime.dart';

VoiceRequestContext _context(String latest, {String? url}) =>
    VoiceRequestContext(
      config: ProviderConfig(
        id: 'fast',
        name: 'fast',
        enabled: true,
        apiKey: 'fixture',
        providerType: ProviderKind.openai,
        baseUrl: url ?? 'https://example.com/v1',
        models: ['deepseek-flash'],
      ),
      modelId: 'deepseek-flash',
      messages: [
        {'role': 'system', 'content': '保留助手的人设与共享记忆'},
        {'role': 'user', 'content': latest},
      ],
      tools: const [],
    );

Future<void> _tick() => Future<void>.delayed(Duration.zero);

void main() {
  test(
    'fresh context excludes the saved fact and rewrites the same message',
    () async {
      final writes = <(String?, String)>[];
      final runtime = VoiceCallRuntime(
        generateBackend: (_, _, _) async => '旧观察：应用未在前台，读屏失败。',
        generateSpeech: (context, result, _) async {
          expect(context.messages.last['content'], '已经打开了，继续找联系人');
          expect(result.text, contains('旧观察'));
          return '应用已经打开，不过我暂时还读不到联系人列表。';
        },
      );
      addTearDown(runtime.dispose);
      runtime.persist = (_, result, text) async {
        writes.add((result.messageId, text));
        return 'same-message';
      };
      runtime.begin('chat');
      runtime.ask('打开微信', _context('打开微信'));
      await _tick();
      final result = runtime.takeReady()!;
      runtime.prepare = (id, {excludeMessageId}) async {
        expect(id, 'chat');
        expect(excludeMessageId, 'same-message');
        return _context('已经打开了，继续找联系人');
      };
      final spoken = (await runtime.composeSpeech(result))!;
      await runtime.save(result, spoken);
      await runtime.save(result, spoken);
      expect(writes, [(null, result.text), ('same-message', spoken)]);
      runtime.markDelivered(result);
      runtime.returnReady(result);
      expect(runtime.hasReadyResult, isFalse);
    },
  );

  test(
    'new speech discards late wording without rerunning the tools',
    () async {
      final first = Completer<String>();
      final cancelled = <String>[];
      var backendCalls = 0;
      var speechCalls = 0;
      final runtime = VoiceCallRuntime(
        cancelRequest: cancelled.add,
        generateBackend: (_, _, _) async {
          backendCalls++;
          return '天气事实';
        },
        generateSpeech: (_, _, _) =>
            ++speechCalls == 1 ? first.future : Future.value('按你刚说的时间，今晚会下雨。'),
      );
      addTearDown(runtime.dispose);
      runtime.begin('chat');
      runtime.ask('查天气', _context('查天气'));
      await _tick();
      final result = runtime.takeReady()!;
      final old = runtime.composeSpeech(result);
      await _tick();
      runtime.cancelSpeech();
      first.complete('旧回答');
      expect(await old, isNull);
      expect(cancelled.single, startsWith('voice-speech-'));
      runtime.returnReady(result);
      expect(await runtime.composeSpeech(runtime.takeReady()!), contains('今晚'));
      expect(backendCalls, 1);
    },
  );

  test(
    'hangup during context preparation cannot start a speech request',
    () async {
      final context = Completer<VoiceRequestContext>();
      var requests = 0;
      final runtime = VoiceCallRuntime(
        cancelRequest: (_) {},
        generateBackend: (_, _, _) async => '事实',
        generateSpeech: (_, _, _) async {
          requests++;
          return '晚到回复';
        },
      );
      addTearDown(runtime.dispose);
      runtime.begin('chat');
      runtime.ask('任务', _context('任务'));
      await _tick();
      runtime.prepare = (_, {excludeMessageId}) => context.future;
      final speech = runtime.composeSpeech(runtime.takeReady()!);
      runtime.end();
      context.complete(_context('任务'));
      expect(await speech, isNull);
      expect(requests, 0);
    },
  );

  test(
    'real delivery request uses fast model without thinking or tools',
    () async {
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previous);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final captured = Completer<Map>();
      server.listen((request) async {
        captured.complete(
          jsonDecode(await utf8.decoder.bind(request).join()) as Map,
        );
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'choices': [
              {
                'message': {'role': 'assistant', 'content': '<voice_silence>'},
                'finish_reason': 'stop',
              },
            ],
          }),
        );
        await request.response.close();
      });
      final runtime = VoiceCallRuntime(
        generateBackend: (_, _, _) async => '查询完成',
      );
      addTearDown(runtime.dispose);
      runtime.begin('chat');
      runtime.ask('查天气', _context('查天气'));
      await _tick();
      runtime.prepare = (_, {excludeMessageId}) async =>
          _context('我已经查到了，不用说了', url: 'http://127.0.0.1:${server.port}/v1');
      expect(await runtime.composeSpeech(runtime.takeReady()!), '');
      final body = await captured.future;
      expect(body['model'], 'deepseek-flash');
      expect(body['thinking'], {'type': 'disabled'});
      expect(body['tools'], anyOf(isNull, isEmpty));
      final messages = body['messages'] as List;
      expect(jsonEncode(messages), contains('我已经查到了'));
      expect(jsonEncode(messages), contains('共享记忆'));
      expect(
        jsonDecode((messages.last as Map)['content'] as String)['facts'],
        '查询完成',
      );
    },
  );
}
