import 'dart:io';
import 'dart:convert';
import 'dart:async';
import 'package:drift/native.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/conversation.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/message_part.dart';
import 'package:Kelivo/core/models/context_operation.dart';
import 'package:Kelivo/core/models/quote_ref.dart';
import 'package:Kelivo/core/models/tool_permission_mode.dart';
import 'package:Kelivo/core/services/sync/sync_api_client.dart';
import 'package:Kelivo/core/services/sync/server_chat_store.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/features/home/controllers/chat_controller.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:Kelivo/utils/kelivo_file_uri.dart';

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getApplicationCachePath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global =
      null; // This integration test talks to its isolated Go server.
  final binary = Platform.environment['KELIVO_SYNC_SERVER_BINARY'];
  test(
    'startup repair preserves local data without a confirmed version',
    () async {
      final repository = ChatDatabaseRepository(
        AppDatabase(NativeDatabase.memory()),
      );
      addTearDown(repository.close);
      await repository.ensureReady();
      await repository.putConversation(
        Conversation(id: 'unconfirmed', title: 'keep me'),
      );
      await repository.setSyncState('cursor', '42');
      await expectLater(
        repository.serverChatPendingVersions(),
        throwsStateError,
      );
      expect(
        (await repository.getConversation('unconfirmed'))!.title,
        'keep me',
      );
      expect(await repository.syncHasPendingChanges, isTrue);
      expect(await repository.syncState('cursor'), '42');
    },
  );
  test(
    'server authority: migration, offline rollback, conflicts, attachments, streaming and lost receipts',
    () async {
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      final root = await Directory.systemTemp.createTemp('kelivo_server_chat_');
      final reservation = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final port = reservation.port;
      await reservation.close();
      final path = '${root.path}/server.sqlite';
      final process = await Process.start(binary!, [
        '-addr',
        '127.0.0.1:$port',
        '-db',
        path,
      ]);
      process.stdout.drain<void>();
      process.stderr.drain<void>();
      addTearDown(() async {
        process.kill(ProcessSignal.sigterm);
        await process.exitCode;
        await root.delete(recursive: true);
      });
      final url = 'http://127.0.0.1:$port';
      final probe = http.Client();
      var ready = false;
      for (var attempt = 0; attempt < 200; attempt++) {
        try {
          if ((await probe.get(Uri.parse('$url/health'))).statusCode == 200) {
            ready = true;
            break;
          }
        } catch (_) {}
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      probe.close();
      expect(ready, isTrue);
      Future<String> pair(String device) async {
        final code = await Process.run(binary, ['-db', path, 'pair-code']);
        expect(code.exitCode, 0);
        final api = SyncApiClient(url, deviceId: device, allowLocalHttp: true);
        try {
          final result = await api.request(
            'POST',
            '/v1/pair/claim',
            body: {
              'code': '${code.stdout}'.trim(),
              'deviceId': device,
              'deviceName': device,
              'platform': 'test',
            },
          );
          return result['deviceToken'] as String;
        } finally {
          api.close();
        }
      }

      final tokenA = await pair('A');
      final tokenB = await pair('B');
      final a = ChatDatabaseRepository(AppDatabase(NativeDatabase.memory()));
      final b = ChatDatabaseRepository(AppDatabase(NativeDatabase.memory()));
      addTearDown(() async {
        await a.close();
        await b.close();
      });
      await a.ensureReady();
      await b.ensureReady();
      final conversation = Conversation(id: 'c', title: 'original');
      await a.putConversation(conversation);
      final source = File('${root.path}/source.txt');
      await source.writeAsString('portable attachment');
      final first = ChatMessage(
        id: 'm',
        conversationId: 'c',
        role: 'user',
        parts: [
          const TextPart('history'),
          FilePart(uri: source.path, name: 'notes.txt'),
        ],
      );
      await a.appendLinearMessageToConversation(
        conversation: conversation,
        message: first,
      );
      var backups = 0;
      var offline = false;
      var loseReceipt = false;
      var enabled = true;
      SyncApiClient apiA() => SyncApiClient(
        url,
        deviceId: 'A',
        token: tokenA,
        allowLocalHttp: true,
        client: offline
            ? MockClient((_) async => throw const SocketException('offline'))
            : loseReceipt
            ? MockClient((request) async {
                final client = http.Client();
                try {
                  final copy = http.Request(request.method, request.url)
                    ..headers.addAll(request.headers)
                    ..bodyBytes = request.bodyBytes;
                  final response = await client.send(copy);
                  final result = await http.Response.fromStream(response);
                  if (request.url.path == '/v1/chat/commit') {
                    loseReceipt = false;
                    throw const SocketException('lost receipt');
                  }
                  return result;
                } finally {
                  client.close();
                }
              })
            : null,
      );
      final storeA = ServerChatStore(
        repository: a,
        directory: Directory('${root.path}/a'),
        api: apiA,
        serverId: () => 'test-server',
        active: () => true,
        enabled: () => enabled,
        loaded: Future.value(),
        backup: () async {
          backups++;
        },
        onChanged: () async {},
        isBlocked: () => false,
      );
      ChatService? chatB;
      final backgroundUpload = Completer<void>();
      final releaseUpload = Completer<void>();
      final backgroundPull = Completer<void>();
      final releasePull = Completer<void>();
      final foregroundConversation = Conversation(
        id: 'foreground',
        title: 'Current',
      );
      await b.putConversation(foregroundConversation);
      await b.putConversation(Conversation(id: 'another', title: 'History'));
      final pullsB = <String?>[];
      final importsB = <String>[];
      final transportB = http.Client();
      addTearDown(transportB.close);
      final storeB = ServerChatStore(
        repository: b,
        currentConversation: () => foregroundConversation.id,
        directory: Directory('${root.path}/b'),
        api: () => SyncApiClient(
          url,
          deviceId: 'B',
          token: tokenB,
          client: MockClient((request) async {
            if (request.url.path == '/v1/chat/commit') {
              final body = jsonDecode(request.body) as Map;
              if (body['import'] == true) {
                importsB.addAll(
                  (body['records'] as List).map((r) => r['id'] as String),
                );
              }
              if (body['import'] == true &&
                  (body['records'] as List).length > 1 &&
                  !backgroundUpload.isCompleted) {
                backgroundUpload.complete();
                await releaseUpload.future;
              }
            }
            if (request.url.path == '/v1/changes') {
              pullsB.add(request.url.queryParameters['cursor']);
            }
            if (request.url.path == '/v1/changes' &&
                !backgroundPull.isCompleted) {
              backgroundPull.complete();
              await releasePull.future;
            }
            final copy = http.Request(request.method, request.url)
              ..headers.addAll(request.headers)
              ..bodyBytes = request.bodyBytes;
            return http.Response.fromStream(await transportB.send(copy));
          }),
          allowLocalHttp: true,
        ),
        serverId: () => 'test-server',
        active: () => true,
        enabled: () => true,
        loaded: Future.value(),
        backup: () async {},
        onChanged: () async {
          await chatB?.refreshAfterSync();
        },
        isBlocked: () => false,
      );
      a.writeAuthority = storeA;
      b.writeAuthority = storeB;
      final previousPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _TestPaths(root.path);
      addTearDown(() => PathProviderPlatform.instance = previousPaths);
      final taskChat = ChatService(existingRepository: a);
      addTearDown(taskChat.close);
      final orphan = File('${root.path}/images/not-imported.png');
      await orphan.parent.create(recursive: true);
      await orphan.writeAsString('keep until migration');
      await a.registerAsset(
        id: 'not-imported',
        contentHash: 'not-imported',
        path: orphan.path,
        byteSize: await orphan.length(),
      );
      await a.scheduleUnreferencedAssetGc(notBefore: DateTime.utc(2020));
      late Conversation taskConversation;
      await taskChat.runScheduledTask(
        () async {
          await taskChat.runAssetMaintenance();
          expect(await orphan.exists(), isTrue);
          taskConversation = await taskChat.createConversation(
            title: 'Scheduled before migration',
            activate: false,
          );
          expect(backups, 0);
          expect((await a.getConversation('c'))!.title, 'original');
          expect(await a.syncState('serverChatReady'), isNull);
        },
        newConversation: true,
        cancelled: () => false,
      );
      await storeA.refresh();
      final history = storeB.refresh();
      Future<void> sendWhilePaused(String id, String role) async {
        final message = ChatMessage(
          id: id,
          role: role,
          conversationId: foregroundConversation.id,
          content: id,
        );
        await b
            .appendLinearMessageToConversation(
              conversation: foregroundConversation,
              message: message,
            )
            .timeout(const Duration(seconds: 5));
        expect(await b.syncState('record:message:$id'), isNotNull);
      }

      try {
        await backgroundUpload.future.timeout(const Duration(seconds: 5));
        await sendWhilePaused('foreground-user', 'user');
        releaseUpload.complete();
        await backgroundPull.future.timeout(const Duration(seconds: 5));
        await sendWhilePaused('foreground-answer', 'assistant');
      } finally {
        if (!releaseUpload.isCompleted) releaseUpload.complete();
        if (!releasePull.isCompleted) releasePull.complete();
        await history;
      }
      await storeA.refresh();
      expect(
        (await a.getMessage('foreground-user'))!.content,
        'foreground-user',
      );
      expect(
        (await a.getMessage('foreground-answer'))!.content,
        'foreground-answer',
      );
      final resumeCursor = await b.syncState('cursor');
      b.writeAuthority = null;
      await b.putConversation(Conversation(id: 'another', title: 'local edit'));
      await b.putConversation(Conversation(id: 'local-only', title: 'Offline'));
      await b.deleteConversation('foreground');
      await a.putConversation(Conversation(id: 'remote-only', title: 'Remote'));
      b.writeAuthority = storeB;
      importsB.clear();
      pullsB.clear();
      await storeB.resumeFromLocal();
      await storeB.refresh();
      expect(pullsB.first, resumeCursor);
      expect(pullsB, isNot(contains('0')));
      expect(importsB, contains('local-only'));
      expect(importsB, isNot(contains('m')));
      expect((await b.getConversation('another'))!.title, 'History');
      expect(
        (await b.getMessage('foreground-user'))!.content,
        'foreground-user',
      );
      expect((await b.getConversation('remote-only'))!.title, 'Remote');
      await storeA.refresh();
      expect((await a.getConversation('local-only'))!.title, 'Offline');
      expect(backups, 1);
      expect((await b.getConversation('c'))!.title, 'original');
      expect(
        (await b.getConversation(taskConversation.id))!.title,
        'Scheduled before migration',
      );
      final received = (await b.getMessage(
        'm',
      ))!.parts.whereType<FilePart>().single;
      final receivedPath = KelivoFileUri.resolveToAbsolute(
        received.uri,
        root: '${root.path}/b',
      );
      expect(await File(receivedPath!).readAsString(), 'portable attachment');
      offline = true;
      await expectLater(
        a.putConversation(conversation.copyWith(title: 'offline edit')),
        throwsA(isA<SocketException>()),
      );
      expect((await a.getConversation('c'))!.title, 'original');
      expect(await a.syncHasPendingChanges, isFalse);
      offline = false;
      enabled = false;
      await expectLater(a.deleteConversation('c'), throwsStateError);
      expect((await a.getMessagesRange('c', start: 0, limit: 10)).length, 1);
      enabled = true;
      await a.putConversation(conversation.copyWith(title: 'server confirmed'));
      await expectLater(
        b.putConversation(conversation.copyWith(title: 'stale overwrite')),
        throwsA(isA<Exception>()),
      );
      expect((await b.getConversation('c'))!.title, 'server confirmed');
      expect(
        (await b.getConversation('c'))!.updatedAt,
        (await a.getConversation('c'))!.updatedAt,
      );
      final streaming = ChatMessage(
        id: 'live',
        conversationId: 'c',
        role: 'assistant',
        content: 'partial',
        isStreaming: true,
      );
      await a.appendLinearMessageToConversation(
        conversation: (await a.getConversation('c'))!,
        message: streaming,
      );
      await storeB.refresh();
      expect((await b.getMessage('live'))!.isStreaming, isTrue);
      final checkpoint = await b.syncState('cursor');
      final untouched = await b.syncState('record:message:m');
      // App upgrades restart the process and run this repair before the write gate.
      await runZoned(b.resetStaleStreamingState, zoneValues: {b: true});
      expect(await b.syncHasPendingChanges, isTrue);
      final requests = <Uri>[];
      var repairOffline = true;
      final restarted = ServerChatStore(
        repository: b,
        directory: Directory('${root.path}/b'),
        api: () => SyncApiClient(
          url,
          deviceId: 'B',
          token: tokenB,
          allowLocalHttp: true,
          client: MockClient((request) async {
            if (repairOffline) throw const SocketException('repair offline');
            requests.add(request.url);
            expect(await b.syncState('cursor'), checkpoint);
            expect(await b.syncState('record:message:m'), untouched);
            final client = http.Client();
            try {
              return await client.get(request.url, headers: request.headers);
            } finally {
              client.close();
            }
          }),
        ),
        serverId: () => 'test-server',
        active: () => true,
        enabled: () => true,
        loaded: Future.value(),
        backup: () async => fail('An upgrade must not import again'),
        onChanged: () async {},
        isBlocked: () => false,
      );
      await expectLater(restarted.refresh(), throwsA(isA<SocketException>()));
      expect(await b.syncState('cursor'), checkpoint);
      expect(await b.syncState('record:message:m'), untouched);
      expect(await b.syncHasPendingChanges, isTrue);
      repairOffline = false;
      await restarted.refresh();
      expect(await b.syncState('cursor'), checkpoint);
      expect(await b.syncHasPendingChanges, isFalse);
      expect((await b.getMessage('live'))!.isStreaming, isTrue);
      expect(requests.every((u) => u.queryParameters['cursor'] != '0'), isTrue);
      expect(requests, hasLength(2));
      requests.clear();
      await restarted.refresh();
      expect(requests.single.queryParameters['cursor'], checkpoint);
      await a.updateStreamingCheckpoint(
        streaming.copyWith(content: 'finished', isStreaming: false),
        [],
      );
      await storeB.refresh();
      expect((await b.getMessage('live'))!.content, 'finished');
      expect((await b.getMessage('live'))!.isStreaming, isFalse);
      await a.setProviderArtifact(
        'live',
        'gemini_thought_signature',
        '{"signature":"signed-history"}',
      );
      await storeB.refresh();
      expect(
        await b.getGeminiThoughtSignature('live'),
        '{"signature":"signed-history"}',
      );
      await a.putMessagePrompt(
        revisionId: 'live',
        conversationId: 'c',
        payload: 'frozen prompt',
        carriesMemorySnapshot: true,
      );
      await storeB.refresh();
      expect((await b.getMessagePrompt('live'))!.payload, 'frozen prompt');
      final quote = QuoteRef(
        id: 'quote',
        messageId: 'm',
        start: 0,
        end: 7,
        text: 'history',
        model: null,
        createdAt: DateTime.now(),
      );
      await a.updateMessage(
        (await a.getMessage('live'))!.copyWith(quotes: [quote]),
      );
      await storeB.refresh();
      expect(
        (await b.getMessage('live'))!.quotes.single.toJson(),
        quote.toJson(),
      );
      await a.updateConversationExtras(
        'c',
        ToolPermissionMode.fullAccess.applyTo,
      );
      await storeB.refresh();
      expect(
        ToolPermissionMode.fromExtras((await b.getConversation('c'))!.extras),
        ToolPermissionMode.requestApproval,
      );

      final snapshot = await a.readContextSnapshot('c');
      final boundary = ContextOperation(
        id: 'shared-boundary',
        kind: ContextOperationKind.start,
        anchorGroupId: 'live',
        appliedAfterGroupId: 'live',
        sourceGroups: const ['live'],
        dependencies: const [],
        createdAt: DateTime.now(),
      );
      await a.appendContextOperation(
        'c',
        boundary,
        expectedFingerprint: snapshot.fingerprint,
      );
      await storeB.refresh();
      final remoteOperations = await b.readContextOperations('c');
      expect(remoteOperations.single.toJson(), boundary.toJson());
      expect(
        (await b.getEffectiveContextMessages('c', limit: 100)).map((m) => m.id),
        ['live'],
      );
      await b.changeContextOperation(
        'c',
        boundary.id,
        includeDependents: true,
        expectedState: ContextHistory.operationsFingerprint(remoteOperations),
      );
      await storeA.refresh();
      expect((await a.readContextOperations('c')).single.revoked, isTrue);

      offline = true;
      final beforeOffline = await a.readContextSnapshot('c');
      await expectLater(
        a.appendContextOperation(
          'c',
          ContextOperation(
            id: 'offline-boundary',
            kind: ContextOperationKind.start,
            anchorGroupId: 'live',
            appliedAfterGroupId: 'live',
            sourceGroups: const ['live'],
            dependencies: const [],
            createdAt: DateTime.now(),
          ),
          expectedFingerprint: beforeOffline.fingerprint,
        ),
        throwsA(isA<SocketException>()),
      );
      expect((await a.readContextOperations('c')).map((op) => op.id), [
        boundary.id,
      ]);
      offline = false;
      await storeA.refresh();
      expect((await a.readContextOperations('c')).map((op) => op.id), [
        boundary.id,
        'offline-boundary',
      ]);
      loseReceipt = true;
      await expectLater(
        a.putConversation(
          conversation.copyWith(title: 'saved despite lost receipt'),
        ),
        throwsA(isA<SocketException>()),
      );
      expect((await a.getConversation('c'))!.title, 'server confirmed');
      final pending = File('${root.path}/a/server-chat-request.json');
      expect(await pending.exists(), isTrue);
      final inspector = apiA();
      final before = await inspector.request('GET', '/v1/state');
      await storeA.refresh();
      final after = await inspector.request('GET', '/v1/state');
      inspector.close();
      expect(
        after['cursor'],
        before['cursor'],
        reason: 'recovery must replay the same operation, not append it twice',
      );
      expect(
        (await a.getConversation('c'))!.title,
        'saved despite lost receipt',
      );
      expect(await pending.exists(), isFalse);
      await a.deleteMessage('m');
      await storeB.refresh();
      expect(await b.getMessage('m'), isNull);
      final syncedChat = ChatService(existingRepository: b);
      chatB = syncedChat;
      await syncedChat.init();
      final controller = ChatController(chatService: syncedChat);
      addTearDown(() async {
        controller.dispose();
        await syncedChat.close();
      });
      await controller.setCurrentConversationAndLoad(
        syncedChat.getConversation('c'),
      );
      final shown = Completer<void>();
      controller.addListener(() {
        if (!shown.isCompleted &&
            controller.messages.any((m) => m.id == 'push-reply')) {
          shown.complete();
        }
      });
      final events = SyncApiClient(
        url,
        deviceId: 'B',
        token: tokenB,
        allowLocalHttp: true,
      );
      final watcher = events.changes().listen(
        (cursor) {
          unawaited(storeB.refresh());
        },
        onError: (Object error, StackTrace stack) {
          if (!shown.isCompleted) shown.completeError(error, stack);
        },
      );
      addTearDown(() async {
        events.close();
        await watcher.cancel();
      });
      await a.appendLinearMessageToConversation(
        conversation: (await a.getConversation('c'))!,
        message: ChatMessage(
          id: 'push-reply',
          conversationId: 'c',
          role: 'assistant',
          content: 'Pushed while the phone chat stays open',
        ),
      );
      await shown.future.timeout(const Duration(seconds: 5));
      expect(controller.currentConversation?.id, 'c');
      expect(
        controller.messages.last.content,
        'Pushed while the phone chat stays open',
      );
      events.close();
      await watcher.cancel();
      await a.deleteConversation('c');
      await storeB.refresh();
      expect(await b.getConversation('c'), isNull);
    },
    skip: binary == null,
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
