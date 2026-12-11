import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';
import 'package:http/http.dart' as http;
import '../../database/chat_database_repository.dart';
import '../../../utils/sandbox_path_resolver.dart';
import '../../../utils/kelivo_file_uri.dart';
import '../network/dio_http_client.dart';
import '../logging/flutter_logger.dart';
import '../backup/restore_durability.dart';
import 'sync_api_client.dart';
import 'sync_record.dart';

final class _ScheduledSync {
  _ScheduledSync(this.newConversation, this.cancelled);
  final bool newConversation;
  final bool Function() cancelled;
  String? activatedServer;
  bool active = true;
  final uploads = <String, Stopwatch>{};
  int deferredWrites = 0;
}

final class ServerChatStore implements ChatWriteAuthority {
  ServerChatStore({
    this.currentConversation,
    required this.repository,
    required this.directory,
    required this.api,
    required this.serverId,
    required this.active,
    required this.enabled,
    required this.loaded,
    required this.backup,
    required this.onChanged,
    required this.isBlocked,
  });
  final String? Function()? currentConversation;
  final ChatDatabaseRepository repository;
  final Directory directory;
  final SyncApiClient Function() api;
  final String Function() serverId;
  final bool Function() active;
  final bool Function() enabled;
  final Future<void> loaded;
  final Future<void> Function() backup;
  final Future<void> Function() onChanged;
  final bool Function() isBlocked;
  Future<void> _tail = Future.value();
  final RestoreDurability _durability = RestorePlatformDurability();
  final Set<String> _uploadedAssets = {};
  bool changed = false;
  bool _started = false;
  String? _recoveredCheckpointServer;
  String get _checkpointPrefix => 'scheduledCheckpoint:${serverId()}:';
  int _scheduledRuns = 0;
  bool _refreshing = false;
  int _backgroundRefreshes = 0;
  bool _acceptWrites = false;
  final _waitingWrites = <Future<void> Function()>[];
  Future<void> _writing = Future.value();
  final _preparedConversations = <String>{};
  String? _foregroundServer;

  // Only the background transfer yields here. DB application and journal updates stay serialized.
  Future<T> _transfer<T>(Future<T> Function() transfer, bool background) async {
    if (!background) return transfer();
    _acceptWrites = true;
    _drainWrites();
    try {
      return await transfer();
    } finally {
      _acceptWrites = false;
      await _writing;
    }
  }

  void _drainWrites() {
    for (final write in _waitingWrites) {
      _writing = _writing.then((_) => write());
    }
    _waitingWrites.clear();
  }

  SyncApiClient? _pullClient;
  _ScheduledSync? get _task {
    final value = Zone.current[this] as _ScheduledSync?;
    return value?.active == true ? value : null;
  }

  int _operations = 0;
  bool get busy => _operations != 0;

  Future<T> runScheduled<T>(
    Future<T> Function() action, {
    required bool newConversation,
    required bool Function() cancelled,
  }) async {
    final task = _ScheduledSync(newConversation, cancelled);
    _scheduledRuns++;
    if (_refreshing) _pullClient?.close();
    try {
      return await runZoned(() async {
        await loaded;
        if (cancelled()) throw StateError('cancelled');
        if (!newConversation) await _retry(refresh);
        return action();
      }, zoneValues: {this: task});
    } finally {
      task.active = false;
      _scheduledRuns--;
      if (_scheduledRuns == 0 && active() && enabled() && !isBlocked()) {
        unawaited(refresh().catchError((Object _) {}));
      }
    }
  }

  bool _temporaryNetworkError(Object error) =>
      error is SocketException ||
      error is TimeoutException ||
      error is http.ClientException ||
      error is SyncApiException &&
          (error.status == 408 || error.status == 429 || error.status >= 500);

