import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../database/business_preferences.dart';
import '../../database/business_settings_router.dart';
import '../../database/backup_content_filter.dart';
import '../../database/backup_portability.dart';
import '../../models/backup_scope.dart';
import '../backup/restore_durability.dart';
import 'sync_api_client.dart';

/// Small configuration snapshots never read or transfer chat rows or assets.
final class SyncConfiguration {
  static const syncKey = 'multi_device_sync_v1';
  static const _excluded = {
    BackupCategory.chats,
    BackupCategory.files,
    BackupCategory.memories,
    BackupCategory.workspaces,
    BackupCategory.skills,
    BackupCategory.mcp,
    BackupCategory.environmentVariables,
  };
  static const _privateFields = {
    'apiKey',
    'apiKeys',
    'oauthCredentials',
    'accessToken',
    'refreshToken',
    'password',
    'secret',
    'secretKey',
    'accessKey',
    'accessKeyId',
    'secretAccessKey',
    'sessionToken',
    'serviceAccountJson',
    'proxyPassword',
    'proxyUsername',
    'proxyHost',
    'customHeaders',
    'customBody',
    'headers',
    'authorization',
    'token',
    'localToolIds',
    'mcpServerIds',
    'skillIds',
    'healthDataTypeIds',
    'modelDirectory',
    'defaultWorkspaceId',
    'defaultWorkspaceSetup',
    'defaultWorkspaceChangeToken',
  };
  static bool _allowed(String key) =>
      key.endsWith('_v1') &&
      // Enabling automatic model requests requires this device's own choice.
      key != 'compression_defaults_v1' &&
      key != 'native_compression_v1' &&
      !BusinessKeyRegistry.localOnlyKeys.contains(key) &&
      !BackupPortability.devicePreferenceKeys.contains(key) &&
      !_excluded.contains(BackupContentFilter.categoryForKey(key)) &&
      !RegExp(
        r'backup|webdav|s3_|proxy|oauth|credential|secret|api_key|restore_|scheduled|app_launch|environment_|font.*path',
      ).hasMatch(key);

  static Object? _scrub(Object? value, {Object? local}) {
    if (value is Map) {
      final keys = {
        ...value.keys.cast<String>(),
        if (local is Map)
          ...local.keys.cast<String>().where(_privateFields.contains),
      }.toList()..sort();
      return <String, Object?>{
        for (final key in keys)
          key: _privateFields.contains(key)
              ? (local is Map && local.containsKey(key)
                    ? local[key]
                    : key == 'defaultWorkspaceSetup'
                    ? 'suggest'
                    : key == 'oauthCredentials'
                    ? null
                    : value[key] is List
                    ? []
                    : value[key] is Map
                    ? {}
                    : value[key] is String
                    ? ''
                    : null)
              : _scrub(value[key], local: local is Map ? local[key] : null),
      };
    }
    if (value is List) {
      return [
        for (final item in value)
          _scrub(
            item,
            local: item is Map && item['id'] != null && local is List
                ? local
                      .whereType<Map>()
                      .where((row) => row['id'] == item['id'])
                      .firstOrNull
                : null,
          ),
      ];
    }
    return value;
  }

  static Map<String, Object> snapshot(BusinessPreferences preferences) => {
    for (final key in (preferences.getKeys().where(_allowed).toList()..sort()))
      key: _portable(preferences.get(key)!),
  };
  static Object _portable(Object value, {Object? local}) {
    if (value is String && (value.startsWith('{') || value.startsWith('['))) {
      Object? decoded;
      try {
        decoded = jsonDecode(value);
      } on FormatException {
        return value;
      }
      Object? decodedLocal;
      if (local is String) {
        try {
          decodedLocal = jsonDecode(local);
        } catch (_) {}
      }
      return jsonEncode(_scrub(decoded, local: decodedLocal));
    }
    return _scrub(value, local: local)!;
  }

  static String hash(Map<String, Object> values) =>
      sha256.convert(utf8.encode(jsonEncode(values))).toString();
  static File pending(Directory directory) =>
      File('${directory.path}/sync-config-pending.json');

