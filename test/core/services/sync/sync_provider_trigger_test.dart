import 'dart:convert';
import 'dart:io';
import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/business_preferences.dart';
import 'package:Kelivo/core/database/business_repository.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/providers/sync_provider.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';

class _Chat extends ChatService {
  _Chat(ChatDatabaseRepository repository)
    : super(existingRepository: repository);

  void messageChanged() => notifyListeners();
}

class _Sync extends SyncProvider {
  _Sync(
    ChatDatabaseRepository repository,
    _Chat chat,
    Directory directory,
    BusinessPreferences preferences,
  ) : super(
        repository: repository,
        chat: chat,
        directory: directory,
        businessPreferences: preferences,
        backupBusy: () => false,
      );

  int calls = 0;

  @override
  Future<void> sync() async => calls++;
}

void main() {
  testWidgets(
    'cache notifications never upload; resume refreshes server history',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        SyncProvider.key: jsonEncode({
          'token': 'test-token',
          'enabled': true,
          'syncChats': true,
          'device': 'test-device',
        }),
      });
      final directory = Directory.systemTemp.createTempSync(
        'kelivo_sync_trigger_',
      );
      final database = AppDatabase(NativeDatabase.memory());
      final repository = ChatDatabaseRepository(database);
      await tester.runAsync(repository.ensureReady);
      final chat = _Chat(repository);
      final sync = _Sync(
        repository,
        chat,
        directory,
        BusinessPreferences(BusinessRepository(database)),
      );
      addTearDown(() async {
        sync.dispose();
        chat.dispose();
        await repository.close();
        directory.deleteSync(recursive: true);
      });
      await tester.pump();
      expect(sync.ready, isTrue);
      await tester.pump(const Duration(seconds: 3));
      expect(sync.calls, 1);
      chat.messageChanged();
      await tester.pump(const Duration(seconds: 30));
      expect(
        sync.calls,
        1,
        reason: 'typing and idle time must not poll the server',
      );
      chat.messageChanged();
      chat.messageChanged();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(sync.calls, 1);
      chat.messageChanged();
      await tester.pump();
      sync.didChangeAppLifecycleState(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 10));
      chat.messageChanged();
      await tester.pump(const Duration(seconds: 10));
      expect(sync.calls, 1);
      sync.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await tester.pump(const Duration(milliseconds: 1));
      expect(sync.calls, 2);
    },
  );
}
