import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';

class UpdateInfo {
  final String app;
  final String version;
  final int? build;
  final DateTime? releasedAt;
  final String? notes;
  final bool mandatory;
  final Map<String, String> downloads;
  final String? sha256Digest;
  final int? sizeBytes;

  const UpdateInfo({
    required this.app,
    required this.version,
    this.build,
    this.releasedAt,
    this.notes,
    this.mandatory = false,
    this.downloads = const {},
    this.sha256Digest,
    this.sizeBytes,
  });

  String? bestDownloadUrl() {
    if (Platform.isIOS) {
      return downloads['ios'] ??
          downloads['iosAppStore'] ??
          downloads['universal'];
    }
    if (Platform.isAndroid) {
      return downloads['android'] ?? downloads['universal'];
    }
    if (Platform.isMacOS) {
      return downloads['macos'] ??
          downloads['mac'] ??
          downloads['darwin'] ??
          downloads['universal'];
    }
    if (Platform.isWindows) {
      return downloads['windows'] ?? downloads['win'] ?? downloads['universal'];
    }
    if (Platform.isLinux) {
      return downloads['linux'] ?? downloads['universal'];
    }
    return downloads['universal'] ?? downloads['android'] ?? downloads['ios'];
  }

  factory UpdateInfo.fromJson(Map<String, dynamic> json) {
    final latest = (json['latest'] as Map?) ?? const {};
    final downloads =
        (latest['downloads'] as Map?)?.map(
          (k, v) => MapEntry(k.toString(), v.toString()),
        ) ??
        const {};
    DateTime? released;
    final releasedRaw = latest['releasedAt']?.toString();
    if (releasedRaw != null && releasedRaw.isNotEmpty) {
      try {
        released = DateTime.parse(releasedRaw);
      } catch (_) {}
    }
    return UpdateInfo(
      app: (json['app'] ?? '').toString(),
      version: (latest['version'] ?? '').toString(),
      build: int.tryParse((latest['build'] ?? '').toString()),
      releasedAt: released,
      notes: (latest['notes'] ?? '').toString(),
      mandatory: (latest['mandatory'] as bool?) ?? false,
      downloads: downloads,
      sha256Digest: latest['sha256']?.toString(),
      sizeBytes: int.tryParse((latest['sizeBytes'] ?? '').toString()),
    );
  }
}

class UpdateProvider extends ChangeNotifier {
  UpdateProvider({
    http.Client? client,
    Future<OpenResult> Function(String)? openInstaller,
  }) : _client = client ?? http.Client(),
       _openInstaller = openInstaller ?? _openApk;

  static const customPackage = 'com.psyche.kelivo.sync';
  static const customFeed = 'https://sync.swlyes.top/updates/update.json';
  final http.Client _client;
  final Future<OpenResult> Function(String) _openInstaller;

  static Future<OpenResult> _openApk(String path) =>
      OpenFilex.open(path, type: 'application/vnd.android.package-archive');
  bool _customAndroid = false;
  bool get isCustomAndroid => _customAndroid;
  bool _downloading = false;
  bool get downloading => _downloading;
  double? _downloadProgress;
  double? get downloadProgress => _downloadProgress;
  bool _disposed = false;
  bool _hasChecked = false;
  bool get hasChecked => _hasChecked;

  UpdateInfo? _available;
  UpdateInfo? get available => _available;
  bool _checking = false;
  bool get checking => _checking;
  String? _error;
  String? get error => _error;

