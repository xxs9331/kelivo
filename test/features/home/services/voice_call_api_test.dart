import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/models/reasoning_request.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/chat_api_service.dart';
import 'package:Kelivo/core/services/api/stream/stream_chunk.dart';
import 'package:Kelivo/features/home/services/voice_call_runtime.dart';
import 'package:Kelivo/features/home/services/voice_conversation_prompt.dart';
import 'package:Kelivo/utils/mcp_structured_image.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final mode in [
    'off',
    'on',
    'typed',
    'revoke',
    'general',
    'supersede',
    'supersede_error',
  ]) {
    test(
      'thinking phone requests preserve permissions and continuation ($mode)',
      () async {
        final continuation = mode.startsWith('supersede');
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        var enabled = mode != 'off';
        final bodies = <Map>[];
        server.listen((request) async {
          final body =
              jsonDecode(await utf8.decoder.bind(request).join()) as Map;
          bodies.add(body);
          final toolTurn =
              bodies.length == 1 || (mode == 'revoke' && bodies.length == 2);
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({
              'choices': [
                {
                  'message': toolTurn
                      ? {
                          'role': 'assistant',
                          'tool_calls': [
                            {
                              'id': 'phone-${bodies.length}',
                              'type': 'function',
                              'function': {
                                'name': 'phone_control',
                                'arguments': jsonEncode({
                                  'action': bodies.length == 1
                                      ? 'read_screen'
                                      : 'home',
                                }),
                              },
                            },
                          ],
                        }
                      : {'role': 'assistant', 'content': '操作结果。'},
                  'finish_reason': toolTurn ? 'tool_calls' : 'stop',
                },
              ],
            }),
          );
          await request.response.close();
        });
        final config = ProviderConfig(
          id: 'thinking',
          name: 'thinking',
          enabled: true,
          apiKey: 'fixture',
          providerType: ProviderKind.openai,
          baseUrl: 'http://127.0.0.1:${server.port}/v1',
          models: ['deepseek-flash'],
        );
        final calls = <String>[];
        final nativeStarted = Completer<void>();
        final nativeReturned = Completer<void>();
        final saved = <VoiceBackendResult>[];
        final runtime = VoiceCallRuntime();
        if (continuation) {
          runtime.persist = (_, result, _) async {
            saved.add(result);
            return 'saved-${saved.length}';
          };
        }
        addTearDown(runtime.dispose);
        runtime.begin('same-call');
        final done = Completer<void>();
        runtime.addListener(() {
          if (runtime.hasReadyResult && !done.isCompleted) done.complete();
        });
        final context = VoiceRequestContext(
          config: config,
          modelId: 'fast',
          backendConfig: config,
          backendModelId: 'deepseek-flash',
          messages: [
            {'role': 'system', 'content': '共享记忆'},
          ],
          tools: const [
            {
              'type': 'function',
              'function': {
                'name': 'phone_control',
                'parameters': {'type': 'object'},
              },
            },
          ],
          canControlPhone: () => enabled,
          onToolCall: (_, args, {toolCallId}) async {
            calls.add(args['action'] as String);
            if (mode == 'revoke') enabled = false;
            if (continuation) {
              nativeStarted.complete();
              await nativeReturned.future;
              if (mode == 'supersede_error') {
                throw StateError('native outcome unknown');
              }
            }
            final output = jsonEncode({
              'package_name': 'com.tencent.mm',
              'nodes': [
                {'text': 'private-contact-text'},
              ],
              'diagnostics': {
                'device_locked': false,
                'screen_on': true,
                'node_count': 1,
              },
            });
            return mode == 'typed' ? ClientToolResult(output) : output;
          },
        );
        runtime.handleFrontendTool(
          'ask_backend',
          {
            'task_type': mode == 'general' ? 'general' : 'phone_control',
            'question': '操作手机',
          },
          context,
          input: '帮我操作手机',
        );
        if (continuation) {
          await nativeStarted.future.timeout(const Duration(seconds: 5));
          runtime.handleFrontendTool(
            'ask_backend',
            {
              'task_type': 'phone_control',
              'question': '已经打开，去通讯录找联系人',
              'reply': '',
            },
            context,
            input: '已经打开，去通讯录找联系人',
          );
          await Future<void>.delayed(const Duration(milliseconds: 20));
          expect(bodies, hasLength(1));
          nativeReturned.complete();
        }
        await done.future.timeout(const Duration(seconds: 5));
        expect(
          calls,
          mode == 'off' || mode == 'general' ? isEmpty : ['read_screen'],
        );
        expect(bodies.first['thinking'], {'type': 'enabled'});
        expect(bodies.first['tools'] != null, mode != 'off');
        if (mode == 'off' || mode == 'revoke' || mode == 'general') {
          final results = (bodies.last['messages'] as List).where(
            (message) => message['role'] == 'tool',
          );
          expect(
            results.any(
              (message) => message['content'].toString().contains(
                mode == 'general' ? 'phone_task_required' : 'permission_denied',
              ),
            ),
            isTrue,
          );
        }
        final result = runtime.takeReady()!;
        expect(result.conversationId, 'same-call');
        expect(result.phoneTask, mode != 'general');
        final trace = continuation ? saved.first : result;
        expect(
          trace.phoneCalls,
          mode == 'off' || mode == 'general' ? isEmpty : hasLength(1),
        );
        if (mode == 'supersede_error') {
          expect(trace.phoneCalls.single['error'], 'request_failed');
          expect(trace.phoneCalls.single['outcome_unknown'], isTrue);
        } else if (mode != 'off' && mode != 'general') {
          expect(trace.phoneCalls.single['package_name'], 'com.tencent.mm');
          expect(trace.phoneCalls.single['node_count'], 1);
          expect(trace.phoneCalls.single['device_locked'], isFalse);
          expect(
            jsonEncode(trace.phoneCalls),
            isNot(contains('private-contact-text')),
          );
        }
        if (continuation) {
          expect(bodies, hasLength(2));
          expect(
            jsonEncode(bodies.last['messages']),
            contains(
              mode == 'supersede_error' ? 'outcome_unknown' : 'com.tencent.mm',
            ),
          );
          expect(
            jsonEncode(bodies.last['messages']),
            isNot(contains('private-contact-text')),
          );
          expect(
            (bodies.last['messages'] as List).last['content'],
            contains('去通讯录'),
          );
          expect(runtime.isCurrent(saved.first), isFalse);
        }
      },
    );
  }
  for (final confirm in [true, false]) {
    test(
      'speculative lookup cannot run tools until final confirmation ($confirm)',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        var requests = 0;
        final received = Completer<void>();
        server.listen((request) async {
          final body =
              jsonDecode(await utf8.decoder.bind(request).join()) as Map;
          expect(request.headers.value('x-voice'), 'same-options');
          expect(body['seed'], isNull);
          expect(body['tools'], [voiceBackendTool, cancelVoiceTaskTool]);
          expect(body['thinking'], {'type': 'disabled'});
          requests++;
          request.response.headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          );
          request.response.write(
            'data: ${jsonEncode({
              'choices': [
                {
                  'delta': {
                    'role': 'assistant',
                    'tool_calls': [
                      {
                        'index': 0,
                        'id': 'lookup',
                        'type': 'function',
                        'function': {
                          'name': 'ask_backend',
                          'arguments': jsonEncode({'task_type': 'general', 'question': '查询北京明早天气', 'reply': '明早出门的话，温度和下雨都得看看。'}),
                        },
                      },
                    ],
                  },
                  'finish_reason': 'tool_calls',
                },
              ],
            })}\n\ndata: [DONE]\n\n',
          );
          await request.response.close();
          if (!received.isCompleted) received.complete();
        });
        final config = ProviderConfig(
          id: 'Direct',
          name: 'Direct',
          enabled: true,
          apiKey: 'fixture',
          providerType: ProviderKind.openai,
          baseUrl: 'http://127.0.0.1:${server.port}/v1',
          models: ['deepseek-flash'],
        );
        var backendCalls = 0;
        final work = Completer<String>();
        final runtime = VoiceCallRuntime(
          generateBackend: (_, _, _) {
            backendCalls++;
            return work.future;
          },
        );
        addTearDown(runtime.dispose);
        final prepared = VoiceRequestContext(
          config: config,
          modelId: 'deepseek-flash',
          messages: [
            {'role': 'system', 'content': voiceConversationPrompt},
          ],
          tools: [],
          headers: {'X-Voice': 'same-options'},
          body: {'seed': 42},
        );
        runtime.prepare = (_, {excludeMessageId}) async => prepared;
        runtime.begin('chat');
        const input = '帮我查北京明早的天气';
        runtime.preview(input, quiet: true);
        await received.future.timeout(const Duration(seconds: 5));
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(backendCalls, 0);
        if (confirm) {
          final context = VoiceRequestContext(
            config: config,
            modelId: 'deepseek-flash',
            messages: [
              ...prepared.messages,
              {'role': 'user', 'content': input},
            ],
            tools: [],
            headers: prepared.headers,
            body: prepared.body,
          );
          final stream = runtime.claimDraft(input, context)!;
          final chunks = await runtime
              .frontendStream(stream)
              .toList()
              .timeout(const Duration(seconds: 5));
          expect(backendCalls, 1);
          expect(
            chunks.whereType<TextDelta>().single.text,
            '明早出门的话，温度和下雨都得看看。',
          );
          work.complete('北京明早多云。');
        } else {
          runtime.end();
          await Future<void>.delayed(const Duration(milliseconds: 30));
          expect(backendCalls, 0);
          expect(runtime.hasReadyResult, isFalse);
        }
        expect(requests, 1);
      },
    );
  }
  for (final phone in [false, true]) {
    test(
      'frontend tool delegates only to thinking provider (phone=$phone)',
      () async {
        final fast = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final slow = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => fast.close(force: true));
        addTearDown(() => slow.close(force: true));
        final fastBodies = <Map<String, dynamic>>[];
        final slowBodies = <Map<String, dynamic>>[];
        final toolName = phone ? 'phone_control' : 'read_file';
        final arguments = phone
            ? {'action': 'open_app', 'package_name': 'com.tencent.mm'}
            : {'path': 'notes.md'};
        final tool = {
          'type': 'function',
          'function': {
            'name': toolName,
            'parameters': {'type': 'object'},
          },
        };
        void serve(HttpServer server, List<Map<String, dynamic>> bodies) {
          server.listen((request) async {
            bodies.add(
              jsonDecode(await utf8.decoder.bind(request).join())
                  as Map<String, dynamic>,
            );
            expect(
              request.headers.value('authorization'),
              server == fast ? 'Bearer fast-key' : 'Bearer slow-key',
            );
            request.response.headers.contentType = ContentType.json;
            request.response.write(
              jsonEncode({
                'choices': [
                  {
                    'message': bodies.length == 1
                        ? {
                            'role': 'assistant',
                            'tool_calls': [
                              {
                                'id': 'read-call',
                                'type': 'function',
                                'function': {
                                  'name': toolName,
                                  'arguments': jsonEncode({
                                    ...arguments,
                                    if (server == fast)
                                      'reply': '这份笔记我看看，帮你找重点。',
                                  }),
                                },
                              },
                            ],
                          }
                        : {'role': 'assistant', 'content': '完成。'},
                    'finish_reason': bodies.length == 1 ? 'tool_calls' : 'stop',
                  },
                ],
              }),
            );
            await request.response.close();
          });
        }

        serve(fast, fastBodies);
        serve(slow, slowBodies);
        ProviderConfig config(String id, HttpServer server, String key) =>
            ProviderConfig(
              id: id,
              name: id,
              enabled: true,
              apiKey: key,
              baseUrl: 'http://127.0.0.1:${server.port}/v1',
              providerType: ProviderKind.openai,
              models: ['deepseek-flash'],
            );
        final fastConfig = config('Direct', fast, 'fast-key');
        final slowConfig = config('Relay', slow, 'slow-key');
        const memory = {'role': 'system', 'content': '同一份长期记忆和工作区'};
        final runtime = VoiceCallRuntime();
        addTearDown(runtime.dispose);
        runtime.begin('same-chat');
        final done = Completer<void>();
        runtime.addListener(() {
          if (runtime.hasReadyResult && !done.isCompleted) done.complete();
        });
        var actualToolCalls = 0;
        String? actualName;
        Map<String, dynamic>? actualArguments;
        String? actualCallId;
        final context = VoiceRequestContext(
          config: fastConfig,
          modelId: 'deepseek-flash',
          backendConfig: slowConfig,
          backendModelId: 'deepseek-flash',
          messages: [
            memory,
            {'role': 'system', 'content': voiceConversationPrompt},
            {'role': 'user', 'content': '读笔记'},
          ],
          tools: [tool],
          canControlPhone: () => phone,
          onToolCall: (name, arguments, {toolCallId}) async {
            actualToolCalls++;
            actualName = name;
            actualArguments = arguments;
            actualCallId = toolCallId;
            return '笔记内容';
          },
        );
        final frontChunks = await runtime
            .frontendStream(
              ChatApiService.sendMessageStream(
                config: fastConfig,
                modelId: 'deepseek-flash',
                messages: context.messages,
                reasoning: ReasoningRequest.off,
                clientToolsOnly: true,
                tools: context.frontendTools,
                stream: false,
                onToolCall: (name, arguments, {toolCallId}) async => jsonEncode(
                  runtime.handleFrontendTool(
                    name,
                    arguments,
                    context,
                    input: '读笔记',
                  ),
                ),
              ),
            )
            .toList();
        await done.future.timeout(const Duration(seconds: 5));
        expect(actualToolCalls, 1);
        expect(actualName, toolName);
        expect(actualArguments, arguments);
        expect(actualCallId, startsWith('voice-backend-'));
        expect(fastBodies, hasLength(1));
        expect(
          frontChunks.whereType<TextDelta>().single.text,
          '这份笔记我看看，帮你找重点。',
        );
        expect(slowBodies, hasLength(2));
        expect(fastBodies.first['thinking'], {'type': 'disabled'});
        expect(fastBodies.first['tools'], context.frontendTools);
        expect(slowBodies.first['thinking'], {'type': 'enabled'});
        expect(slowBodies.first['tools'], [tool]);
        expect(slowBodies.first['messages'].first, memory);
        final result = runtime.takeReady()!;
        expect(result.failed, isFalse);
        expect(result.context.config.id, 'Relay');
      },
    );
  }
  test(
    'actual requests keep frontend tools isolated and backend thinking on with shared memory',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final bodies = <Map<String, dynamic>>[];
      server.listen((request) async {
        bodies.add(
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, dynamic>,
        );
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'choices': [
              {
                'message': bodies.length == 2
                    ? {
                        'role': 'assistant',
                        'tool_calls': [
                          {
                            'id': 'call-1',
                            'type': 'function',
                            'function': {
                              'name': 'workspace_read_file',
                              'arguments': '{}',
                            },
                          },
                          {
                            'id': 'call-speech',
                            'type': 'function',
                            'function': {
                              'name': 'text_to_speech',
                              'arguments': '{}',
                            },
                          },
                          {
                            'id': 'call-question',
                            'type': 'function',
                            'function': {
                              'name': 'ask_user_input_v0',
                              'arguments': '{}',
                            },
                          },
                        ],
                      }
                    : {'role': 'assistant', 'content': '完成。'},
                'finish_reason': bodies.length == 2 ? 'tool_calls' : 'stop',
              },
            ],
          }),
        );
        await request.response.close();
      });
      final config = ProviderConfig(
        id: 'DeepSeek',
        name: 'DeepSeek',
        enabled: true,
        apiKey: 'fixture',
        baseUrl: 'http://127.0.0.1:${server.port}/v1',
        providerType: ProviderKind.openai,
        models: ['deepseek-flash'],
        customBody: [
          {'key': 'thinking', 'value': '{"type":"enabled"}'},
        ],
        modelOverrides: {
          'deepseek-flash': {
            'builtInTools': ['search'],
          },
        },
      );
      const memory = {'role': 'system', 'content': '记住用户以前说过的偏好。'};
      const workTool = {
        'type': 'function',
        'function': {
          'name': 'workspace_read_file',
          'description': '读取现有工作区',
          'parameters': {'type': 'object'},
        },
      };
      const speechTool = {
        'type': 'function',
        'function': {
          'name': 'text_to_speech',
          'parameters': {'type': 'object'},
        },
      };
      const askTool = {
        'type': 'function',
        'function': {
          'name': 'ask_user_input_v0',
          'parameters': {'type': 'object'},
        },
      };
      await ChatApiService.sendMessageStream(
        config: config,
        modelId: 'deepseek-flash',
        messages: [
          memory,
          {'role': 'user', 'content': '你好'},
        ],
        reasoning: ReasoningRequest.off,
        clientToolsOnly: true,
        tools: [voiceBackendTool],
        extraBody: {
          'tools': [workTool],
          'thinking': {'type': 'enabled'},
        },
        stream: false,
      ).toList();
      expect(bodies.first['thinking'], {'type': 'disabled'});
      expect(bodies.first['tools'], [voiceBackendTool]);
      final runtime = VoiceCallRuntime();
      String? handledCallId;
      addTearDown(runtime.dispose);
      runtime.begin('same-chat');
      final done = Completer<void>();
      runtime.addListener(() {
        if (runtime.hasReadyResult && !done.isCompleted) done.complete();
      });
      runtime.ask(
        '读取工作区并总结',
        VoiceRequestContext(
          config: config,
          modelId: 'deepseek-flash',
          messages: [
            memory,
            {'role': 'system', 'content': voiceConversationPrompt},
            {'role': 'user', 'content': '读取工作区并总结'},
          ],
          tools: [workTool, speechTool, askTool],
          body: {
            'thinking': {'type': 'disabled'},
          },
          onToolCall: (_, _, {toolCallId}) async {
            handledCallId = toolCallId;
            return 'fixture';
          },
        ),
      );
      await done.future.timeout(const Duration(seconds: 5));
      expect(runtime.takeReady()!.failed, isFalse);
      final backend = bodies.last;
      expect(backend['thinking'], {'type': 'enabled'});
      expect(
        (backend['tools'] as List).any(
          (tool) => tool['function']?['name'] == 'workspace_read_file',
        ),
        isTrue,
      );
      expect((backend['messages'] as List).first, memory);
      expect(
        (backend['messages'] as List).any(
          (message) => message['content'] == voiceConversationPrompt,
        ),
        isFalse,
      );
      expect(bodies.length, 3);
      expect(handledCallId, startsWith('voice-backend-'));
      expect(handledCallId, endsWith(':call-1'));
      final deferred = (backend['messages'] as List).where(
        (message) =>
            message['role'] == 'tool' &&
            (message['content'] ?? '').toString().contains(
              'deferred_to_voice_reply',
            ),
      );
      expect(deferred, hasLength(2));
    },
  );
}
