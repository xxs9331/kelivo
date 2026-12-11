import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:Kelivo/core/services/sync/sync_api_client.dart';

void main() {
  test(
    'event stream authenticates, parses chunked cursors and ignores heartbeat',
    () async {
      final api = SyncApiClient(
        'https://sync.example.com',
        deviceId: 'a',
        token: 'test',
        client: MockClient.streaming((request, body) async {
          expect(request.url.path, '/v1/events');
          expect(request.followRedirects, isFalse);
          expect(request.headers['Authorization'], 'Bearer test');
          return http.StreamedResponse(
            Stream.fromIterable(
              [
                'event: changes\nda',
                'ta: 4\n\n: keepalive\n\ndata: 5\n\n',
              ].map(utf8.encode),
            ),
            200,
            headers: {'content-type': 'text/event-stream'},
          );
        }),
      );
      addTearDown(api.close);
      expect(await api.changes().toList(), [4, 5]);
    },
  );

  test('event stream refuses invalid and oversized cursor lines', () async {
    for (final value in ['-1', 'not-a-cursor', '9' * 300]) {
      final api = SyncApiClient(
        'https://sync.example.com',
        deviceId: 'a',
        client: MockClient(
          (_) async => http.Response(
            'data: $value\n\n',
            200,
            headers: {'content-type': 'text/event-stream'},
          ),
        ),
      );
      addTearDown(api.close);
      await expectLater(api.changes().toList(), throwsFormatException);
    }
  });
  test(
    'HTTPS required; local HTTP needs explicit opt-in; URL has no credentials',
    () {
      for (final url in [
        'http://sync.example.com',
        'https://user:secret@sync.example.com',
        'https://sync.example.com?token=secret',
        'https://sync.example.com#token',
        'http://127.0.0.1:8787',
      ]) {
        expect(() => SyncApiClient(url, deviceId: 'a'), throwsFormatException);
      }
      expect(
        () => SyncApiClient(
          'http://sync.example.com',
          deviceId: 'a',
          allowLocalHttp: true,
        ),
        throwsFormatException,
      );
      final local = SyncApiClient(
        'http://192.168.1.10:8787',
        deviceId: 'a',
        allowLocalHttp: true,
      );
      local.close();
    },
  );

  test(
    'authenticated requests never follow redirects or expose token in errors',
    () async {
      final api = SyncApiClient(
        'https://sync.example.com/base/',
        deviceId: 'a',
        token: 'secret',
        client: MockClient((request) async {
          expect(request.url.path, '/base/v1/state');
          expect(request.followRedirects, isFalse);
          expect(request.headers['Authorization'], 'Bearer secret');
          expect(request.headers['X-Device-Id'], 'a');
          return http.Response(
            'redirect',
            307,
            headers: {'Location': 'https://elsewhere.example.com'},
          );
        }),
      );
      addTearDown(api.close);
      await expectLater(
        api.request('GET', '/v1/state'),
        throwsA(
          isA<SyncApiException>()
              .having((e) => e.status, 'status', 307)
              .having(
                (e) => e.toString(),
                'safe error',
                isNot(contains('secret')),
              ),
        ),
      );
    },
  );
}
