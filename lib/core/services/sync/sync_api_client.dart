import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:dio/dio.dart' show CancelToken;
import '../network/dio_http_client.dart';

final class SyncApiException implements Exception {
  const SyncApiException(this.code, this.status);
  final String code;
  final int status;
  @override
  String toString() => 'SyncApiException($code, $status)';
}

final class SyncApiClient {
  SyncApiClient(
    String server, {
    required this.deviceId,
    this.token,
    bool allowLocalHttp = false,
    http.Client? client,
    this.onClose,
  }) : base = Uri.parse(server) {
    if (base.userInfo.isNotEmpty ||
        base.host.isEmpty ||
        base.query.isNotEmpty ||
        base.fragment.isNotEmpty ||
        (base.scheme != 'https' &&
            !(allowLocalHttp &&
                base.scheme == 'http' &&
                _isPrivateHost(base.host)))) {
      throw const FormatException('sync_requires_https');
    }
    _client =
        client ??
        DioHttpClient(
          timeout: const Duration(seconds: 30),
          logRequests: false,
          cancelToken: _cancelToken,
        );
  }
  final Uri base;
  final String deviceId;
  final String? token;
  final void Function()? onClose;
  late final http.Client _client;
  final CancelToken _cancelToken = CancelToken();
  bool _closed = false;

  Future<List<int>> asset(String id, {List<int>? bytes}) async {
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(id) ||
        (bytes?.length ?? 0) > 32 * 1024 * 1024) {
      throw const FormatException('invalid_asset');
    }
    final request =
        http.Request(
            bytes == null ? 'GET' : 'PUT',
            base.replace(
              path:
                  '${base.path.replaceFirst(RegExp(r'/$'), '')}/v1/assets/$id',
            ),
          )
          ..followRedirects = false
          ..headers.addAll({
            'X-Device-Id': deviceId,
            if (token != null) 'Authorization': 'Bearer $token',
          });
    if (bytes != null) request.bodyBytes = bytes;
    final response = await _client.send(request);
    if (response.statusCode != 200) {
      await response.stream.drain<void>();
      throw SyncApiException('asset_transfer_failed', response.statusCode);
    }
    final result = <int>[];
    await for (final chunk in response.stream) {
      if (result.length + chunk.length > 32 * 1024 * 1024) {
        throw const FormatException('asset_too_large');
      }
      result.addAll(chunk);
    }
    return result;
  }

  Stream<int> changes() async* {
    try {
      final request =
          http.Request(
              'GET',
              base.replace(
                path: '${base.path.replaceFirst(RegExp(r'/$'), '')}/v1/events',
              ),
            )
            ..followRedirects = false
            ..headers.addAll({
              'Accept': 'text/event-stream',
              'X-Device-Id': deviceId,
              if (token != null) 'Authorization': 'Bearer $token',
            });
      final response = await _client.send(request);
      if (response.statusCode != 200) {
        throw SyncApiException(
          'sync_event_connection_failed',
          response.statusCode,
        );
      }
      if (!(response.headers['content-type'] ?? '').startsWith(
        'text/event-stream',
      )) {
        throw const FormatException('invalid_sync_event_stream');
      }
      var pending = '';
      await for (final chunk in response.stream.transform(utf8.decoder)) {
        pending += chunk;
        var end = pending.indexOf('\n');
        while (end >= 0) {
          final line = pending.substring(0, end).trimRight();
          pending = pending.substring(end + 1);
          if (line.length > 256) {
            throw const FormatException('invalid_sync_event');
          }
          if (line.startsWith('data:')) {
            final cursor = int.tryParse(line.substring(5).trim());
            if (cursor == null || cursor < 0) {
              throw const FormatException('invalid_sync_event');
            }
            yield cursor;
          }
          end = pending.indexOf('\n');
        }
        if (pending.length > 256) {
          throw const FormatException('invalid_sync_event');
        }
      }
    } catch (_) {
      if (!_closed) rethrow;
    }
  }

  static bool _isPrivateHost(String host) =>
      host == 'localhost' ||
      host == '127.0.0.1' ||
      host == '::1' ||
      RegExp(r'^10\.\d+\.\d+\.\d+$').hasMatch(host) ||
      RegExp(r'^192\.168\.\d+\.\d+$').hasMatch(host) ||
      RegExp(r'^172\.(1[6-9]|2\d|3[01])\.\d+\.\d+$').hasMatch(host);

  Future<Map<String, dynamic>> request(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Map<String, String>? query,
  }) async {
    final uri = base.replace(
      path: '${base.path.replaceFirst(RegExp(r'/$'), '')}$path',
      queryParameters: query,
    );
    final req = http.Request(method, uri)
      ..followRedirects = false
      ..headers.addAll({
        'Content-Type': 'application/json',
        'X-Device-Id': deviceId,
        if (token != null) 'Authorization': 'Bearer $token',
      });
    if (body != null) req.body = jsonEncode(body);
    final streamed = await _client.send(req);
    final bytes = <int>[];
    await for (final chunk in streamed.stream) {
      if (bytes.length + chunk.length > 32 * 1024 * 1024) {
        throw const FormatException('sync_response_too_large');
      }
      bytes.addAll(chunk);
    }
    if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
      var code = 'server_unavailable';
      try {
        code =
            (jsonDecode(utf8.decode(bytes)) as Map)['error']['code'] as String;
      } catch (_) {}
      throw SyncApiException(code, streamed.statusCode);
    }
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map) throw const FormatException('invalid_sync_response');
    return Map<String, dynamic>.from(decoded);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    // Sync clients own their requests, including an indefinite foreground event stream.
    _cancelToken.cancel();
    _client.close();
    onClose?.call();
  }
}
