import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:drift_dev/api/migrations_native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/database/schema_migrations.dart';

import 'generated_schema/schema.dart';
import 'generated_schema/schema_v1.dart' as v1;
import 'generated_schema/schema_v2.dart' as v2;
import 'generated_schema/schema_v3.dart' as v3;

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory workspace;
  late SchemaVerifier verifier;

  setUpAll(() {
    verifier = SchemaVerifier(GeneratedHelper());
  });

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('schema-migrations-test');
  });

  tearDown(() async {
    if (await workspace.exists()) {
      await workspace.delete(recursive: true);
    }
  });

  File databasePath() =>
      File('${workspace.path}/${AppDatabase.databaseFileName}');

  /// Writes a real schema-1 database containing one conversation and returns it.
  Future<File> createV1Database({String conversationId = 'conv-1'}) async {
    final file = databasePath();
    final database = v1.DatabaseAtV1(NativeDatabase(file));
    try {
      await database.customStatement('PRAGMA user_version = 1;');
      await database.customStatement(
        'INSERT INTO conversation_rows '
        '(id, title, created_at, updated_at, is_pinned, truncate_index, '
        'version_selections_json, last_summarized_message_count, '
        'chat_suggestions_json, last_memory_extracted_order) '
        "VALUES ('$conversationId', 'Legacy chat', 1, 2, 0, -1, '{}', 0, "
        "'[]', -1);",
      );
    } finally {
      await database.close();
    }
    // NativeDatabase leaves the file in WAL mode; fold it back so the tests
    // below see a self-contained database, exactly like a shipped one.
    final raw = sqlite.sqlite3.open(file.path);
    try {
      raw.execute('PRAGMA wal_checkpoint(TRUNCATE);');
      raw.select('PRAGMA journal_mode = DELETE;');
    } finally {
      raw.close();
    }
    return file;
  }

  List<String> columnsOf(File file, String table) {
    final raw = sqlite.sqlite3.open(file.path, mode: sqlite.OpenMode.readOnly);
    try {
      return raw
          .select('PRAGMA table_info($table);')
          .map((row) => row['name'] as String)
          .toList(growable: false);
    } finally {
      raw.close();
    }
  }

  test('upgrades a schema 1 file to the current schema in place', () async {
    final file = await createV1Database();
    final before = columnsOf(file, 'conversation_rows');
    expect(before, isNot(contains('chat_model_provider')));

    final outcome = await SchemaMigrations.upgradeFileInPlace(file);

    expect(outcome.fromVersion, 1);
    expect(outcome.toVersion, AppDatabase.currentSchemaVersion);
    expect(outcome.upgraded, isTrue);
    expect(
      SchemaMigrations.readSchemaVersion(file),
      AppDatabase.currentSchemaVersion,
    );
    expect(columnsOf(file, 'conversation_rows'), [
      ...before,
      'chat_model_provider',
      'chat_model_id',
      'extras_json',
    ]);

    final raw = sqlite.sqlite3.open(file.path, mode: sqlite.OpenMode.readOnly);
    try {
      final rows = raw.select('SELECT * FROM conversation_rows;');
      expect(rows, hasLength(1));
      expect(rows.single['id'], 'conv-1');
      expect(rows.single['chat_model_provider'], isNull);
      expect(rows.single['chat_model_id'], isNull);
      expect(rows.single['extras_json'], '{}');
    } finally {
      raw.close();
    }
  });

  test('upgrades a schema 2 file preserving message rows', () async {
    final file = databasePath();
    final database = v2.DatabaseAtV2(NativeDatabase(file));
    try {
      await database.customStatement('PRAGMA user_version = 2;');
      await database.customStatement(
        'INSERT INTO conversation_rows '
        '(id, title, created_at, updated_at, is_pinned, truncate_index, '
        'version_selections_json, last_summarized_message_count, '
        'chat_suggestions_json, last_memory_extracted_order) '
        "VALUES ('conv-2', 'Schema 2 chat', 1, 2, 0, -1, '{}', 0, '[]', -1);",
      );
      await database.customStatement(
        'INSERT INTO message_rows '
        '(id, conversation_id, role, timestamp, is_streaming, version, '
        'message_order) '
        "VALUES ('msg-1', 'conv-2', 'user', 3, 0, 0, 0);",
      );
    } finally {
      await database.close();
    }
    final checkpoint = sqlite.sqlite3.open(file.path);
    try {
      checkpoint.execute('PRAGMA wal_checkpoint(TRUNCATE);');
      checkpoint.select('PRAGMA journal_mode = DELETE;');
    } finally {
      checkpoint.close();
    }

    final outcome = await SchemaMigrations.upgradeFileInPlace(file);

    expect(outcome.fromVersion, 2);
    expect(outcome.toVersion, AppDatabase.currentSchemaVersion);
    expect(outcome.upgraded, isTrue);

    final raw = sqlite.sqlite3.open(file.path, mode: sqlite.OpenMode.readOnly);
    try {
      final message = raw.select('SELECT * FROM message_rows;').single;
      expect(message['id'], 'msg-1');
      // v3 columns arrive with their documented defaults: updated_at null
      // (reads as "= timestamp"), sender_id null, extras_json '{}'.
      expect(message['updated_at'], isNull);
      expect(message['sender_id'], isNull);
      expect(message['extras_json'], '{}');
      for (final table in ['tombstone_rows', 'extension_entity_rows']) {
        expect(
          raw.select(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?;",
            [table],
          ),
          hasLength(1),
        );
        expect(raw.select('SELECT * FROM $table;'), isEmpty);
      }
      // stepByStep does not create indexes automatically; prove the migration
      // step remembered to.
      expect(
        raw.select(
          "SELECT name FROM sqlite_master WHERE type = 'index' AND name = ?;",
          ['idx_extension_entities_kind_order'],
        ),
        hasLength(1),
      );
    } finally {
      raw.close();
    }
  });

  test('migrated shape matches a freshly created database', () async {
    final file = await createV1Database();
    final database = AppDatabase(AppDatabase.upgradeExecutor(file));
    try {
      await verifier.migrateAndValidate(
        database,
        AppDatabase.currentSchemaVersion,
        options: const ValidationOptions(validateDropped: true),
      );
    } finally {
      await database.close();
    }
  });

  test('schema 3 upgrades to sync tables and live tracking', () async {
    final file = databasePath();
    final old = v3.DatabaseAtV3(NativeDatabase(file));
    await old.customStatement('PRAGMA user_version=3');
    await old.customStatement(
      "INSERT INTO conversation_rows(id,title,created_at,updated_at) VALUES ('existing','Old chat',100,100)",
    );
    await old.close();
    final outcome = await SchemaMigrations.upgradeFileInPlace(file);
    expect(outcome.fromVersion, 3);
    expect(outcome.toVersion, AppDatabase.currentSchemaVersion);
    final repo = ChatDatabaseRepository.open(file: file);
    try {
      await repo.ensureReady();
      expect((await repo.getConversation('existing'))!.title, 'Old chat');
      await repo.deleteConversation('existing');
      final raw = sqlite.sqlite3.open(
        file.path,
        mode: sqlite.OpenMode.readOnly,
      );
      try {
        expect(
          raw.select('SELECT * FROM sync_change_log_rows WHERE deleted=1'),
          isNotEmpty,
        );
        expect(
          raw.select(
            "SELECT name FROM sqlite_master WHERE name='idx_sync_pending'",
          ),
          hasLength(1),
        );
      } finally {
        raw.close();
      }
    } finally {
      await repo.close();
    }
  });

  for (final version in [4, 5]) {
    test('upgrades published schema $version without losing its data', () async {
      final file = databasePath();
      final old = GeneratedHelper().databaseForVersion(
        NativeDatabase(file),
        version,
      );
      await old.customStatement('PRAGMA user_version=$version');
      await old.customStatement(
        "INSERT INTO conversation_rows(id,title,created_at,updated_at) VALUES ('existing','Keep this chat',100,100)",
      );
      if (version == 4) {
        await old.customStatement(
          "INSERT INTO sync_state_rows(key,value) VALUES ('cursor','123')",
        );
        await old.customStatement(
          "INSERT INTO sync_change_log_rows(kind,entity_id,updated_at,deleted) VALUES ('conversation','existing',100,0)",
        );
      } else {
        await old.customStatement(
          "INSERT INTO message_rows(id,conversation_id,role,timestamp,message_order) VALUES ('revision','existing','assistant',100,0)",
        );
        await old.customStatement(
          "INSERT INTO gen_ui_surface_state_rows(revision_id,surface_key,source_hash,updated_at) VALUES ('revision','surface','hash',100)",
        );
      }
      await old.close();
      await SchemaMigrations.upgradeFileInPlace(file);
      final repo = ChatDatabaseRepository.open(file: file);
      try {
        await repo.ensureReady();
        expect(
          (await repo.getConversation('existing'))!.title,
          'Keep this chat',
        );
        final raw = sqlite.sqlite3.open(
          file.path,
          mode: sqlite.OpenMode.readOnly,
        );
        try {
          expect(raw.userVersion, 6);
          expect(
            raw.select(
              "SELECT name FROM sqlite_schema WHERE name IN ('sync_state_rows','sync_change_log_rows','gen_ui_surface_state_rows')",
            ),
            hasLength(3),
          );
          if (version == 4) {
            expect(
              raw
                  .select(
                    "SELECT value FROM sync_state_rows WHERE key='cursor'",
                  )
                  .single['value'],
              '123',
            );
            expect(
              raw.select(
                "SELECT * FROM sync_change_log_rows WHERE entity_id='existing'",
              ),
              isNotEmpty,
            );
          } else {
            expect(
              raw
                  .select(
                    "SELECT source_hash FROM gen_ui_surface_state_rows WHERE revision_id='revision'",
                  )
                  .single['source_hash'],
              'hash',
            );
          }
        } finally {
          raw.close();
        }
      } finally {
        await repo.close();
      }
    });
  }

  test('upgrading is idempotent and does not rewrite a current file', () async {
    final file = await createV1Database();
    await SchemaMigrations.upgradeFileInPlace(file);
    final bytes = await file.readAsBytes();

    final second = await SchemaMigrations.upgradeFileInPlace(file);

    expect(second.upgraded, isFalse);
    expect(second.fromVersion, AppDatabase.currentSchemaVersion);
    expect(await file.readAsBytes(), bytes);
  });

  test('rejects an unpublished schema without touching the file', () async {
    final file = await createV1Database();
    final raw = sqlite.sqlite3.open(file.path);
    try {
      raw.userVersion = AppDatabase.currentSchemaVersion + 1;
    } finally {
      raw.close();
    }
    final bytes = await file.readAsBytes();

    await expectLater(
      SchemaMigrations.upgradeFileInPlace(file),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'database_schema_version',
        ),
      ),
    );
    expect(await file.readAsBytes(), bytes);
  });

  group('migrateInstalledDatabase', () {
    test('upgrades and leaves no pre-migration copy behind', () async {
      final file = await createV1Database();

      final outcome = await ChatDatabaseRepository.migrateInstalledDatabase(
        file,
      );

      expect(outcome.fromVersion, 1);
      expect(outcome.upgraded, isTrue);
      expect(
        ChatDatabaseRepository.inspectInstalledDatabase(
          file,
          validateContents: true,
        ).schemaVersion,
        AppDatabase.currentSchemaVersion,
      );
      expect(
        await workspace
            .list()
            .where(
              (e) => e.path.contains(
                ChatDatabaseRepository.premigrationBackupPrefix,
              ),
            )
            .isEmpty,
        isTrue,
      );
    });

    test('a current-schema file is validated without being written', () async {
      final file = await createV1Database();
      await SchemaMigrations.upgradeFileInPlace(file);
      final modified = await file.lastModified();
      final bytes = await file.readAsBytes();

      final outcome = await ChatDatabaseRepository.migrateInstalledDatabase(
        file,
      );

      expect(outcome.upgraded, isFalse);
      expect(await file.readAsBytes(), bytes);
      expect(await file.lastModified(), modified);
    });

    test('rolls back to the original file when validation fails', () async {
      final file = await createV1Database();
      // Post-migration validation requires every table; dropping one makes the
      // upgraded database fail _validateRawStructure.
      final raw = sqlite.sqlite3.open(file.path);
      try {
        raw.execute('DROP TABLE preference_rows;');
        raw.execute('PRAGMA wal_checkpoint(TRUNCATE);');
      } finally {
        raw.close();
      }
      final bytes = await file.readAsBytes();

      await expectLater(
        ChatDatabaseRepository.migrateInstalledDatabase(file),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'database_migration_failed:1',
          ),
        ),
      );

      expect(SchemaMigrations.readSchemaVersion(file), 1);
      expect(await file.readAsBytes(), bytes);
      expect(
        await workspace
            .list()
            .where(
              (e) => e.path.contains(
                ChatDatabaseRepository.premigrationBackupPrefix,
              ),
            )
            .isEmpty,
        isTrue,
      );
    });
  });

  test('an ordinary open never migrates implicitly', () async {
    final file = await createV1Database();
    final database = AppDatabase.open(file: file);

    // The guard runs in drift's worker isolate, so the StateError arrives
    // wrapped in a DriftRemoteException.
    await expectLater(
      database.customSelect('SELECT 1;').getSingle(),
      throwsA(
        predicate(
          (e) => e.toString().contains('database_schema_version'),
          'reports database_schema_version',
        ),
      ),
    );
    await database.close();
    expect(SchemaMigrations.readSchemaVersion(file), 1);
  });
}
