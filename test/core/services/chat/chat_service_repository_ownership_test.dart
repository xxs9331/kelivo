import 'dart:io';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/conversation.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/features/home/controllers/chat_controller.dart';

class _SnapshotAuthority implements ChatWriteAuthority {
  _SnapshotAuthority(this.initialize);
  final Future<void> Function() initialize;
  int writes = 0;

  @override
  Future<T> write<T>(Future<T> Function() action) async {
    writes++;
    await initialize();
    return action();
  }

  @override
  Future<void> commit(List<Map<String, dynamic>> records) async {}

  @override
  Future<void> refresh() async {}
}

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.path);

  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getApplicationCachePath() async => '$path/cache';

  @override
  Future<String?> getTemporaryPath() async => '$path/tmp';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  late PathProviderPlatform previousPathProvider;
  late ChatDatabaseRepository repository;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'kelivo_chat_service_repository_ownership_',
    );
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProviderPlatform(directory.path);
    repository = ChatDatabaseRepository.open(
      file: File('${directory.path}/kelivo.db'),
    );
    await repository.ensureReady();
  });

  tearDown(() async {
    PathProviderPlatform.instance = previousPathProvider;
    await repository.close();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test('closing ChatService does not close an injected repository', () async {
    final service = ChatService(existingRepository: repository);

    await service.init();
    await service.close();

    expect(await repository.getConversationCount(), 0);
  });

  test('sync refresh updates the open timeline without reopening it', () async {
    await repository.putConversation(Conversation(id: 'synced', title: 'Chat'));
    final service = ChatService(existingRepository: repository);
    await service.init();
    final controller = ChatController(chatService: service);
    addTearDown(() async {
      controller.dispose();
      await service.close();
    });
    await controller.setCurrentConversationAndLoad(
      service.getConversation('synced'),
    );
    final firstRefresh = Completer<void>();
    controller.addListener(() {
      if (!firstRefresh.isCompleted &&
          controller.messages.any((m) => m.id == 'remote')) {
        firstRefresh.complete();
      }
    });
    await repository.putMessage(
      ChatMessage(
        id: 'remote',
        conversationId: 'synced',
        role: 'assistant',
        content: 'Desktop reply',
      ),
    );
    await service.refreshAfterSync();
    await firstRefresh.future.timeout(const Duration(seconds: 3));
    expect(controller.currentConversation?.id, 'synced');
    expect(controller.messages.single.content, 'Desktop reply');

    final edited = Completer<void>();
    controller.addListener(() {
      if (!edited.isCompleted &&
          controller.messages.singleOrNull?.content == 'Edited reply') {
        edited.complete();
      }
    });
    await repository.putMessage(
      ChatMessage(
        id: 'remote',
        conversationId: 'synced',
        role: 'assistant',
        content: 'Edited reply',
      ),
    );
    await service.refreshAfterSync();
    await edited.future.timeout(const Duration(seconds: 3));
    expect(controller.messages.single.content, 'Edited reply');
  });

  test(
    'paired startup opens cached history before migration takes a snapshot',
    () async {
      await repository.putConversation(
        Conversation(id: 'cached', title: 'History'),
      );
      final service = ChatService(existingRepository: repository);
      final authority = _SnapshotAuthority(service.init);
      repository.writeAuthority = authority;
      addTearDown(service.close);

      await service.init().timeout(const Duration(seconds: 3));
      expect(service.initialized, isTrue);
      expect(await repository.getConversation('cached'), isNotNull);
      expect(authority.writes, 0);
      await service.runAssetReferenceMaintenance();
      await service.runAssetMaintenance();
      expect(authority.writes, 0);

      await repository.putConversation(
        Conversation(id: 'saved', title: 'New chat'),
      );
      expect(authority.writes, greaterThanOrEqualTo(1));
    },
  );
}