  Future<T> _retry<T>(Future<T> Function() request) async {
    final task = _task;
    if (task == null) return request();
    final deadline = DateTime.now().add(const Duration(minutes: 1));
    while (true) {
      if (task.cancelled()) throw StateError('cancelled');
      try {
        return await request();
      } catch (error) {
        if (!_temporaryNetworkError(error) ||
            DateTime.now().isAfter(deadline)) {
          rethrow;
        }
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
  }

  Future<void> _activateScheduledConversation() async {
    final task = _task!;
    if (task.activatedServer == serverId()) return;
    final previous = await repository.syncState('serverChatReady');
    if (previous != null && previous != serverId()) {
      throw StateError('server_chat_other_server');
    }
    final client = api();
    try {
      await _retry(() => client.request('POST', '/v1/chat/activate'));
      task.activatedServer = serverId();
    } finally {
      client.close();
    }
  }

  Future<void> changeMode(Future<void> Function() change) => _exclusive(change);

  Future<void> resumeFromLocal() async {
    _preparedConversations.clear();
    _foregroundServer = null;
    final previous = await repository.syncState('serverChatReady');
    if (previous != null) {
      await repository.setSyncState('serverChatResume', previous);
    }
    await repository.setSyncState('serverChatImported', null);
    await repository.setSyncState('serverChatReady', null);
    _started = false;
  }

  File get _pending => File('${directory.path}/server-chat-request.json');

  Future<T> _exclusive<T>(Future<T> Function() action) {
    _operations++;
    final next = _tail.then((_) => action());
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next.whenComplete(() => _operations--);
  }

  void _admit() {
    if (!enabled()) throw StateError('server_chat_disconnected');
    if (isBlocked()) throw StateError('sync_restore_busy');
  }

  @override
  Future<T> write<T>(Future<T> Function() action) {
    final foreground = currentConversation != null && _task == null;
    final conversation = foreground ? currentConversation!() : null;
    if (foreground && _backgroundRefreshes > 0 && enabled()) {
      final result = Completer<T>();
      _waitingWrites.add(
        Zone.current.bindCallback(() async {
          try {
            result.complete(await _write(action, foreground, conversation));
          } catch (error, stack) {
            result.completeError(error, stack);
          }
        }),
      );
      if (_acceptWrites) _drainWrites();
      return result.future;
    }
    return _exclusive(() => _write(action, foreground, conversation));
  }

  Future<void> _prepareForeground(String? conversation) async {
    final server = serverId();
    final ready = await repository.syncState('serverChatReady');
    if (ready == server) {
      if (!_started) await _initialize();
      return;
    }
    final imported = await repository.syncState('serverChatImported');
    if (ready != null || (imported != null && imported != server)) {
      throw StateError('server_chat_other_server');
    }
    if (_foregroundServer != server) {
      await backup();
      final client = api();
      try {
        await client.request('POST', '/v1/chat/activate');
      } finally {
        client.close();
      }
      _foregroundServer = server;
      _preparedConversations.clear();
    }
    if (conversation == null || _preparedConversations.contains(conversation)) {
      return;
    }
    final rows = await repository.serverChatChanges(
      conversationId: conversation,
    );
    if (rows.isNotEmpty) {
      final client = api();
      try {
        final receipt = await client.request(
          'POST',
          '/v1/chat/commit',
          body: {
            'changeId': const Uuid().v4(),
            'import': true,
            'records': [
              {...rows.single, 'baseSeq': 0},
            ],
          },
        );
        final records = _records(receipt);
        if (records.length != 1 ||
            records.single.kind != 'conversation' ||
            records.single.id != conversation ||
            records.single.serverSeq <= 0) {
          throw const FormatException('invalid_chat_receipt');
        }
        await repository.applySyncRecords(
          records,
          client.deviceId,
          authoritative: true,
        );
      } finally {
        client.close();
      }
    }
    _preparedConversations.add(conversation);
  }

  Future<T> _write<T>(
    Future<T> Function() action,
    bool foreground,
    String? conversation,
  ) async {
    await loaded;
    try {
      if (active()) {
        _admit();
        await _restoreScheduledCheckpoints();
        if (_task?.newConversation == true) {
          await _activateScheduledConversation();
        } else if (foreground) {
          await _prepareForeground(conversation);
        } else {
          await _initialize();
        }
        await _recover();
      }
      final result = await runZoned(action, zoneValues: {repository: true});
      if (active() && await _pending.exists()) await _pending.delete();
      return result;
    } catch (error) {
      // A rejected/uncertain request must also undo mutable ChatService caches.
      if (error is SyncApiException && error.status == 409) {
        try {
          await _pull();
        } catch (_) {
          /* Keep the original rejection. */
        }
      }
      await onChanged();
      rethrow;
    }
  }

  @override
  Future<void> commit(List<Map<String, dynamic>> records) async {
    if (!active()) return;
    _admit();
    final task = _task;
    final outgoing = <Map<String, dynamic>>[];
    for (final record in records) {
      final id = record['id'] as String;
      final payload = record['payload'];
      final streaming =
          task != null &&
          record['kind'] == 'message' &&
          payload is Map &&
          payload['role'] == 'assistant' &&
          payload['isStreaming'] == true;
      if (streaming && record['baseSeq'] != 0) {
        final previous = task.uploads[id];
        if (previous != null &&
            previous.elapsed < const Duration(seconds: 15)) {
          await repository.setSyncState(
            '$_checkpointPrefix$id',
            jsonEncode(record),
          );
          task.deferredWrites++;
          continue;
        }
      }
      outgoing.add(record);
    }
    if (outgoing.isEmpty) return;
    final elapsed = Stopwatch()..start();
    if (task != null) {
      FlutterLogger.log(
        'upload started rows=${outgoing.length} coalesced=${task.deferredWrites}',
        tag: 'ScheduledSync',
      );
    }
    final confirmed = await _publishRecords(outgoing);
    if (task != null) {
      FlutterLogger.log(
        'upload confirmed elapsedMs=${elapsed.elapsedMilliseconds}',
        tag: 'ScheduledSync',
      );
    }
    for (final version in confirmed) {
      if (version.kind != 'message') continue;
      final id = version.id;
      if (task != null &&
          version.payload?['role'] == 'assistant' &&
          version.payload?['isStreaming'] == true) {
        task.uploads[id] = Stopwatch()..start();
        // Persist ownership even when the app dies immediately after an upload.
        await repository.setSyncState(
          '$_checkpointPrefix$id',
          jsonEncode({
            'kind': 'message',
            'id': id,
            'deleted': false,
            'baseSeq': version.serverSeq,
            'payload': version.payload,
          }),
        );
      } else if (task != null ||
          await repository.syncState('$_checkpointPrefix$id') != null) {
        await repository.setSyncState('$_checkpointPrefix$id', null);
      }
    }
  }

  Future<List<SyncRecord>> _publishRecords(
    List<Map<String, dynamic>> records,
  ) async {
    final portable = await _uploadAttachments(records);
    final response = await _commit({
      'changeId': const Uuid().v4(),
      'records': portable,
    });
    final confirmed = _records(response);
    final sent = {for (final r in portable) '${r['kind']}:${r['id']}'};
    if (confirmed.length != sent.length ||
        confirmed.any((r) => r.serverSeq <= 0) ||
        confirmed.any((r) => !sent.remove('${r.kind}:${r.id}')) ||
        sent.isNotEmpty) {
      throw const FormatException('invalid_chat_receipt');
    }
    await repository.confirmServerChatRecords(confirmed);
    return confirmed;
  }

  Future<void> _restoreScheduledCheckpoints() async {
    final server = serverId();
    if (_recoveredCheckpointServer == server) return;
    final snapshots = await repository.syncStateWithPrefix(_checkpointPrefix);
    if (snapshots.isNotEmpty) await _recover();
    for (final entry in snapshots.entries) {
      final record = jsonDecode(entry.value) as Map<String, dynamic>;
      final payload = record['payload'] as Map;
      payload['isStreaming'] = false;
      FlutterLogger.log(
        'restoring interrupted message=${record['id']}',
        tag: 'ScheduledSync',
      );
      try {
        // The original base sequence protects edits and deletions on another device.
        await _publishRecords([record]);
      } on SyncApiException catch (error) {
        if (error.code != 'chat_version_conflict' &&
            error.code != 'chat_parent_missing') {
          rethrow;
        }
        await _pull();
      }
      await repository.setSyncState(entry.key, null);
      if (await _pending.exists()) await _pending.delete();
    }
    _recoveredCheckpointServer = server;
  }

  Future<Map<String, dynamic>> _commit(Map<String, dynamic> body) async {
    await directory.create(recursive: true);
    final temporary = File('${_pending.path}.tmp');
    await temporary.create();
    await _durability.restrictFile(temporary);
    await temporary.writeAsString(
      jsonEncode({'serverId': serverId(), 'body': body}),
      flush: true,
    );
    await _durability.renameAndSync(
      source: temporary,
      targetPath: _pending.path,
    );
    return _send(body);
  }

  Future<Map<String, dynamic>> _send(Map<String, dynamic> body) async {
    final client = api();
    try {
      // Retry the same durable changeId, never rerun the model or its tools.
      return await _retry(
        () => client.request('POST', '/v1/chat/commit', body: body),
      );
    } on SyncApiException catch (error) {
      if (error.status >= 400 &&
          error.status < 500 &&
          error.status != 408 &&
          error.status != 429) {
        if (await _pending.exists()) await _pending.delete();
      }
      rethrow;
    } finally {
      client.close();
    }
  }

  Future<void> _recover() async {
    if (!await _pending.exists()) return;
    final saved = jsonDecode(await _pending.readAsString()) as Map;
    if (saved['serverId'] != serverId()) {
      throw StateError('server_chat_pending_other_server');
    }
    await _send(Map<String, dynamic>.from(saved['body'] as Map));
    await _pull();
    await _pending.delete();
    await onChanged();
  }

  Future<void> _initialize({bool background = false}) async {
    if (await repository.syncState('serverChatReady') == serverId()) {
      if (!_started && await repository.syncHasPendingChanges) {
        // Startup maintenance may have changed cache rows before the gate was installed.
        await _repairStartupChanges();
        await onChanged();
      }
      _started = true;
      return;
    }
    final previous = await repository.syncState('serverChatReady');
    if (previous != null) throw StateError('server_chat_other_server');
    final imported = await repository.syncState('serverChatImported');
    if (imported == null) {
      await _importLocalHistory(background);
      await repository.setSyncState('serverChatImported', serverId());
    } else if (imported != serverId()) {
      throw StateError('server_chat_other_server');
    }
    await _pull(background: background);
    await repository.setSyncState('serverChatReady', serverId());
    _started = true;
    await onChanged();
  }

  Future<void> _importLocalHistory(bool background) async {
    await backup();
    await _recover();
    final client = api();
    try {
      await client.request('POST', '/v1/chat/activate');
    } finally {
      client.close();
    }
    final incremental =
        await repository.syncState('serverChatResume') == serverId();
    final records = await _transfer(() async {
      final local = await repository.serverChatChanges(
        after: incremental ? 0 : null,
      );
      return _uploadAttachments([
        for (final row in local)
          if (row['deleted'] != true || row['baseSeq'] != 0) row,
      ]);
    }, background);
    var batch = <Map<String, dynamic>>[];
    var size = 0;
    Future<void> send() async {
      if (batch.isEmpty) return;
      // Imports only fill missing IDs. Repeating a batch after a crash is safe.
      final client = api();
      try {
        final response = await _transfer(() async {
          return client.request(
            'POST',
            '/v1/chat/commit',
            body: {
              'changeId': const Uuid().v4(),
              'import': true,
              'records': [
                for (final r in batch) {...r, 'baseSeq': 0},
              ],
            },
          );
        }, background);
        if (incremental) {
          // A locally edited or deleted ID may already be behind our cursor.
          // Apply the server's winning version directly from the import receipt.
          final winners = _records(response);
          final expected = {for (final row in batch) (row['kind'], row['id'])};
          if (winners.any(
                (r) => r.serverSeq <= 0 || !expected.remove((r.kind, r.id)),
              ) ||
              expected.isNotEmpty) {
            throw const FormatException('invalid_chat_receipt');
          }
          final hydrated = await _transfer(
            () => _downloadAttachments(winners),
            background,
          );
          await repository.applySyncRecords(
            hydrated,
            client.deviceId,
            authoritative: true,
          );
          changed = true;
        }
      } finally {
        client.close();
      }
      batch = [];
      size = 0;
    }

    for (final record in records) {
      final bytes = utf8.encode(jsonEncode(record)).length;
      if (batch.length == 500 || size + bytes > 14 * 1024 * 1024) await send();
      batch.add(record);
      size += bytes;
    }
    await send();
    await repository.setSyncState('outbox', null);
    if (!incremental) await repository.setSyncState('cursor', '0');
  }

  @override
  Future<void> refresh() {
    final background = _task == null && currentConversation != null;
    if (background) _backgroundRefreshes++;
    return _exclusive(() async {
      try {
        await _refresh(background);
      } finally {
        if (background) {
          _backgroundRefreshes--;
          _drainWrites();
          await _writing;
        }
      }
    });
  }

  Future<void> _refresh(bool background) async {
    await loaded;
    if (!active() || (_scheduledRuns != 0 && _task == null)) return;
    _admit();
    changed = false;
    _refreshing = true;
    try {
      await _restoreScheduledCheckpoints();
      await _initialize(background: background);
      await _recover();
      await _pull(background: background);
    } catch (error) {
      if (_scheduledRuns == 0 ||
          _task != null ||
          !_temporaryNetworkError(error)) {
        rethrow;
      }
    } finally {
      _refreshing = false;
      if (changed) await onChanged();
    }
  }

  List<SyncRecord> _records(
    Map<String, dynamic> response, {
    String key = 'records',
  }) {
    final raw = response[key];
    if (raw is! List) throw const FormatException('invalid_chat_response');
    return raw
        .map((r) => SyncRecord.fromJson(Map<String, dynamic>.from(r as Map)))
        .toList();
  }

  Future<void> _repairStartupChanges() async {
    final versions = await repository.serverChatPendingVersions();
    final client = api();
    try {
      for (final version in versions) {
        if (version.kind == 'message' &&
            await repository.syncState('$_checkpointPrefix${version.id}') !=
                null) {
          continue;
        }
        // The change log is immutable: fetch this row's last confirmed version,
        // then let the normal incremental pull apply anything newer.
        final response = await client.request(
          'GET',
          '/v1/changes',
          query: {'cursor': '${version.serverSeq - 1}', 'limit': '1'},
        );
        final records = _records(response, key: 'changes');
        if (records.length != 1 ||
            records.single.kind != version.kind ||
            records.single.id != version.id ||
            records.single.serverSeq != version.serverSeq) {
          throw const FormatException('invalid_chat_repair');
        }
        await repository.applySyncRecords(
          await _downloadAttachments(records),
          client.deviceId,
          authoritative: true,
        );
        changed = true;
      }
    } finally {
      client.close();
    }
  }

  Future<void> _pull({bool background = false}) async {
    final client = api();
    if (_refreshing && _task == null) _pullClient = client;
    try {
      var cursor = int.parse(await repository.syncState('cursor') ?? '0');
      for (var page = 0; page < 10000; page++) {
        final response = await _transfer(
          () => _retry(
            () => client.request(
              'GET',
              '/v1/changes',
              query: {'cursor': '$cursor', 'limit': '500'},
            ),
          ),
          background,
        );
        final next = response['nextCursor'];
        final more = response['hasMore'];
        if (next is! int ||
            next < cursor ||
            more is! bool ||
            (more && next == cursor)) {
          throw const FormatException('invalid_sync_page');
        }
        final records = _records(response, key: 'changes');
        var previous = cursor;
        for (final record in records) {
          if (record.serverSeq <= previous || record.serverSeq > next) {
            throw const FormatException('invalid_sync_sequence');
          }
          previous = record.serverSeq;
        }
        final incoming = <SyncRecord>[];
        for (final record in records) {
          if (await repository.serverChatNeedsApply(record)) {
            incoming.add(record);
          }
        }
        final hydrated = await _transfer(
          () => _downloadAttachments(incoming),
          background,
        );
        // Recovery of an uncertain foreground commit may already have advanced this page.
        if (background) {
          final applied = int.parse(
            await repository.syncState('cursor') ?? '0',
          );
          if (applied != cursor) {
            cursor = applied;
            continue;
          }
        }
        await repository.applySyncRecords(
          hydrated,
          client.deviceId,
          cursor: next,
          authoritative: true,
        );
        changed = changed || incoming.isNotEmpty;
        cursor = next;
        if (!more) return;
      }
      throw StateError('sync_round_limit');
    } finally {
      if (identical(_pullClient, client)) _pullClient = null;
      client.close();
    }
  }

  Future<List<Map<String, dynamic>>> _uploadAttachments(
    List<Map<String, dynamic>> records,
  ) async {
    final result = <Map<String, dynamic>>[];
    final client = api();
    try {
      for (final record in records) {
        if (record['kind'] != 'message' || record['deleted'] == true) {
          result.add(record);
          continue;
        }
        final payload = Map<String, dynamic>.from(record['payload'] as Map);
        final parts = <Map<String, dynamic>>[];
        for (final raw in payload['parts'] as List) {
          final part = Map<String, dynamic>.from(raw as Map);
          if (part['kind'] == 'image' || part['kind'] == 'file') {
            final attachment = Map<String, dynamic>.from(
              jsonDecode(part['payload'] as String) as Map,
            );
            final uri = attachment['uri'] as String;
            if (!uri.startsWith('kelivo-asset:')) {
              final bytes = await _attachmentBytes(uri);
              final id = sha256.convert(bytes).toString();
              if (!_uploadedAssets.contains(id)) {
                await _retry(() => client.asset(id, bytes: bytes));
                _uploadedAssets.add(id);
              }
              attachment['uri'] = 'kelivo-asset:$id';
              attachment['assetId'] = id;
              attachment.remove('unavailable');
              part['payload'] = jsonEncode(attachment);
            }
          }
          parts.add(part);
        }
        payload['parts'] = parts;
        result.add({...record, 'payload': payload});
      }
      return result;
    } finally {
      client.close();
    }
  }

  Future<List<int>> _attachmentBytes(String uri) async {
    List<int> bytes;
    if (uri.startsWith('data:')) {
      if (uri.length > 45 * 1024 * 1024) {
        throw const FormatException('asset_too_large');
      }
      bytes = UriData.parse(uri).contentAsBytes();
    } else if (uri.startsWith('https:') || uri.startsWith('http:')) {
      final client = DioHttpClient(
        timeout: const Duration(seconds: 30),
        logRequests: false,
      );
      try {
        final response = await client.send(
          http.Request('GET', Uri.parse(uri))..followRedirects = false,
        );
        if (response.statusCode != 200) {
          throw StateError('attachment_unavailable');
        }
        bytes = [];
        await for (final chunk in response.stream) {
          if (bytes.length + chunk.length > 32 * 1024 * 1024) {
            throw const FormatException('asset_too_large');
          }
          bytes.addAll(chunk);
        }
      } finally {
        client.close();
      }
    } else {
      final path =
          KelivoFileUri.resolveToAbsolute(uri, root: directory.path) ??
          SandboxPathResolver.resolveForIo(uri);
      if (path == null) throw StateError('attachment_unavailable');
      final file = File(path);
      if (await file.length() > 32 * 1024 * 1024) {
        throw const FormatException('asset_too_large');
      }
      bytes = await file.readAsBytes();
    }
    if (bytes.length > 32 * 1024 * 1024) {
      throw const FormatException('asset_too_large');
    }
    return bytes;
  }

  Future<List<SyncRecord>> _downloadAttachments(
    List<SyncRecord> records,
  ) async {
    final result = <SyncRecord>[];
    final client = api();
    try {
      for (final record in records) {
        if (record.kind != 'message' || record.deleted) {
          result.add(record);
          continue;
        }
        final payload = Map<String, dynamic>.from(record.payload!);
        final parts = <Map<String, dynamic>>[];
        for (final raw in payload['parts'] as List) {
          final part = Map<String, dynamic>.from(raw as Map);
          if (part['kind'] == 'image' || part['kind'] == 'file') {
            final attachment = Map<String, dynamic>.from(
              jsonDecode(part['payload'] as String) as Map,
            );
            final uri = attachment['uri'] as String;
            if (uri.startsWith('kelivo-asset:')) {
              final id = uri.substring('kelivo-asset:'.length);
              if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(id)) {
                throw const FormatException('invalid_asset');
              }
              final file = File('${directory.path}/upload/server-assets/$id');
              if (!await file.exists() ||
                  (await sha256.bind(file.openRead()).first).toString() != id) {
                final bytes = await _retry(() => client.asset(id));
                if (sha256.convert(bytes).toString() != id) {
                  throw const FormatException('asset_hash_mismatch');
                }
                await file.parent.create(recursive: true);
                await file.writeAsBytes(bytes, flush: true);
              }
              attachment['uri'] = 'kelivo-file:///upload/server-assets/$id';
              part['payload'] = jsonEncode(attachment);
            }
          }
          parts.add(part);
        }
        payload['parts'] = parts;
        result.add(
          SyncRecord(
            kind: record.kind,
            id: record.id,
            updatedAt: record.updatedAt,
            originDevice: record.originDevice,
            serverSeq: record.serverSeq,
            payload: payload,
          ),
        );
      }
      return result;
    } finally {
      client.close();
    }
  }
}
