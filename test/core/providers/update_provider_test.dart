import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/providers/update_provider.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/shared/widgets/app_update_card.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:open_filex/open_filex.dart';
// Existing path_provider plugin's test hooks.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

final apkBytes = utf8.encode(
  'synthetic APK payload for download integrity tests',
);

Map<String, dynamic> release({int build = 89}) => {
  'app': UpdateProvider.customPackage,
  'latest': {
    'version': '1.3.1',
    'build': build,
    'sha256': sha256.convert(apkBytes).toString(),
    'sizeBytes': apkBytes.length,
    'downloads': {
      'android': 'https://sync.swlyes.top/updates/kelivo-$build.apk',
    },
  },
};

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

Future<void> waitForUpdate(UpdateProvider provider) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (provider.checking || provider.downloading) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('update did not finish');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late PathProviderPlatform previousPaths;
  late int validations;
  late int installs;
  late bool allowInstall;
  const storage = MethodChannel('app.device_storage');
  const permissions = MethodChannel('flutter.baseflow.com/permissions/methods');

  UpdateProvider providerFor(http.Client client) => UpdateProvider(
    client: client,
    openInstaller: (path) async {
      expect(await File(path).readAsBytes(), apkBytes);
      installs++;
      return OpenResult();
    },
  );

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    PackageInfo.setMockInitialValues(
      appName: 'Kelivo',
      packageName: UpdateProvider.customPackage,
      version: '1.3.1',
      buildNumber: '88',
      buildSignature: '',
    );
    directory = await Directory.systemTemp.createTemp('kelivo-update-test-');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(directory.path);
    validations = 0;
    installs = 0;
    allowInstall = true;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(storage, (call) async {
      expect(call.method, 'validateUpdateApk');
      expect(call.arguments['build'], 89);
      expect(
        await File(call.arguments['path'] as String).readAsBytes(),
        apkBytes,
      );
      validations++;
      return null;
    });
    messenger.setMockMethodCallHandler(permissions, (call) async {
      expect(call.method, 'requestPermissions');
      return {Permission.requestInstallPackages.value: allowInstall ? 1 : 0};
    });
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    PathProviderPlatform.instance = previousPaths;
    await directory.delete(recursive: true);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final channel in [storage, permissions]) {
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  test(
    'custom channel compares builds even when the semantic version is unchanged',
    () async {
      var data = release();
      final provider = providerFor(
        MockClient((req) async {
          expect(req.url.host, 'sync.swlyes.top');
          expect(req.url.path, '/updates/update.json');
          return http.Response(jsonEncode(data), 200);
        }),
      );
      addTearDown(provider.dispose);
      await provider.checkForUpdates();
      expect(provider.available?.build, 89);
      expect(provider.isCustomAndroid, isTrue);
      data = release(build: 88);
      await provider.checkForUpdates();
      expect(provider.available, isNull);
      data = release(build: 87);
      await provider.checkForUpdates();
      expect(provider.available, isNull);
      expect(installs, 0);
    },
  );

  test(
    'official installs keep the official channel and semantic version comparison',
    () async {
      PackageInfo.setMockInitialValues(
        appName: 'Kelivo',
        packageName: 'com.psyche.kelivo',
        version: '1.3.1',
        buildNumber: '88',
        buildSignature: '',
      );
      final provider = providerFor(
        MockClient((req) async {
          expect(req.url.host, 'kelivo.psycheas.top');
          return http.Response(jsonEncode(release()), 200);
        }),
      );
      addTearDown(provider.dispose);
      await provider.checkForUpdates(install: true);
      expect(provider.isCustomAndroid, isFalse);
      expect(provider.available, isNull);
      expect(installs, 0);
    },
  );

  test(
    'invalid app, hash, size and off-server download URLs are rejected',
    () async {
      var data = release();
      final provider = providerFor(
        MockClient((_) async => http.Response(jsonEncode(data), 200)),
      );
      addTearDown(provider.dispose);
      await provider.checkForUpdates();
      expect(provider.available, isNotNull);
      for (final mutation in <void Function(Map<String, dynamic>)>[
        (m) => m['app'] = 'another.app',
        (m) => m['latest']['sha256'] = 'bad',
        (m) => m['latest']['sizeBytes'] = 300 * 1024 * 1024,
        (m) => m['latest']['downloads']['android'] =
            'http://sync.swlyes.top/updates/a.apk',
        (m) => m['latest']['downloads']['android'] =
            'https://other.test/updates/a.apk',
        (m) => m['latest']['downloads']['android'] =
            'https://download.swlyes.top.other.test/updates/a.apk',
        (m) => m['latest']['downloads']['android'] =
            'http://download.swlyes.top/updates/a.apk',
      ]) {
        data = release();
        mutation(data);
        await provider.checkForUpdates(install: true);
        expect(provider.error, isNotNull);
        expect(provider.available, isNull);
      }
      expect(validations, 0);
      expect(installs, 0);
    },
  );

  test(
    'OSS downloads use the custom domain and keep integrity and installer checks',
    () async {
      final data = release();
      data['latest']['downloads']['android'] =
          'https://download.swlyes.top/updates/kelivo-89.apk';
      final provider = providerFor(
        MockClient((req) async {
          if (req.url.path.endsWith('.apk')) {
            expect(req.url.host, 'download.swlyes.top');
            expect(req.followRedirects, isFalse);
            return http.Response.bytes(apkBytes, 200);
          }
          expect(req.url.host, 'sync.swlyes.top');
          return http.Response(jsonEncode(data), 200);
        }),
      );
      addTearDown(provider.dispose);
      await provider.checkForUpdates(install: true);
      expect(provider.error, isNull);
      expect(validations, 1);
      expect(installs, 1);
    },
  );

  test(
    'automatic download verifies the APK, preserves environment files and caches retries',
    () async {
      var downloads = 0;
      final environment = File(
        '${directory.path}/environment/rootfs/user-config',
      );
      await environment.parent.create(recursive: true);
      await environment.writeAsString('keep my Linux environment');
      final provider = providerFor(
        MockClient((req) async {
          if (req.url.path.endsWith('.apk')) {
            downloads++;
            expect(req.followRedirects, isFalse);
            return http.Response.bytes(apkBytes, 200);
          }
          return http.Response(jsonEncode(release()), 200);
        }),
      );
      addTearDown(provider.dispose);
      await provider.checkForUpdates(install: true);
      expect(provider.error, isNull);
      expect(provider.downloadProgress, 1);
      expect(installs, 1);
      await provider.downloadAndInstall();
      expect(downloads, 1);
      expect(validations, 2);
      expect(installs, 2);
      expect(await environment.readAsString(), 'keep my Linux environment');
    },
  );

  test(
    'bad or truncated APKs never reach the installer; a corrected retry succeeds',
    () async {
      List<int> downloaded = utf8.encode('corrupt');
      final provider = providerFor(
        MockClient(
          (req) async => req.url.path.endsWith('.apk')
              ? http.Response.bytes(downloaded, 200)
              : http.Response(jsonEncode(release()), 200),
        ),
      );
      addTearDown(provider.dispose);
      for (final bytes in [
        utf8.encode('corrupt'),
        List<int>.filled(apkBytes.length, 0),
      ]) {
        downloaded = bytes;
        await provider.checkForUpdates(install: true);
        expect(provider.error, isNotNull);
        expect(provider.downloading, isFalse);
        expect(
          await File('${directory.path}/updates/kelivo-89.apk.part').exists(),
          isFalse,
        );
        expect(installs, 0);
        expect(validations, 0);
      }
      downloaded = apkBytes;
      await provider.downloadAndInstall();
      expect(provider.error, isNull);
      expect(installs, 1);
    },
  );

  test(
    'denied installation permission is retryable without another APK download',
    () async {
      var downloads = 0;
      final provider = providerFor(
        MockClient((req) async {
          if (req.url.path.endsWith('.apk')) {
            downloads++;
            return http.Response.bytes(apkBytes, 200);
          }
          return http.Response(jsonEncode(release()), 200);
        }),
      );
      addTearDown(provider.dispose);
      allowInstall = false;
      await provider.checkForUpdates(install: true);
      expect(provider.error, contains('install_permission_required'));
      expect(installs, 0);
      allowInstall = true;
      await provider.downloadAndInstall();
      expect(provider.error, isNull);
      expect(installs, 1);
      expect(downloads, 1);
    },
  );

  test(
    'concurrent checks share one request and an unavailable feed can be retried',
    () async {
      final gate = Completer<void>();
      var requests = 0;
      var success = false;
      final provider = providerFor(
        MockClient((_) async {
          requests++;
          await gate.future;
          return http.Response(
            success ? jsonEncode(release()) : 'unavailable',
            success ? 200 : 503,
          );
        }),
      );
      addTearDown(provider.dispose);
      final first = provider.checkForUpdates();
      await provider.checkForUpdates();
      gate.complete();
      await first;
      expect(requests, 1);
      expect(provider.error, isNotNull);
      success = true;
      await provider.checkForUpdates();
      expect(provider.error, isNull);
      expect(provider.available?.build, 89);
    },
  );

  testWidgets(
    'manual update card checks, displays the new build and installs in the app',
    (tester) async {
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final provider = providerFor(
        MockClient(
          (req) async => req.url.path.endsWith('.apk')
              ? http.Response.bytes(apkBytes, 200)
              : http.Response(jsonEncode(release()), 200),
        ),
      );
      addTearDown(provider.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: provider,
          child: MaterialApp(
            locale: const Locale('en'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            home: const Scaffold(body: AppUpdateCard()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('Check for updates'));
        await waitForUpdate(provider);
      });
      await tester.pumpAndSettle();
      expect(find.text('Check for updates'), findsOneWidget);
      expect(find.text('New version: 1.3.1 (89)'), findsOneWidget);
      expect(find.textContaining('Linux environment'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.text('Install update'));
        await waitForUpdate(provider);
      });
      await tester.pumpAndSettle();
      expect(installs, 1);
      debugDefaultTargetPlatformOverride = null;
    },
  );
}
