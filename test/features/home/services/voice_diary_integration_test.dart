import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:Kelivo/core/models/assistant.dart';
import 'package:Kelivo/core/models/workspace.dart';
import 'package:Kelivo/core/models/workspace_binding.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/mcp_provider.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/utils/mcp_structured_image.dart';
import 'package:Kelivo/core/services/mcp/mcp_tool_service.dart';
import 'package:Kelivo/core/services/workspace/workspace_paths.dart';
import 'package:Kelivo/core/services/workspace/workspace_tools_service.dart';
import 'package:Kelivo/features/home/services/tool_handler_service.dart';
import 'package:Kelivo/features/home/services/voice_call_runtime.dart';
import 'package:Kelivo/features/home/services/voice_conversation_prompt.dart';

import '../../../support/business_test_harness.dart';

void main() {
  for (final responses in [false, true]) {
    testWidgets(
      'voice reads a real diary and repairs stale tools (Responses=$responses)',
      (tester) async {
        final settings = SettingsProvider(createBusinessTestPreferences());
        final assistants = AssistantProvider(
          preferences: createBusinessTestPreferences(),
        );
        final mcp = McpProvider(preferences: createBusinessTestPreferences());
        final toolService = McpToolService();
        addTearDown(settings.dispose);
        addTearDown(assistants.dispose);
        addTearDown(mcp.dispose);
        addTearDown(toolService.dispose);
        await tester.runAsync(
          () => Future.wait([settings.loaded, assistants.loaded]),
        );
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<SettingsProvider>.value(value: settings),
              ChangeNotifierProvider<AssistantProvider>.value(
                value: assistants,
              ),
              ChangeNotifierProvider<McpProvider>.value(value: mcp),
              ChangeNotifierProvider<McpToolService>.value(value: toolService),
            ],
            child: const SizedBox.shrink(),
          ),
        );
        final service = ToolHandlerService(
          contextProvider: tester.element(find.byType(SizedBox)),
        );
        await tester.runAsync(() async {
          final previousOverrides = HttpOverrides.current;
          HttpOverrides.global = null;
          final root = await Directory.systemTemp.createTemp('kelivo_diary_');
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          final runtime = VoiceCallRuntime();
          try {
            final diary = File('${root.path}/diary/2026-10-14.md');
            await diary.parent.create();
            const contents = '日记测试：今天完成散步，晚饭吃了米饭。';
            await diary.writeAsString(contents);
            final now = DateTime.now();
            final workspace = WorkspaceToolContext(
              workspace: Workspace(
                id: 'diary-test',
                name: 'Diary',
                kind: WorkspaceKind.linked,
                hostPath: root.path,
                createdAt: now,
                updatedAt: now,
              ),
              binding: const WorkspaceBinding(workspaceId: 'diary-test'),
              paths: WorkspacePaths.native(
                workspaceHostRoot: root.path,
                sessionHostDir: root.path,
                skillsHostDir: root.path,
              ),
              sessionDir: root,
              outputsDir: Directory('${root.path}/outputs')..createSync(),
            );
            final assistant = Assistant(id: 'reader', name: 'Reader');
            final handler = service.buildToolCallHandler(
              settings,
              assistant,
              workspaceContext: workspace,
              conversationId: 'diary-chat',
            )!;
            // This is the text-mode route used after hanging up. History still has ask_backend.
            final stale =
                jsonDecode(
                      ClientToolResult.fromHandler(
                        await handler('ask_backend', {'question': '读日记'}),
                      ).content,
                    )
                    as Map;
            expect(stale['error'], 'unsupported_tool');
            expect(stale.toString(), contains('No operation was executed'));

            var requests = 0;
            final serverErrors = <Object>[];
            server.listen((request) async {
              try {
                final body =
                    jsonDecode(await utf8.decoder.bind(request).join()) as Map;
                final tools = (body['tools'] as List).map(
                  (t) => t['name'] ?? t['function']['name'],
                );
                expect(tools, contains('read_file'));
                expect(tools, isNot(contains('ask_backend')));
                expect(body['thinking'], {'type': 'enabled'});
                requests++;
                final messages = body[responses ? 'input' : 'messages'] as List;
                final lastResult =
                    messages.last[responses ? 'output' : 'content'];
                if (requests == 2) {
                  expect(lastResult, contains('unsupported_tool'));
                }
                if (requests == 3) {
                  expect(lastResult, contains(contents));
                }
                request.response.headers.contentType = ContentType.json;
                request.response.write(
                  jsonEncode(
                    responses
                        ? {
                            'id': 'response-$requests',
                            'status': 'completed',
                            'output': [
                              if (requests < 3)
                                {
                                  'type': 'function_call',
                                  'id': 'item-$requests',
                                  'call_id': 'diary-$requests',
                                  'name': requests == 1
                                      ? 'ask_backend'
                                      : 'read_file',
                                  'arguments': jsonEncode(
                                    requests == 1
                                        ? {'question': '读取日记'}
                                        : {'path': diary.path},
                                  ),
                                }
                              else
                                {
                                  'type': 'message',
                                  'role': 'assistant',
                                  'id': 'answer',
                                  'content': [
                                    {'type': 'output_text', 'text': contents},
                                  ],
                                },
                            ],
                          }
                        : {
                            'choices': [
                              {
                                'message': requests < 3
                                    ? {
                                        'role': 'assistant',
                                        'tool_calls': [
                                          {
                                            'id': 'diary-$requests',
                                            'type': 'function',
                                            'function': {
                                              'name': requests == 1
                                                  ? 'ask_backend'
                                                  : 'read_file',
                                              'arguments': jsonEncode(
                                                requests == 1
                                                    ? {'question': '读取日记'}
                                                    : {'path': diary.path},
                                              ),
                                            },
                                          },
                                        ],
                                      }
                                    : {
                                        'role': 'assistant',
                                        'content': contents,
                                      },
                                'finish_reason': requests < 3
                                    ? 'tool_calls'
                                    : 'stop',
                              },
                            ],
                          },
                  ),
                );
              } catch (error) {
                serverErrors.add(error);
                request.response.statusCode = 500;
              } finally {
                await request.response.close();
              }
            });
            final config = ProviderConfig(
              id: 'diary-provider',
              name: 'Diary provider',
              enabled: true,
              apiKey: 'fixture',
              providerType: ProviderKind.openai,
              useResponseApi: responses,
              baseUrl: 'http://127.0.0.1:${server.port}/v1',
              models: ['deepseek-flash'],
            );
            final ready = Completer<void>();
            runtime.addListener(() {
              if (runtime.hasReadyResult && !ready.isCompleted) {
                ready.complete();
              }
            });
            runtime.begin('diary-chat');
            final accepted = runtime.handleFrontendTool(
              'ask_backend',
              {
                'task_type': 'general',
                'question': '读取最近的日记',
                'reply': '我看看昨天记了些什么。',
              },
              VoiceRequestContext(
                config: config,
                modelId: 'deepseek-flash',
                messages: [
                  {'role': 'system', 'content': voiceConversationPrompt},
                  {'role': 'user', 'content': '查日记'},
                ],
                tools: service.buildToolDefinitions(
                  settings,
                  assistant,
                  'diary-provider',
                  'deepseek-flash',
                  false,
                  isToolModel: (_, _) => true,
                  workspaceContext: workspace,
                ),
                onToolCall: handler,
              ),
              input: '查日记',
            );
            expect(accepted['status'], 'accepted');
            await ready.future.timeout(const Duration(seconds: 10));
            expect(serverErrors, isEmpty);
            final result = runtime.takeReady()!;
            expect(result.failed, isFalse);
            expect(result.text, contents);
            expect(requests, 3);
          } finally {
            runtime.dispose();
            await server.close(force: true);
            await root.delete(recursive: true);
            HttpOverrides.global = previousOverrides;
          }
        });
      },
    );
  }
}
