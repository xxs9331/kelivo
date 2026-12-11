import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../database/business_preferences.dart';
import '../database/chat_database_repository.dart';
import '../services/backup/restore_workspace_lock.dart';
import '../services/backup/backup_activity.dart';
import '../services/chat/chat_service.dart';
import '../services/sync/sync_api_client.dart';
import '../services/sync/server_chat_store.dart';
import '../services/sync/sync_configuration.dart';

class SyncProvider extends ChangeNotifier with WidgetsBindingObserver {
  SyncProvider({
    required this.repository,
    required this.chat,
    required this.directory,
    required this.businessPreferences,
    required this.backupBusy,
  }) {
    _store = ServerChatStore(
      repository: repository,
      directory: directory,
      api: _chatApi,
      currentConversation: () => chat.currentConversationId,
      serverId: () => _settings['serverId'] as String? ?? '',
      active: () => syncChats && (paired || _serverManaged),
      enabled: () => enabled && syncChats && !_changingScope && !_disposed,
      loaded: _loaded.future,
      isBlocked: () =>
          businessPreferences.writesBlockedForRestore ||
          BackupActivity.isActive,
      backup: () async {
        final destination = File('${directory.path}/before-server-chat.sqlite');
        if (!await destination.exists() &&
            await repository.getConversationCount() != 0) {
          await chat.createBackupDatabaseSnapshot(destination);
        }
      },
      onChanged: () async {
        if (chat.initialized && !backupBusy()) {
          await chat.refreshAfterSync();
        }
      },
    );
    repository.writeAuthority = _store;
    WidgetsBinding.instance.addObserver(this);
    businessPreferences.changes.addListener(_configurationChanged);
    unawaited(_load());
  }
  static const key = 'multi_device_sync_v1';
  final ChatDatabaseRepository repository;
  final ChatService chat;
  final Directory directory;
  final BusinessPreferences businessPreferences;
  final bool Function() backupBusy;
  late final ServerChatStore _store;
  final Completer<void> _loaded = Completer<void>();
  SharedPreferences? _prefs;
  Map<String, dynamic> _settings = {};
  bool busy = false;
  bool ready = false;
  bool _disposed = false;
  bool _foreground = true;
  bool _serverManaged = false;
  bool _changingScope = false;
  bool get changingScope => _changingScope;
  bool get syncChats => _settings['syncChats'] == true;
  bool configurationPending = false;
  final Set<SyncApiClient> _chatClients = {};
  String? error;
  DateTime? lastSync;
  Timer? _timer;
  int _failures = 0;
  int _watchGeneration = 0;
  int _watchFailures = 0;
  SyncApiClient? _watchClient;
  Timer? _watchRetry;
  bool _pendingSync = false;
  Future<void>? _operation;
  String get server => _settings['server'] as String? ?? '';
  String get device => _settings['device'] as String? ?? '';
  bool get paired => _settings['token'] != null;
  bool get enabled => paired && _settings['enabled'] == true;
  bool get allowLocalHttp => _settings['allowLocalHttp'] == true;

  Future<void> _load() async {
    try {
      _prefs = await SharedPreferences.getInstance();
      final saved = _prefs!.getString(key);
      if (saved != null) {
        _settings = Map<String, dynamic>.from(jsonDecode(saved) as Map);
      }
      lastSync = DateTime.tryParse(_settings['lastSync'] as String? ?? '');
    } catch (_) {
      error = 'invalid_local_settings';
    }
    _serverManaged =
        _settings['serverManaged'] == true ||
        await repository.syncState('serverChatReady') != null;
    configurationPending = SyncConfiguration.pending(directory).existsSync();
    ready = true;
    error ??= _settings['configError'] as String?;
    _loaded.complete();
    _notify();
    _schedule(const Duration(seconds: 3));
    _startWatch();
  }

  Future<void> _save() async {
    if (!await _prefs!.setString(key, jsonEncode(_settings))) {
      throw StateError('sync_settings_write_failed');
    }
  }

  SyncApiClient _api() => SyncApiClient(
    server,
    deviceId: device,
    token: _settings['token'] as String?,
    allowLocalHttp: allowLocalHttp,
  );

  SyncApiClient _chatApi() {
    late final SyncApiClient client;
    client = SyncApiClient(
      server,
      deviceId: device,
      token: _settings['token'] as String?,
      allowLocalHttp: allowLocalHttp,
      onClose: () => _chatClients.remove(client),
    );
    _chatClients.add(client);
    return client;
  }