  Future<void> checkForUpdates({bool install = false}) async {
    if (_checking || _downloading) return;
    _checking = true;
    _error = null;
    notifyListeners();
    try {
      final pkg = await PackageInfo.fromPlatform();
      _customAndroid =
          !kIsWeb &&
          defaultTargetPlatform == TargetPlatform.android &&
          pkg.packageName == customPackage;
      final ts = DateTime.now().millisecondsSinceEpoch;
      final url = Uri.parse(
        '${_customAndroid ? customFeed : 'https://kelivo.psycheas.top/update.json'}?kelivo=$ts',
      );
      final resp = await _client.get(url).timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        throw Exception('HTTP ${resp.statusCode}');
      }
      final data =
          jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
      final info = UpdateInfo.fromJson(data);

      final currentVer = pkg.version; // e.g., 1.0.0

      if (_customAndroid) _validateCustomRelease(info);
      final hasNew = _customAndroid
          ? info.build! > int.parse(pkg.buildNumber)
          : _isRemoteNewer(
              remoteVersion: info.version,
              currentVersion: currentVer,
            );
      _available = hasNew ? info : null;
    } catch (e) {
      _available = null;
      _error = e.toString();
    } finally {
      _hasChecked = true;
      _checking = false;
      notifyListeners();
    }
    if (install && _customAndroid && _available != null && !_disposed) {
      await downloadAndInstall();
    }
  }

  void _validateCustomRelease(UpdateInfo info) {
    final url = Uri.tryParse(info.downloads['android'] ?? '');
    if (info.app != customPackage ||
        !RegExp(r'^\d+\.\d+\.\d+$').hasMatch(info.version) ||
        info.build == null ||
        info.build! <= 0 ||
        info.sizeBytes == null ||
        info.sizeBytes! <= 0 ||
        info.sizeBytes! > 256 * 1024 * 1024 ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(info.sha256Digest ?? '') ||
        url == null ||
        url.scheme != 'https' ||
        !{'sync.swlyes.top', 'download.swlyes.top'}.contains(url.host) ||
        url.port != 443 ||
        url.userInfo.isNotEmpty ||
        !url.path.startsWith('/updates/') ||
        !url.path.endsWith('.apk')) {
      throw const FormatException('Invalid custom update release');
    }
  }

  Future<void> downloadAndInstall() async {
    final info = _available;
    if (!_customAndroid || info == null || _downloading || _disposed) return;
    _downloading = true;
    _downloadProgress = 0;
    _error = null;
    notifyListeners();
    File? partial;
    try {
      _validateCustomRelease(info);
      final directory = Directory(
        '${(await getTemporaryDirectory()).path}/updates',
      );
      await directory.create(recursive: true);
      final apk = File('${directory.path}/kelivo-${info.build}.apk');
      if (!await _matchesRelease(apk, info)) {
        partial = File('${apk.path}.part');
        final req = http.Request('GET', Uri.parse(info.downloads['android']!))
          ..followRedirects = false;
        final response = await _client
            .send(req)
            .timeout(const Duration(seconds: 30));
        if (response.statusCode != 200) {
          throw HttpException('HTTP ${response.statusCode}');
        }
        final sink = partial.openWrite();
        var received = 0;
        var lastProgress = DateTime.now();
        try {
          await sink.addStream(
            response.stream.timeout(const Duration(seconds: 30)).map((bytes) {
              received += bytes.length;
              if (received > info.sizeBytes!) {
                throw const FormatException('APK exceeds release size');
              }
              final now = DateTime.now();
              if (now.difference(lastProgress).inMilliseconds >= 200) {
                _downloadProgress = received / info.sizeBytes!;
                notifyListeners();
                lastProgress = now;
              }
              return bytes;
            }),
          );
        } finally {
          await sink.flush();
          await sink.close();
        }
        if (!await _matchesRelease(partial, info)) {
          throw const FormatException('APK integrity check failed');
        }
        await partial.rename(apk.path);
      }
      _downloadProgress = 1;
      notifyListeners();
      if (_disposed) return;
      await const MethodChannel('app.device_storage').invokeMethod<void>(
        'validateUpdateApk',
        {'path': apk.path, 'build': info.build},
      );
      if (!await Permission.requestInstallPackages.request().isGranted) {
        throw StateError('install_permission_required');
      }
      final opened = await _openInstaller(apk.path);
      if (opened.type != ResultType.done) throw StateError(opened.message);
    } catch (e) {
      _error = e.toString();
    } finally {
      try {
        if (partial != null && await partial.exists()) await partial.delete();
      } finally {
        _downloading = false;
        notifyListeners();
      }
    }
  }

  Future<bool> _matchesRelease(File apk, UpdateInfo info) async =>
      await apk.exists() &&
      await apk.length() == info.sizeBytes &&
      (await sha256.bind(apk.openRead()).first).toString() == info.sha256Digest;

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _client.close();
    super.dispose();
  }

  bool _isRemoteNewer({
    required String remoteVersion,
    required String currentVersion,
  }) {
    // Compare semantic versions only (ignore internal build numbers)
    List<int> parseVer(String v) {
      final parts = v.split('.');
      final nums = <int>[];
      for (int i = 0; i < 3; i++) {
        nums.add(i < parts.length ? int.tryParse(parts[i]) ?? 0 : 0);
      }
      return nums;
    }

    final a = parseVer(remoteVersion);
    final b = parseVer(currentVersion);
    if (a[0] != b[0]) return a[0] > b[0];
    if (a[1] != b[1]) return a[1] > b[1];
    if (a[2] != b[2]) return a[2] > b[2];
    return false;
  }
}
