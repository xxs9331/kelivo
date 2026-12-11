import 'dart:async';
import 'dart:convert';

import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/stream/stream_chunk.dart';
import 'package:Kelivo/features/home/services/voice_call_runtime.dart';
import 'package:flutter_test/flutter_test.dart';

VoiceRequestContext context([String? input, String memory = '共享记忆']) =>
    VoiceRequestContext(
      config: ProviderConfig(
        id: 'DeepSeek',
        name: 'DeepSeek',
        enabled: true,
        apiKey: 'fixture',
        baseUrl: 'https://api.deepseek.com',
        models: ['deepseek-flash'],
      ),
      modelId: 'deepseek-flash',
      tools: [],
      messages: [
        {'role': 'system', 'content': memory},
        {'role': 'assistant', 'content': '上一轮回答'},
        if (input != null) {'role': 'user', 'content': input},
      ],
    );

Future<void> tick() => Future<void>.delayed(Duration.zero);

void main() {
  VoiceRequestContext phoneContext() => VoiceRequestContext(
    config: context().config,
    modelId: 'deepseek-flash',
    messages: [],
    tools: [
      {
        'function': {'name': 'phone_control'},
      },
    ],
    canControlPhone: () => true,
  );

  test(
    'phone continuations serialize and skip obsolete queued steps',
    () async {
      final first = Completer<String>();
      final last = Completer<String>();
      final launched = <String>[];
      final saved = <String>[];
      final cancelled = <String>[];
      final runtime = VoiceCallRuntime(
        cancelRequest: cancelled.add,
        generateBackend: (_, question, _) {
          launched.add(question);
          if (question.contains('打开微信')) return first.future;
          if (question.contains('去通讯录找')) return last.future;
          return Future.value('天气结果');
        },
      );
      addTearDown(runtime.dispose);
      runtime.persist = (_, _, text) async {
        saved.add(text);
        return 'saved-${saved.length}';
      };
      runtime.begin('chat');
      Map<String, dynamic> phone(String input) => runtime.handleFrontendTool(
        'phone_control',
        {},
        phoneContext(),
        input: input,
      );
      final opened = phone('打开微信');
      await tick();
      phone('找孙维良');
      phone('已经打开，去通讯录找孙维良');
      runtime.ask('查天气', context());
      await tick();
      expect(launched, hasLength(2));
      expect(launched.last, '查天气');
      expect(cancelled, contains(opened['task_id']));
      first.complete('旧提醒：请打开微信。');
      await tick();
      expect(launched, hasLength(3));
      expect(launched.last, contains('去通讯录找'));
      expect(saved, contains('旧提醒：请打开微信。'));
      final weather = runtime.takeReady()!;
      expect(weather.text, '天气结果');
      expect(runtime.takeReady(), isNull);
      last.complete('已找到联系人。');
      await tick();
      expect(runtime.takeReady()!.text, '已找到联系人。');
      expect(runtime.pendingCount, 0);
    },
  );

  test('a new phone instruction invalidates queued old speech', () async {
    final next = Completer<String>();
    var calls = 0;
    final runtime = VoiceCallRuntime(
      cancelRequest: (_) {},
      generateBackend: (_, _, _) =>
          ++calls == 1 ? Future.value('请打开微信。') : next.future,
    );
    addTearDown(runtime.dispose);
    runtime.begin('chat');
    final first = runtime.handleFrontendTool(
      'phone_control',
      {},
      phoneContext(),
      input: '打开微信',
    );
    await tick();
    final old = runtime.takeReady()!;
    runtime.returnReady(old);
    runtime.handleFrontendTool(
      'phone_control',
      {},
      phoneContext(),
      input: '已经打开，继续找联系人',
    );
    expect(runtime.isCurrent(old), isFalse);
    runtime.returnReady(old);
    expect(runtime.hasReadyResult, isFalse);
    final chunks = await runtime
        .frontendStream(
          Stream.value(ToolCallResult(id: 'old-front', output: first)),
        )
        .toList();
    expect(chunks.last, isA<Finish>());
    next.complete('已找到。');
    await tick();
    expect(runtime.takeReady()!.text, '已找到。');
  });

  test(
    'phone tools follow the live call switch without hiding other tools',
    () {
      var enabled = false;
      const phone = {
        'function': {'name': 'phone_control'},
      };
      const search = {
        'function': {'name': 'search_web'},
      };
      final request = VoiceRequestContext(
        config: context().config,
        modelId: 'deepseek-flash',
        messages: [],
        tools: [phone, search],
        canControlPhone: () => enabled,
      );
      expect(request.allowedTools, [search]);
      expect(request.frontendTools, [voiceBackendTool, cancelVoiceTaskTool]);
      enabled = true;
      expect(request.allowedTools, [phone, search]);
      expect(request.frontendTools, [
        voiceBackendTool,
        cancelVoiceTaskTool,
        phone,
      ]);
      enabled = false;
      expect(request.allowedTools, [search]);
      expect(
        VoiceRequestContext(
          config: request.config,
          modelId: request.modelId,
          messages: [],
          tools: [phone, search],
        ).allowedTools,
        [search],
      );
    },
  );
  test(
    'completion saves before delivery and cannot move into another chat',
    () async {
      final write = Completer<String>();
      final runtime = VoiceCallRuntime(
        generateBackend: (_, _, _) async => '查询结果',
      );
      addTearDown(runtime.dispose);
      final savedChats = <String>[];
      final savedTexts = <String>[];
      runtime.persist = (cid, _, text) {
        savedChats.add(cid);
        savedTexts.add(text);
        return write.future;
      };
      runtime.begin('original');
      runtime.ask('查询', context());
      await tick();
      expect(savedChats, ['original']);
      expect(savedTexts, ['查询结果']);
      expect(runtime.hasReadyResult, isFalse);
      expect(runtime.taskStatusMessage!['content'], contains('saving'));
      runtime.begin('other');
      write.complete('saved');
      await tick();
      expect(savedChats, ['original']);
      expect(runtime.hasReadyResult, isFalse);
      expect(runtime.taskStatusMessage, isNull);
    },
  );

  test(
    'concurrent persistence shares one write and a failed write can retry',
    () async {
      final runtime = VoiceCallRuntime();
      addTearDown(runtime.dispose);
      runtime.begin('chat');
      var attempts = 0;
      final write = Completer<String>();
      runtime.persist = (_, _, _) {
        attempts++;
        return attempts == 1 ? write.future : Future.value('saved');
      };
      final result = VoiceBackendResult(
        'id',
        'question',
        'answer',
        false,
        context(),
        conversationId: 'chat',
      );
      final first = runtime.save(result, result.text);
      final second = runtime.save(result, result.text);
      final checkFirst = expectLater(first, throwsStateError);
      final checkSecond = expectLater(second, throwsStateError);
      write.completeError(StateError('offline'));
      await Future.wait([checkFirst, checkSecond]);
      expect(attempts, 1);
      expect(await runtime.save(result, result.text), 'saved');
      expect(await runtime.save(result, result.text), 'saved');
      expect(attempts, 2);
    },
  );
  test(
    'speaks the contextual lead while work runs and prevents a fabricated followup',
    () async {
      final completion = Completer<String>();
      final runtime = VoiceCallRuntime(
        generateBackend: (_, _, _) => completion.future,
      );
      addTearDown(runtime.dispose);
      runtime.begin('chat');
      var followedUp = false;
      Stream<StreamChunk> source() async* {
        final accepted = runtime.handleFrontendTool(
          'ask_backend',
          {
            'task_type': 'general',
            'question': '查明早北京和南京的天气',
            'reply': '两个地方一起看，主要看明早温度和会不会下雨。',
          },
          context(),
          input: '明早北京和南京天气怎么样？',
        );
        yield ToolCallResult(id: 'call', output: jsonEncode(accepted));
        followedUp = true;
        yield const TextDelta(id: 'wrong', text: '查好了，北京晴天。');
      }

      final chunks = await runtime.frontendStream(source()).toList();
      expect(
        chunks.whereType<TextDelta>().single.text,
        '两个地方一起看，主要看明早温度和会不会下雨。',
      );
      expect(chunks.last, isA<Finish>());
      expect(chunks.whereType<AssistantRoundEnd>(), hasLength(1));
      expect(followedUp, isFalse);
      expect(runtime.pendingCount, 1);
      completion.complete('北京多云，南京有雨。');
      await tick();
      expect(runtime.takeReady()!.text, '北京多云，南京有雨。');
    },
  );

  test(
    'phone work may start silently without a generic spoken fallback',
    () async {
      final runtime = VoiceCallRuntime(
        generateBackend: (_, _, _) async => '已打开微信。',
      );
      addTearDown(runtime.dispose);
      runtime.begin('chat');
      final request = VoiceRequestContext(
        config: context().config,
        modelId: 'deepseek-flash',
        messages: [],
        tools: [
          {
            'function': {'name': 'phone_control'},
          },
        ],
        canControlPhone: () => true,
      );
      for (final name in ['ask_backend', 'phone_control']) {
        final accepted = runtime.handleFrontendTool(
          name,
          name == 'ask_backend'
              ? {'task_type': 'phone_control', 'question': '打开微信', 'reply': ''}
              : {'action': 'open_app', 'package_name': 'com.tencent.mm'},
          request,
          input: '打开微信',
        );
        await tick();
        runtime.markDelivered(runtime.takeReady()!);
        expect(runtime.taskStatusMessage, isNull);
        final chunks = await runtime
            .frontendStream(
              Stream.value(ToolCallResult(id: name, output: accepted)),
            )
            .toList();
        expect(chunks.whereType<TextDelta>(), isEmpty);
        expect(chunks.last, isA<Finish>());
      }
    },
  );

  test(
    'delivery removes only the reported task while other work continues',
    () async {
      final first = Completer<String>();
      final second = Completer<String>();
      final runtime = VoiceCallRuntime(
        generateBackend: (_, question, _) =>
            question == '手机操作' ? first.future : second.future,
      );
      addTearDown(runtime.dispose);
      runtime.begin('chat');
      runtime.ask('手机操作', context());
      runtime.ask('其他查询', context());
      first.complete('已打开微信。');
      await tick();
      final result = runtime.takeReady()!;
      runtime.markDelivered(result);
      expect(runtime.taskStatusMessage!['content'], isNot(contains('手机操作')));
      expect(runtime.taskStatusMessage!['content'], contains('其他查询'));
      expect(runtime.pendingCount, 1);
      second.complete('真实结果。');
      await tick();
      expect(runtime.takeReady()!.text, '真实结果。');
    },
  );

  test(
    'a spoken lead is not duplicated and ordinary chat passes through',
    () async {
      final runtime = VoiceCallRuntime(
        generateBackend: (_, _, _) async => '真实结果',
      );
      addTearDown(runtime.dispose);
      runtime.begin('chat');
      final accepted = runtime.handleFrontendTool(
        'ask_backend',
        {'task_type': 'general', 'question': '查天气', 'reply': '重复承接。'},
        context(),
        input: '查天气',
      );
      final chunks = await runtime
          .frontendStream(
            Stream.fromIterable([
              const TextDelta(id: 'lead', text: '我看看明早会不会下雨。'),
              ToolCallResult(id: 'call', output: jsonEncode(accepted)),
            ]),
          )
          .toList();
      expect(chunks.whereType<TextDelta>().map((c) => c.text), ['我看看明早会不会下雨。']);
      final chat = <StreamChunk>[
        const TextDelta(id: 'chat', text: '今天过得怎么样？'),
        const Finish(finishReason: 'stop'),
      ];
      expect(
        await runtime.frontendStream(Stream.fromIterable(chat)).toList(),
        chat,
      );
    },
  );

  test(
    'errors and unknown accepted results do not stop request repair',
    () async {
      final runtime = VoiceCallRuntime();
      addTearDown(runtime.dispose);
      runtime.begin('chat');
      final chunks = <StreamChunk>[
        const ToolCallResult(id: 'a', output: 'not json'),
        const ToolCallResult(id: 'b', output: '{"status":"error"}'),
        const ToolCallResult(
          id: 'c',
          output: '{"status":"accepted","task_id":"unknown"}',
        ),
        const TextDelta(id: 'answer', text: '你想查哪个城市？'),
        const Finish(finishReason: 'stop'),
      ];
      expect(
        await runtime.frontendStream(Stream.fromIterable(chunks)).toList(),
        chunks,
      );
    },
  );

  test(
    'old tools delegate only to chosen backend with shared context and validation',
    () async {
      final fast = context();
      final work = {
        'type': 'function',
        'function': {'name': 'read_file'},
      };
      var foregroundToolCalls = 0;
      final request = VoiceRequestContext(
        config: fast.config,
        modelId: fast.modelId,
        messages: fast.messages,
        tools: [work],
        onToolCall: (_, _, {toolCallId}) async {
          foregroundToolCalls++;
          return '';
        },
        backendConfig: fast.config.copyWith(
          id: 'Relay',
          baseUrl: 'https://relay.example/v1',
        ),
        backendModelId: 'deepseek-v4-flash',
      );
      VoiceRequestContext? received;
      String? question;
      final runtime = VoiceCallRuntime(
        generateBackend: (ctx, text, _) async {
          received = ctx;
          question = text;
          return '完成';
        },
      );
      addTearDown(runtime.dispose);
      runtime.begin('chat');
      for (final args in <Map<String, dynamic>>[
        {},
        {'question': ''},
        {'question': 123},
        {'question': 'a' * 8001},
        {'task_type': 'unknown', 'question': '查天气'},
        {'question': '缺少任务类型'},
      ]) {
        expect(
          runtime.handleFrontendTool(
            'ask_backend',
            args,
            request,
            input: '读取文件',
          )['status'],
          'error',
        );
      }
      expect(
        runtime.handleFrontendTool(
          'unknown',
          {},
          request,
          input: '你好',
        )['error'],
        'unsupported_tool',
      );
      expect(runtime.pendingCount, 0);
      expect(
        runtime.handleFrontendTool(
          'read_file',
          {'path': 'notes.md'},
          request,
          input: '读取笔记',
        )['status'],
        'accepted',
      );
      expect(foregroundToolCalls, 0);
      expect(received!.config.id, 'Relay');
      expect(received!.modelId, 'deepseek-v4-flash');
      expect(received!.messages, same(fast.messages));
      expect(received!.tools, same(request.tools));
      expect(received!.onToolCall, same(request.onToolCall));
      expect(question, contains('读取笔记'));
      expect(question, isNot(contains('notes.md')));
      await tick();
      expect(runtime.takeReady()!.context.config.id, 'Relay');
      expect(
        runtime.handleFrontendTool(
          'ask_backend',
          {'task_type': 'general', 'question': '正确重试'},
          request,
          input: '查询',
        )['status'],
        'accepted',
      );
      await tick();
      runtime.end();
      expect(
        runtime.handleFrontendTool(
          'read_file',
          {},
          request,
          input: '读取',
        )['status'],
        'cancelled',
      );
    },
  );

  test(
    'hangup during acceptance notification prevents launching a backend',
    () async {
      var launches = 0;
      final runtime = VoiceCallRuntime(
        generateBackend: (_, _, _) async {
          launches++;
          return '旧结果';
        },
      );
      addTearDown(runtime.dispose);
      runtime.begin('chat');
      runtime.addListener(runtime.end);
      runtime.ask('查询', context());
      await tick();
      expect(launches, 0);
      expect(runtime.hasReadyResult, isFalse);
    },
  );
  test(
    'backend accepts immediately, keeps chatting, queues results and saves once in same chat',
    () async {
      final completion = Completer<String>();
      final cancellations = <String>[];
      final request = context();
      var writes = 0;
      VoiceRequestContext? receivedContext;
      String? receivedQuestion;
      final runtime = VoiceCallRuntime(
        cancelRequest: cancellations.add,
        generateBackend: (ctx, question, id) {
          receivedContext = ctx;
          receivedQuestion = question;
          return completion.future;
        },
      );
      addTearDown(runtime.dispose);
      runtime.persist = (id, result, text) async {
        writes++;
        return 'existing-chat-message';
      };
      runtime.begin('same-chat');
      expect(runtime.ask('帮我算一下预算', request)['status'], 'accepted');
      expect(runtime.pendingCount, 1);
      expect(receivedContext, same(request));
      expect(
        runtime.taskStatusMessage!['content'],
        contains('"status":"running"'),
      );
      expect(receivedQuestion, '帮我算一下预算');
      runtime.cancelSpeech();
      expect(runtime.pendingCount, 1);
      completion.complete('预算是三百元。');
      await tick();
      expect(runtime.pendingCount, 0);
      final result = runtime.takeReady()!;
      expect(result.conversationId, 'same-chat');
      expect(result.text, '预算是三百元。');
      runtime.returnReady(result);
      expect(runtime.takeReady(), same(result));
      await runtime.save(result, result.text);
      await runtime.save(result, result.text);
      expect(writes, 1);
      expect(cancellations, isEmpty);
    },
  );

  test(
    'explicit cancellation and hangup reject late backend results',
    () async {
      final completions = <Completer<String>>[];
      final cancellations = <String>[];
      final runtime = VoiceCallRuntime(
        cancelRequest: cancellations.add,
        generateBackend: (_, _, _) {
          final completion = Completer<String>();
          completions.add(completion);
          return completion.future;
        },
      );
      addTearDown(runtime.dispose);
      runtime.begin('same-chat');
      final first = runtime.ask('任务一', context());
      expect(runtime.cancelTask('unrelated')['status'], 'error');
      runtime.cancelSpeech();
      expect(cancellations, isEmpty);
      expect(runtime.cancelTask(first['task_id'])['status'], 'cancelled');
      expect(
        runtime.taskStatusMessage!['content'],
        contains('"status":"cancelled"'),
      );
      completions[0].complete('旧结果');
      await tick();
      expect(runtime.hasReadyResult, isFalse);
      runtime.ask('任务二', context());
      runtime.end();
      runtime.begin('another-chat');
      completions[1].complete('晚到结果');
      await tick();
      expect(runtime.hasReadyResult, isFalse);
      expect(cancellations.length, 2);
    },
  );

  test(
    'timeout and failure queue an explicit failure instead of invented text',
    () async {
      for (final failed in [false, true]) {
        final cancellations = <String>[];
        final runtime = VoiceCallRuntime(
          backendTimeout: const Duration(milliseconds: 5),
          cancelRequest: cancellations.add,
          generateBackend: (_, _, _) => failed
              ? Future.error(StateError('offline'))
              : Completer<String>().future,
        );
        runtime.begin('chat');
        runtime.ask('查询', context());
        await Future<void>.delayed(const Duration(milliseconds: 20));
        final result = runtime.takeReady()!;
        expect(result.failed, isTrue);
        expect(result.failureReason, failed ? 'request_failed' : 'timeout');
        expect(
          runtime.taskStatusMessage!['content'],
          contains('"status":"failed"'),
        );
        expect(result.text, isEmpty);
        expect(cancellations, hasLength(1));
        runtime.dispose();
      }
    },
  );

  test(
    'three then five sentences prepare in batches; only exact final transcript can claim',
    () async {
      final drafts = <String>[];
      final cancellations = <String>[];
      final runtime = VoiceCallRuntime(
        cancelRequest: cancellations.add,
        generateDraft: (_, text, _) {
          drafts.add(text);
          return Stream.fromIterable([
            const TextDelta(id: 'answer', text: '准备好的回答。'),
          ]);
        },
      );
      addTearDown(runtime.dispose);
      runtime.prepare = (_, {excludeMessageId}) async => context();
      runtime.begin('chat');
      runtime.preview('第一句。第二句。');
      await tick();
      expect(drafts, isEmpty);
      runtime.preview('第一句。第二句。第三句。第四句');
      await tick();
      expect(drafts, ['第一句。第二句。第三句。']);
      runtime.preview('第一句。第二句。第三句。第四句。');
      await tick();
      expect(drafts.length, 1);
      const finalText = '第一句。第二句。第三句。第四句。第五句。';
      runtime.preview(finalText);
      await tick();
      expect(drafts.last, finalText);
      final finalContext = context(finalText);
      finalContext.messages.last['_kelivo_ctx_segments'] = [
        {'source': 'chatHistory', 'length': finalText.length},
      ];
      final claimed = runtime.claimDraft(finalText, finalContext);
      expect(claimed, isNotNull);
      final chunks = await claimed!.toList();
      expect((chunks.single as TextDelta).text, '准备好的回答。');
      expect(cancellations, hasLength(1));
    },
  );

  test(
    'quiet prepares short requests and corrections or changed history reject stale drafts',
    () async {
      final drafts = <String>[];
      final runtime = VoiceCallRuntime(
        cancelRequest: (_) {},
        generateDraft: (_, text, _) {
          drafts.add(text);
          return Stream.fromIterable([
            const TextDelta(id: 'answer', text: '草稿'),
          ]);
        },
      );
      addTearDown(runtime.dispose);
      runtime.prepare = (_, {excludeMessageId}) async => context();
      runtime.begin('chat');
      const partial = '第一句。第二句。第三句。还有补充';
      runtime.preview(partial, quiet: true);
      await tick();
      expect(drafts.last, partial);
      expect(runtime.claimDraft('$partial改口了', context('$partial改口了')), isNull);
      runtime.preview(partial, quiet: true);
      await tick();
      expect(runtime.claimDraft(partial, context(partial, '记忆已变化')), isNull);
      runtime.preview('$partial，帮我查一下', quiet: true);
      await tick();
      expect(drafts.length, 3);
      expect(runtime.pendingCount, 0);
      const short = '帮我查明早的天气';
      runtime.preview(short, quiet: true);
      await tick();
      expect(drafts.last, short);
    },
  );

  test(
    'speculative tool chunks stay unsent until the final transcript is confirmed',
    () async {
      final runtime = VoiceCallRuntime(
        cancelRequest: (_) {},
        generateDraft: (_, _, _) => Stream.fromIterable([
          const ToolCallStart(id: 'task', toolName: 'ask_backend'),
          const TextDelta(id: 'answer', text: '待确认'),
        ]),
      );
      addTearDown(runtime.dispose);
      runtime.prepare = (_, {excludeMessageId}) async => context();
      runtime.begin('chat');
      const input = '第一句。第二句。第三句。';
      runtime.preview(input);
      await tick();
      expect(runtime.pendingCount, 0);
      final claimed = runtime.claimDraft(input, context(input));
      expect(claimed, isNotNull);
      expect((await claimed!.toList()).first, isA<ToolCallStart>());
      expect(runtime.pendingCount, 0);
    },
  );

  test(
    'claim replays buffered text and streams the rest, without losing chunks',
    () async {
      final stream = StreamController<StreamChunk>();
      final runtime = VoiceCallRuntime(
        cancelRequest: (_) {},
        generateDraft: (_, _, _) => stream.stream,
      );
      addTearDown(runtime.dispose);
      runtime.prepare = (_, {excludeMessageId}) async => context();
      runtime.begin('chat');
      const input = '第一句。第二句。第三句。';
      runtime.preview(input);
      await tick();
      stream.add(const TextDelta(id: 'answer', text: '前半'));
      await tick();
      final result = runtime.claimDraft(input, context(input))!.toList();
      stream.add(const TextDelta(id: 'answer', text: '后半'));
      await stream.close();
      expect(
        (await result).whereType<TextDelta>().map((chunk) => chunk.text).join(),
        '前半后半',
      );
    },
  );

  test(
    'long unpunctuated recognition prepares batches and quiet completes the tail',
    () async {
      final texts = <String>[];
      final runtime = VoiceCallRuntime(
        cancelRequest: (_) {},
        generateDraft: (_, text, _) {
          texts.add(text);
          return const Stream.empty();
        },
      );
      addTearDown(runtime.dispose);
      runtime.prepare = (_, {excludeMessageId}) async => context();
      runtime.begin('chat');
      final input = List.filled(155, '话').join();
      runtime.preview(input.substring(0, 80));
      await tick();
      expect(texts.single.length, 70);
      runtime.preview(input);
      await tick();
      expect(texts.last.length, 140);
      runtime.preview(input, quiet: true);
      await tick();
      expect(texts.last, input);
      expect(runtime.claimDraft(input, context(input)), isNotNull);
    },
  );
}