  void _configurationChanged() {
    if (!configurationPending) _requestSync();
  }

  Future<void> setSyncChats(bool value) async {
    if (!ready || _changingScope || value == syncChats) return;
    _changingScope = true;
    _timer?.cancel();
    _stopWatch();
    for (final client in _chatClients.toList()) {
      client.close();
    }
    _notify();
    final previous = syncChats;
    try {
      if (value && (paired || _serverManaged) && !chat.initialized) {
        await chat.init();
      }
      await _store.changeMode(() async {
        if (value && (paired || _serverManaged)) {
          await chat.createBackupDatabaseSnapshot(
            File(
              '${directory.path}/before-resume-chat-${DateTime.now().microsecondsSinceEpoch}.sqlite',
            ),
          );
          await _store.resumeFromLocal();
        }
        _settings['syncChats'] = value;
        try {
          await _save();
        } catch (_) {
          _settings['syncChats'] = previous;
          rethrow;
        }
      });
      error = null;
    } catch (e) {
      error = _errorCode(e);
    } finally {
      _changingScope = false;
      _notify();
      if (enabled) {
        _startWatch();
        _schedule(Duration.zero);
      }
    }
  }

  Future<void> pair(String url, String code, {required bool localHttp}) async {
    if (!ready || busy || _store.busy) return;
    busy = true;
    error = null;
    _notify();
    final deviceId = device.isEmpty ? const Uuid().v4() : device;
    SyncApiClient? api;
    try {
      api = SyncApiClient(
        url.trim(),
        deviceId: deviceId,
        allowLocalHttp: localHttp,
      );
      final response = await api.request(
        'POST',
        '/v1/pair/claim',
        body: {
          'code': code.trim(),
          'deviceId': deviceId,
          'deviceName': Platform.localHostname,
          'platform': Platform.operatingSystem,
        },
      );
      final token = response['deviceToken'];
      final id = response['serverId'];
      if (token is! String || token.isEmpty || id is! String || id.isEmpty) {
        throw const FormatException('invalid_pair_response');
      }
      _settings = {
        'server': url.trim(),
        'device': deviceId,
        'token': token,
        'serverId': id,
        'enabled': true,
        'serverManaged': true,
        'allowLocalHttp': localHttp,
        'syncChats': syncChats,
      };
      _serverManaged = true;
      await _save();
    } catch (e) {
      error = _errorCode(e);
    } finally {
      api?.close();
      busy = false;
      _notify();
    }
    if (paired && error == null) {
      _startWatch();
      await sync();
    }
  }

  Future<void> disconnect() async {
    if (busy || _store.busy || !ready) return;
    _timer?.cancel();
    _stopWatch();
    _settings = {
      'device': device,
      'serverManaged': true,
      'syncChats': syncChats,
    };
    _serverManaged = true;
    lastSync = null;
    error = null;
    await _save();
    _notify();
  }

  Future<void> setEnabled(bool value) async {
    if (busy || _store.busy) return;
    _settings['enabled'] = value;
    await _save();
    _notify();
    if (value) {
      _startWatch();
      _schedule(Duration.zero);
    } else {
      _timer?.cancel();
      _stopWatch();
    }
  }

  Future<Map<String, dynamic>> pairingQr() async {
    final api = _api();
    try {
      final code = await api.request('POST', '/v1/pair/code');
      return {'type': 'kelivo-sync', 'server': server, 'code': code['code']};
    } finally {
      api.close();
    }
  }

