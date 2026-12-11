import 'dart:io';

import 'package:Kelivo/utils/app_directories.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:path/path.dart' as p;

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'desktop sync-test builds never open the ordinary data directory',
    () async {
      final root = await Directory.systemTemp.createTemp('kelivo-isolation-');
      final previous = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(root.path);
      addTearDown(() async {
        PathProviderPlatform.instance = previous;
        debugDefaultTargetPlatformOverride = null;
        await root.delete(recursive: true);
      });
      for (final platform in [
        TargetPlatform.windows,
        TargetPlatform.macOS,
        TargetPlatform.linux,
      ]) {
        debugDefaultTargetPlatformOverride = platform;
        expect(
          (await AppDirectories.getAppDataDirectory()).path,
          p.join(root.path, 'sync-test'),
        );
        expect(await root.list().isEmpty, isTrue);
      }
    },
    skip: !const bool.fromEnvironment('KELIVO_SYNC_TEST'),
  );
}
