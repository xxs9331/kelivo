import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/conversation.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/services/sync/server_chat_store.dart';
import 'package:Kelivo/core/services/sync/sync_api_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late ChatDatabaseRepository repository;
  late Directory directory;
  late ServerChatStore store;
  late Future<http.Response> Function(http.Request) respond;
  late SyncApiClient Function() apiFactory;
  late List<http.Request> requests;
  late Map<String, Map<String, Object>> receipts;
  late bool active, loseReceipt, cancelled, rejectAuthentication, remoteHistory;
  late int sequence;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('kelivo_scheduled_sync_');
    repository = ChatDatabaseRepository(AppDatabase(NativeDatabase.memory()));
    await repository.ensureReady();
    active = true;
    loseReceipt = cancelled = rejectAuthentication = remoteHistory = false;
    sequence = 0;
    requests = [];
    receipts = {};
    respond = (request) async {
      requests.add(request);
      if (rejectAuthentication) {
        return http.Response('{"error":{"code":"invalid_token"}}', 401);
      }
      if (request.url.path == '/v1/chat/activate') {
        return http.Response('{}', 200);
      }
      if (request.url.path == '/v1/chat/commit') {
        final body = jsonDecode(request.body) as Map;
        final receipt = receipts.putIfAbsent(
          body['changeId'] as String,
          () => {
            'records': [
              for (final raw in body['records'] as List)
                {
                  ...raw as Map,
                  'serverSeq': ++sequence,
                  'updatedAt': 1,
                  'originDevice': 'phone',
                },
            ],
          },
        );
        if (loseReceipt) {
          loseReceipt = false;
          throw const SocketException('server accepted; receipt was lost');
        }
        return http.Response(jsonEncode(receipt), 200);
      }
      if (remoteHistory) {
        return http.Response(
          jsonEncode({
            'changes': [
              {
                'kind': 'conversation',
                'id': 'remote',
                'updatedAt': 1,
                'deleted': false,
                'originDevice': 'desktop',
                'serverSeq': 1,
                'payload': {
                  ...Conversation(id: 'remote', title: 'Existing').toJson(),
                  'selectedRevisions': <String, String>{},
                },
              },
            ],
            'nextCursor': 1,
            'hasMore': false,
          }),
          200,
        );
      }
      return http.Response('{"error":{"code":"history_unavailable"}}', 503);
    };
    apiFactory = () => SyncApiClient(
      'https://example.com',
      deviceId: 'phone',
      client: MockClient(respond),
    );
    store = ServerChatStore(
      repository: repository,
      directory: directory,
      api: () => apiFactory(),
      serverId: () => 'server',
      active: () => active,
      enabled: () => true,
      loaded: Future.value(),
      backup: () async => fail('A new task must not migrate old history'),
      onChanged: () async {},
      isBlocked: () => false,
    );
    repository.writeAuthority = store;
  });

  tearDown(() async {
    active = false;
    await repository.close();
    await directory.delete(recursive: true);
  });

  test(
    'interrupted initial pull resumes after the last applied page',
    () async {
      final cursors = <String?>[];
      var activations = 0;
      var interrupted = false;
      respond = (request) async {
        if (request.url.path == '/v1/chat/activate') {
          activations++;
          return http.Response('{}', 200);
        }
        expect(request.url.path, '/v1/changes');
        final cursor = request.url.queryParameters['cursor'];
        cursors.add(cursor);
        if (cursor == '1' && !interrupted) {
          interrupted = true;
          throw const SocketException('disconnected after first page');
        }
        final first = cursor == '0';
        return http.Response(
          jsonEncode({
            'changes': first
                ? [
                    {
                      'kind': 'conversation',
                      'id': 'remote',
                      'updatedAt': 1,
                      'deleted': false,
                      'originDevice': 'desktop',
                      'serverSeq': 1,
                      'payload': {
                        ...Conversation(
                          id: 'remote',
                          title: 'Existing',
                        ).toJson(),
                        'selectedRevisions': <String, String>{},
                      },
                    },
                  ]
                : [],
            'nextCursor': 1,
            'hasMore': first,
          }),
          200,
        );
      };
      ServerChatStore open() => ServerChatStore(
        repository: repository,
        directory: directory,
        api: apiFactory,
        serverId: () => 'server',
        active: () => true,
        enabled: () => true,
        loaded: Future.value(),
        backup: () async {},
        onChanged: () async {},
        isBlocked: () => false,
      );
      await expectLater(open().refresh(), throwsA(isA<SocketException>()));
      expect(await repository.syncState('serverChatReady'), isNull);
      expect(await repository.syncState('cursor'), '1');
      final resumed = open();
      await resumed.refresh();
      expect(cursors, ['0', '1', '1', '1']);
      expect(activations, 1);
      expect(await repository.syncState('serverChatReady'), 'server');
      expect((await repository.getConversation('remote'))!.title, 'Existing');
      await resumed.resumeFromLocal();
      expect(await repository.syncState('serverChatImported'), isNull);
    },
  );

  test(
    'new task creates a confirmed conversation without any old history',
    () async {
      expect(await repository.getConversationCount(), 0);
      await store.runScheduled(
        () async {
          await repository.putConversation(
            Conversation(id: 'new', title: 'Task'),
          );
          expect((await repository.getConversation('new'))!.title, 'Task');
          expect(
            await repository.syncState('record:conversation:new'),
            isNotNull,
          );
          active = false;
        },
        newConversation: true,
        cancelled: () => cancelled,
      );
      expect(requests.map((request) => request.url.path), [
        '/v1/chat/activate',
        '/v1/chat/commit',
      ]);
      expect(await repository.syncState('serverChatReady'), isNull);
    },
  );

  for (final restart in [false, true]) {
    test(
      'scheduled checkpoints coalesce and finish (restart=$restart)',
      () async {
        final conversation = Conversation(id: 'c', title: 'task');
        final message = ChatMessage(
          id: 'm',
          role: 'assistant',
          conversationId: 'c',
          isStreaming: true,
        );
        await store.runScheduled(
          () async {
            await repository.putConversation(conversation);
            await repository.appendLinearMessageToConversation(
              conversation: conversation,
              message: message,
            );
            final count = receipts.length;
            for (var i = 0; i < 40; i++) {
              await repository.updateStreamingCheckpoint(
                message.copyWith(content: 'step $i'),
                [],
              );
            }
            expect(receipts.length, count);
            expect((await repository.getMessage('m'))!.content, 'step 39');
            if (!restart) {
              await repository.updateStreamingCheckpoint(
                message.copyWith(content: 'answer', isStreaming: false),
                [],
              );
              expect(receipts.length, count + 1);
            }
            active = false;
          },
          newConversation: true,
          cancelled: () => false,
        );
        if (restart) {
          await runZoned(
            repository.resetStaleStreamingState,
            zoneValues: {repository: true},
          );
          final reopened = ServerChatStore(
            repository: repository,
            directory: directory,
            api: apiFactory,
            serverId: () => 'server',
            active: () => active,
            enabled: () => true,
            loaded: Future.value(),
            backup: () async {},
            onChanged: () async {},
            isBlocked: () => false,
          );
          repository.writeAuthority = reopened;
          active = true;
          await reopened.runScheduled(
            () async {
              await repository.putConversation(
                Conversation(id: 'next', title: 'next'),
              );
              active = false;
            },
            newConversation: true,
            cancelled: () => false,
          );
        }
        final sent = receipts.values
            .expand((r) => r['records'] as List)
            .where((r) => r['id'] == 'm')
            .toList();
        expect(sent.length, 2);
        expect(sent.last['payload']['isStreaming'], false);
        expect(
          sent.last['payload']['parts'][0]['payload'],
          restart ? 'step 39' : 'answer',
        );
        expect(
          await repository.syncStateWithPrefix('scheduledCheckpoint:'),
          isEmpty,
        );
      },
    );
  }

  test(
    'lost receipt retries the same change without rerunning the task',
    () async {
      loseReceipt = true;
      var executions = 0;
      await store.runScheduled(
        () async {
          executions++;
          await repository.putConversation(
            Conversation(id: 'once', title: 'Once'),
          );
          active = false;
        },
        newConversation: true,
        cancelled: () => cancelled,
      );
      final commits = requests
          .where((r) => r.url.path == '/v1/chat/commit')
          .toList();
      expect(commits, hasLength(2));
      expect(commits.first.body, commits.last.body);
      expect(receipts, hasLength(1));
      expect(executions, 1);
      expect(await repository.getConversationCount(), 1);
      expect(
        await File('${directory.path}/server-chat-request.json').exists(),
        isFalse,
      );
    },
  );

  test(
    'continuation waits for synchronized history before invoking the task',
    () async {
      await repository.setSyncState('serverChatReady', 'server');
      remoteHistory = true;
      await store.runScheduled(
        () async {
          expect(
            (await repository.getConversation('remote'))!.title,
            'Existing',
          );
          active = false;
        },
        newConversation: false,
        cancelled: () => cancelled,
      );
      expect(requests.single.url.path, '/v1/changes');
    },
  );

  test('new task preserves the different-server safety check', () async {
    await repository.setSyncState('serverChatReady', 'another-server');
    await expectLater(
      store.runScheduled(
        () async {
          try {
            await repository.putConversation(
              Conversation(id: 'wrong-server', title: 'Task'),
            );
          } finally {
            active = false;
          }
        },
        newConversation: true,
        cancelled: () => cancelled,
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'server_chat_other_server',
        ),
      ),
    );
    expect(requests, isEmpty);
    expect(await repository.getConversationCount(), 0);
  });

  test('authentication failures do not retry or start model work', () async {
    rejectAuthentication = true;
    var modelCalls = 0;
    await expectLater(
      store.runScheduled(
        () async {
          try {
            await repository.putConversation(
              Conversation(id: 'denied', title: 'Task'),
            );
            modelCalls++;
          } finally {
            active = false;
          }
        },
        newConversation: true,
        cancelled: () => cancelled,
      ),
      throwsA(isA<SyncApiException>().having((e) => e.status, 'status', 401)),
    );
    expect(requests, hasLength(1));
    expect(modelCalls, 0);
    expect(await repository.getConversationCount(), 0);
  });

  test(
    'cancellation stops request retries and retains uncertain receipt recovery',
    () async {
      final original = respond;
      respond = (request) async {
        if (request.url.path == '/v1/chat/commit') {
          cancelled = true;
          loseReceipt = true;
        }
        return original(request);
      };
      await expectLater(
        store.runScheduled(
          () async {
            try {
              await repository.putConversation(
                Conversation(id: 'cancelled', title: 'Task'),
              );
            } finally {
              active = false;
            }
          },
          newConversation: true,
          cancelled: () => cancelled,
        ),
        throwsStateError,
      );
      expect(
        requests.where((r) => r.url.path == '/v1/chat/commit'),
        hasLength(1),
      );
      expect(
        await File('${directory.path}/server-chat-request.json').exists(),
        isTrue,
      );
      expect(await repository.getConversationCount(), 0);
    },
  );

  test('new task interrupts a stalled background history pull', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final pulling = Completer<void>();
    final activating = Completer<void>();
    server.listen((incoming) async {
      if (incoming.uri.path == '/v1/changes') {
        if (!pulling.isCompleted) pulling.complete();
        return;
      }
      if (incoming.uri.path == '/v1/chat/activate' && !activating.isCompleted) {
        activating.complete();
      }
      final request = http.Request(
        incoming.method,
        Uri.parse('http://127.0.0.1:${server.port}${incoming.uri.path}'),
      )..body = await utf8.decoder.bind(incoming).join();
      final response = await respond(request);
      incoming.response.headers.contentType = ContentType.json;
      incoming.response.statusCode = response.statusCode;
      incoming.response.write(response.body);
      await incoming.response.close();
    });
    apiFactory = () => SyncApiClient(
      'http://127.0.0.1:${server.port}',
      deviceId: 'phone',
      allowLocalHttp: true,
    );
    await repository.setSyncState('serverChatReady', 'server');
    final background = store.refresh();
    await pulling.future.timeout(const Duration(seconds: 5));
    final scheduled = store.runScheduled(
      () async {
        await repository.putConversation(
          Conversation(id: 'priority', title: 'Task'),
        );
        active = false;
      },
      newConversation: true,
      cancelled: () => cancelled,
    );
    // Bound queue preemption independently of durable commit IO.
    await activating.future.timeout(const Duration(seconds: 5));
    await scheduled;
    await background;
    expect((await repository.getConversation('priority'))!.title, 'Task');
  });
}
