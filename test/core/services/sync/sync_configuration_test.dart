import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/providers/sync_provider.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/services/sync/sync_configuration.dart';
import 'package:Kelivo/core/services/sync/sync_api_client.dart';
import 'package:Kelivo/core/models/conversation.dart';
import '../../../support/business_test_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test('automatic compression settings remain device-local', () async {
    final harness = await createBusinessTestHarness();
    await harness.preferences.setString(
      'compression_defaults_v1',
      '{"mode":"auto"}',
    );
    await harness.preferences.setBool('native_compression_v1', true);
    final snapshot = SyncConfiguration.snapshot(harness.preferences);
    for (final key in ['compression_defaults_v1', 'native_compression_v1']) {
      expect(snapshot, isNot(contains(key)));
      expect(
        () => SyncConfiguration.validate({
          ...snapshot,
          key: harness.preferences.get(key),
        }),
        throwsFormatException,
      );
    }
  });
  test(
    'configuration excludes credentials and restores without touching chats',
    () async {
      final harness = await createBusinessTestHarness();
      final settings = SettingsProvider(harness.preferences);
      await settings.loaded;
      addTearDown(settings.dispose);
      await harness.preferences.setString('title_prompt_v1', '[角色] 标题助手');
      await settings.setProviderConfig(
        'private',
        ProviderConfig(
          id: 'private',
          name: 'My provider',
          apiKey: 'local-secret',
          serviceAccountJson: '{"private_key":"local-service-secret"}',
          proxyPassword: 'local-proxy-secret',
          baseUrl: 'https://model.example/v1',
          enabled: true,
        ),
      );
      await harness.preferences.setString(
        'assistants_v1',
        jsonEncode([
          {
            'id': 'assistant',
            'name': 'Local',
            'localToolIds': ['phone_control'],
            'mcpServerIds': ['local-mcp'],
          },
        ]),
      );
      final data = SyncConfiguration.snapshot(harness.preferences);
      expect(data['title_prompt_v1'], '[角色] 标题助手');
      expect(jsonEncode(data), isNot(contains('local-secret')));
      expect(jsonEncode(data), isNot(contains('local-service-secret')));
      expect(jsonEncode(data), isNot(contains('local-proxy-secret')));
      expect(jsonEncode(data), isNot(contains('phone_control')));
      final providers =
          jsonDecode(data['provider_configs_v1'] as String) as Map;
      providers['private']['name'] = 'Updated';
      data['provider_configs_v1'] = jsonEncode(providers);
      final dir = await Directory.systemTemp.createTemp('kelivo_cfg_');
      addTearDown(() => dir.delete(recursive: true));
      final chat = ChatDatabaseRepository(harness.database);
      await chat.ensureReady();
      await chat.putConversation(
        Conversation(id: 'existing', title: 'Keep me'),
      );
      final local = SyncConfiguration.snapshot(harness.preferences);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        SyncProvider.key,
        jsonEncode({'serverId': 'server'}),
      );
      await SyncConfiguration.pending(dir).writeAsString(
        jsonEncode({
          'serverId': 'server',
          'baseHash': SyncConfiguration.hash(local),
          'settings': data,
        }),
      );
      await SyncConfiguration.applyPending(harness.preferences, dir);
      expect(await SyncConfiguration.pending(dir).exists(), isFalse);
      final after =
          jsonDecode(harness.preferences.getString('provider_configs_v1')!)
              as Map;
      expect(after['private']['apiKey'], 'local-secret');
      expect(
        after['private']['serviceAccountJson'],
        '{"private_key":"local-service-secret"}',
      );
      expect(after['private']['proxyPassword'], 'local-proxy-secret');
      expect(after['private']['name'], 'Updated');
      final assistant =
          (jsonDecode(harness.preferences.getString('assistants_v1')!) as List)
                  .single
              as Map;
      expect(assistant['localToolIds'], ['phone_control']);
      expect((await chat.getConversation('existing'))!.title, 'Keep me');
    },
  );

  test(
    'remote configuration cannot overwrite edits made before restart',
    () async {
      final harness = await createBusinessTestHarness();
      await harness.preferences.setString('theme_mode_v1', 'light');
      final base = SyncConfiguration.snapshot(harness.preferences);
      final dir = await Directory.systemTemp.createTemp('kelivo_cfg_conflict_');
      addTearDown(() => dir.delete(recursive: true));
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        SyncProvider.key,
        jsonEncode({'serverId': 'server'}),
      );
      await SyncConfiguration.pending(dir).writeAsString(
        jsonEncode({
          'serverId': 'server',
          'baseHash': SyncConfiguration.hash(base),
          'settings': {'theme_mode_v1': 'dark'},
        }),
      );
      await harness.preferences.setString('theme_mode_v1', 'system');
      await SyncConfiguration.applyPending(harness.preferences, dir);
      expect(harness.preferences.getString('theme_mode_v1'), 'system');
      expect(await SyncConfiguration.pending(dir).exists(), isTrue);
    },
  );

  test(
    'configuration download stages safely and concurrent edits require a choice',
    () async {
      final harness = await createBusinessTestHarness();
      await harness.preferences.setString('theme_mode_v1', 'light');
      final dir = await Directory.systemTemp.createTemp('kelivo_cfg_exchange_');
      addTearDown(() => dir.delete(recursive: true));
      final state = <String, dynamic>{
        'serverId': 'server',
        'configRevision': 1,
        'configHash': SyncConfiguration.hash(
          SyncConfiguration.snapshot(harness.preferences),
        ),
      };
      var revision = 2;
      var uploaded = false;
      final api = SyncApiClient(
        'https://example.com',
        deviceId: 'phone',
        client: MockClient((request) async {
          expect(request.url.path, '/v1/config');
          if (request.method == 'PUT') {
            final body = jsonDecode(request.body) as Map;
            expect(body['baseRevision'], revision);
            expect(body['settings']['theme_mode_v1'], 'system');
            uploaded = true;
            return http.Response(jsonEncode({'revision': ++revision}), 200);
          }
          return http.Response(
            jsonEncode({
              'revision': revision,
              'settings': {'theme_mode_v1': 'dark'},
            }),
            200,
          );
        }),
      );
      addTearDown(api.close);
      await SyncConfiguration.synchronize(
        api: api,
        preferences: harness.preferences,
        directory: dir,
        state: state,
      );
      expect(uploaded, isFalse);
      expect(harness.preferences.getString('theme_mode_v1'), 'light');
      expect(await SyncConfiguration.pending(dir).exists(), isTrue);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(SyncProvider.key, jsonEncode(state));
      await SyncConfiguration.applyPending(harness.preferences, dir);
      expect(harness.preferences.getString('theme_mode_v1'), 'dark');
      expect(await SyncConfiguration.pending(dir).exists(), isFalse);
      await harness.preferences.setString('theme_mode_v1', 'system');
      revision = 3;
      await expectLater(
        SyncConfiguration.synchronize(
          api: api,
          preferences: harness.preferences,
          directory: dir,
          state: state,
        ),
        throwsStateError,
      );
      expect(uploaded, isFalse);
      expect(harness.preferences.getString('theme_mode_v1'), 'system');
      await SyncConfiguration.synchronize(
        api: api,
        preferences: harness.preferences,
        directory: dir,
        state: state,
        direction: 'upload',
      );
      expect(uploaded, isTrue);
      expect(state['configRevision'], 4);
    },
  );

  test(
    'legacy paired device defaults to local chats and contacts only configuration endpoint',
    () async {
      final harness = await createBusinessTestHarness();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final paths = <String>[];
      Map<String, dynamic>? uploaded;
      server.listen((req) async {
        paths.add(req.uri.path);
        req.response.headers.contentType = ContentType.json;
        if (req.method == 'GET' && req.uri.path == '/v1/config') {
          req.response.write(jsonEncode({'revision': 0, 'settings': null}));
        } else if (req.method == 'PUT' && req.uri.path == '/v1/config') {
          uploaded =
              jsonDecode(await utf8.decoder.bind(req).join())
                  as Map<String, dynamic>;
          req.response.write(jsonEncode({'revision': 1}));
        } else {
          req.response.statusCode = 500;
          req.response.write('{}');
        }
        await req.response.close();
      });
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        SyncProvider.key,
        jsonEncode({
          'server': 'http://127.0.0.1:${server.port}',
          'serverId': 'server',
          'device': 'phone',
          'token': 'test',
          'enabled': true,
          'serverManaged': true,
          'allowLocalHttp': true,
        }),
      );
      final dir = await Directory.systemTemp.createTemp('kelivo_cfg_mode_');
      addTearDown(() => dir.delete(recursive: true));
      final repo = ChatDatabaseRepository(harness.database);
      await repo.ensureReady();
      await repo.setSyncState('serverChatReady', 'server');
      final chat = ChatService(existingRepository: repo);
      final sync = SyncProvider(
        repository: repo,
        chat: chat,
        directory: dir,
        businessPreferences: harness.preferences,
        backupBusy: () => false,
      );
      addTearDown(() {
        sync.dispose();
        chat.dispose();
      });
      for (var i = 0; i < 100 && !sync.ready; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(sync.ready, isTrue);
      expect(sync.syncChats, isFalse);
      await sync.sync();
      expect(sync.error, isNull);
      expect(paths, ['/v1/config', '/v1/config']);
      expect(uploaded!['settings'], isNot(contains('messages')));
      await server.close(force: true);
      await repo.putConversation(Conversation(id: 'offline', title: 'Local'));
      expect((await repo.getConversation('offline'))!.title, 'Local');
      expect(paths, ['/v1/config', '/v1/config']);
    },
  );

  test(
    'turning chat sync off cancels a stalled pull and permits local writes',
    () async {
      final harness = await createBusinessTestHarness();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final pulling = Completer<void>();
      server.listen((req) async {
        req.response.headers.contentType = ContentType.json;
        if (req.uri.path == '/v1/config') {
          await req.drain<void>();
          req.response.write(
            jsonEncode({'revision': req.method == 'GET' ? 0 : 1}),
          );
          await req.response.close();
        } else if (req.uri.path == '/v1/changes') {
          if (!pulling.isCompleted) pulling.complete();
          // Deliberately leave history unread until the client cancels it.
        } else if (req.uri.path == '/v1/events') {
          req.response.headers.contentType = ContentType(
            'text',
            'event-stream',
          );
          req.response.write(': ready\n\n');
          await req.response.flush();
        } else {
          req.response.statusCode = 500;
          await req.response.close();
        }
      });
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        SyncProvider.key,
        jsonEncode({
          'server': 'http://127.0.0.1:${server.port}',
          'serverId': 'server',
          'device': 'phone',
          'token': 'test',
          'enabled': true,
          'serverManaged': true,
          'allowLocalHttp': true,
          'syncChats': true,
        }),
      );
      final dir = await Directory.systemTemp.createTemp('kelivo_cfg_cancel_');
      addTearDown(() => dir.delete(recursive: true));
      final repo = ChatDatabaseRepository(harness.database);
      await repo.ensureReady();
      await repo.setSyncState('serverChatReady', 'server');
      final chat = ChatService(existingRepository: repo);
      final sync = SyncProvider(
        repository: repo,
        chat: chat,
        directory: dir,
        businessPreferences: harness.preferences,
        backupBusy: () => false,
      );
      addTearDown(() {
        sync.dispose();
        chat.dispose();
      });
      for (var i = 0; i < 100 && !sync.ready; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      final refresh = sync.sync();
      await pulling.future.timeout(const Duration(seconds: 5));
      await sync.setSyncChats(false).timeout(const Duration(seconds: 3));
      await refresh;
      expect(sync.syncChats, isFalse);
      expect(
        (jsonDecode(prefs.getString(SyncProvider.key)!) as Map)['syncChats'],
        isFalse,
      );
      await repo.putConversation(
        Conversation(id: 'after-cancel', title: 'Saved locally'),
      );
      expect(
        (await repo.getConversation('after-cancel'))!.title,
        'Saved locally',
      );
    },
  );
}