  Future<void> sync() =>
      _operation ??= _sync().whenComplete(() => _operation = null);
  Future<void> syncConfiguration({required bool upload}) =>
      _operation ??= _sync(
        configurationDirection: upload ? 'upload' : 'download',
      ).whenComplete(() => _operation = null);
  Future<void> _sync({String? configurationDirection}) async {
    if (!ready || !paired || busy || _disposed || _changingScope) return;
    _timer?.cancel();
    _pendingSync = false;
    busy = true;
    error = null;
    _notify();
    SyncApiClient? api;
    try {
      if (businessPreferences.writesBlockedForRestore ||
          BackupActivity.isActive ||
          backupBusy()) {
        throw StateError('sync_restore_busy');
      }
      api = _api();
      final lock = RestoreWorkspaceLock(appDataDirectory: directory);
      await lock.synchronized(() async {
        for (final name in [
          RestoreWorkspaceLock.activeRunFileName,
          RestoreWorkspaceLock.publishingRunFileName,
          RestoreWorkspaceLock.discardingRunFileName,
          RestoreWorkspaceLock.archivingRunFileName,
        ]) {
          if (await File('${lock.workspaceRoot.path}/$name').exists()) {
            throw StateError('sync_restore_busy');
          }
        }
        if (await File(
              '${directory.path}/${RestoreWorkspaceLock.snapshotRecoveryMarkerName}',
            ).exists() ||
            businessPreferences.writesBlockedForRestore ||
            BackupActivity.isActive ||
            backupBusy()) {
          throw StateError('sync_restore_busy');
        }
        if (syncChats && configurationDirection == null) await _store.refresh();
        await SyncConfiguration.synchronize(
          api: api!,
          preferences: businessPreferences,
          directory: directory,
          state: _settings,
          direction: configurationDirection,
        );
        configurationPending = await SyncConfiguration.pending(
          directory,
        ).exists();
        _settings.remove('configError');
        if (backupBusy()) throw StateError('sync_restore_busy');
      });
      lastSync = DateTime.now();
      _settings['lastSync'] = lastSync!.toIso8601String();
      await _save();
      _failures = 0;
    } catch (e) {
      error = _errorCode(e);
      _failures++;
      if (e is SyncApiException && e.status == 401) {
        _settings['enabled'] = false;
        await _save();
      }
    } finally {
      api?.close();
      busy = false;
      _notify();
      if (_pendingSync) {
        _requestSync();
      } else if (error != null && error != 'config_conflict' && enabled) {
        _schedule(
          Duration(seconds: (1 << (_failures.clamp(0, 8))).clamp(1, 300)),
        );
      } else if (!syncChats &&
          enabled &&
          !configurationPending &&
          error == null) {
        _schedule(const Duration(seconds: 60));
      }
    }
  }

  String _errorCode(Object e) => e is SyncApiException
      ? e.code
      : e is StateError
      ? e.message
      : e is FormatException
      ? e.message
      : 'server_unavailable';
  void _schedule(Duration delay) {
    _timer?.cancel();
    if (!_disposed && enabled && _foreground) {
      _timer = Timer(delay, () => unawaited(sync()));
    }
  }

  void _requestSync() {
    if (!ready || !enabled || !_foreground || _disposed || _changingScope) {
      return;
    }
    if (busy) {
      _pendingSync = true;
      return;
    }
    _schedule(const Duration(milliseconds: 200));
  }

  void _startWatch() {
    if (_disposed ||
        !_foreground ||
        !enabled ||
        !syncChats ||
        _changingScope ||
        server.isEmpty ||
        _watchClient != null) {
      return;
    }
    final generation = ++_watchGeneration;
    final api = _api();
    _watchClient = api;
    unawaited(_watch(api, generation));
  }

  Future<void> _watch(SyncApiClient api, int generation) async {
    try {
      await for (final cursor in api.changes()) {
        if (generation != _watchGeneration) break;
        _watchFailures = 0;
        final local =
            int.tryParse(await repository.syncState('cursor') ?? '0') ?? 0;
        if (cursor > local) _requestSync();
      }
    } catch (e) {
      if (generation != _watchGeneration || _disposed) return;
      if (e is SyncApiException && e.status == 401) {
        _settings['enabled'] = false;
        await _save();
        error = 'invalid_token';
        _notify();
      }
    } finally {
      api.close();
      if (identical(_watchClient, api)) _watchClient = null;
      if (generation == _watchGeneration &&
          !_disposed &&
          _foreground &&
          enabled) {
        _watchFailures++;
        _watchRetry = Timer(
          Duration(seconds: (1 << _watchFailures.clamp(0, 6)).clamp(1, 60)),
          _startWatch,
        );
      }
    }
  }

  void _stopWatch() {
    _watchGeneration++;
    _watchRetry?.cancel();
    _watchClient?.close();
    _watchClient = null;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (_foreground && enabled) {
      _startWatch();
      _schedule(Duration.zero);
    } else {
      _timer?.cancel();
      _stopWatch();
    }
  }

  @override
  void dispose() {
    // Keep the gate installed: chat sync requires confirmation until explicitly disabled.
    _disposed = true;
    _timer?.cancel();
    _stopWatch();
    for (final client in _chatClients.toList()) {
      client.close();
    }
    businessPreferences.changes.removeListener(_configurationChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}