  static Map<String, Object> validate(Object? raw) {
    if (raw is! Map ||
        raw.length > 1000 ||
        utf8.encode(jsonEncode(raw)).length > 2 * 1024 * 1024 ||
        raw.keys.any((key) => key is! String || !_allowed(key))) {
      throw const FormatException('invalid_sync_config');
    }
    final keys = raw.keys.cast<String>().toList()..sort();
    final result = <String, Object>{};
    for (final key in keys) {
      final value = raw[key];
      if (value is! String &&
          value is! bool &&
          value is! num &&
          value is! List) {
        throw const FormatException('invalid_sync_config');
      }
      result[key] = _portable(value as Object);
    }
    BusinessSettingsRouter.normalizeAndRoute(result);
    return result;
  }

  static Future<void> _write(File file, Object value) async {
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.create();
    final durability = RestorePlatformDurability();
    await durability.restrictFile(temp);
    await temp.writeAsString(jsonEncode(value), flush: true);
    await durability.renameAndSync(source: temp, targetPath: file.path);
  }

  static Future<void> synchronize({
    required SyncApiClient api,
    required BusinessPreferences preferences,
    required Directory directory,
    required Map<String, dynamic> state,
    String? direction,
  }) async {
    await preferences.flushPendingWrites();
    final local = snapshot(preferences);
    final localHash = hash(local);
    if (direction == null && await pending(directory).exists()) return;
    final remote = await api.request('GET', '/v1/config');
    final revision = remote['revision'];
    if (revision is! int || revision < 0) {
      throw const FormatException('invalid_sync_config');
    }
    final data = revision == 0
        ? <String, Object>{}
        : validate(remote['settings']);
    final remoteHash = hash(data);
    final knownRevision = state['configRevision'] as int? ?? 0;
    final knownHash = state['configHash'] as String?;
    final upload =
        direction == 'upload' ||
        revision == 0 ||
        (direction == null &&
            revision == knownRevision &&
            localHash != knownHash);
    if (direction == null &&
        revision != knownRevision &&
        knownHash != null &&
        localHash != knownHash &&
        localHash != remoteHash) {
      throw StateError('config_conflict');
    }
    if (upload) {
      final saved = await api.request(
        'PUT',
        '/v1/config',
        body: {'baseRevision': revision, 'settings': local},
      );
      if (saved['revision'] is! int || (saved['revision'] as int) <= revision) {
        throw const FormatException('invalid_sync_config');
      }
      if (await pending(directory).exists()) await pending(directory).delete();
      state['configRevision'] = saved['revision'];
      state['configHash'] = localHash;
      return;
    }
    if (localHash != remoteHash) {
      await _write(pending(directory), {
        'serverId': state['serverId'],
        'baseHash': localHash,
        'settings': data,
      });
    }
    state['configRevision'] = revision;
    state['configHash'] = remoteHash;
  }

  /// Runs before providers are constructed, so no live settings are replaced.
  static Future<void> applyPending(
    BusinessPreferences preferences,
    Directory directory,
  ) async {
    final file = pending(directory);
    if (!await file.exists()) return;
    final prefs = await SharedPreferences.getInstance();
    final state = Map<String, dynamic>.from(
      jsonDecode(prefs.getString(syncKey) ?? '{}') as Map,
    );
    try {
      if (await file.length() > 2 * 1024 * 1024) {
        throw const FormatException('invalid_sync_config');
      }
      final staged = jsonDecode(await file.readAsString()) as Map;
      if (staged['serverId'] != state['serverId']) {
        throw StateError('config_conflict');
      }
      final local = snapshot(preferences);
      if (hash(local) != staged['baseHash']) {
        throw StateError('config_conflict');
      }
      final incoming = validate(staged['settings']);
      final merged = <String, Object>{
        for (final entry in incoming.entries)
          entry.key: _portable(entry.value, local: preferences.get(entry.key)),
      };
      await _write(File('${directory.path}/before-config-sync.json'), local);
      await preferences.applySyncedConfiguration(merged);
      await file.delete();
      state.remove('configError');
    } catch (_) {
      state['configError'] = 'config_conflict';
    }
    if (!await prefs.setString(syncKey, jsonEncode(state))) {
      throw StateError('sync_settings_write_failed');
    }
  }
}
