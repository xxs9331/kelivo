import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:uuid/uuid.dart';

import 'network_tts.dart';

/// One assistant reply owns one synthesis context, including all paragraphs.
class QwenRealtimeTtsSession {
  QwenRealtimeTtsSession._(this._socket);

  final WebSocket _socket;
  final _audio = StreamController<Uint8List>();
  final _ready = Completer<void>();
  final _done = Completer<void>();
  StreamSubscription<dynamic>? _subscription;
  bool _closed = false;
  bool _finishing = false;
  int? _oddByte;
  int _receivedBytes = 0;

  Stream<Uint8List> get audio => _audio.stream;
  static const sampleRate = 24000;

  static String modelFor(QwenTtsOptions options) {
    if (options.model.contains('-realtime')) return options.model;
    if (options.model.startsWith('qwen3-tts-flash')) {
      return 'qwen3-tts-flash-realtime';
    }
    throw StateError(
      'The selected Qwen model has no configured realtime counterpart',
    );
  }

  static Future<QwenRealtimeTtsSession> connect(
    QwenTtsOptions options, {
    QwenAudioWebSocketConnector? connector,
  }) async {
    final base = Uri.parse(options.baseUrl);
    if (base.scheme != 'https' ||
        base.host.isEmpty ||
        base.userInfo.isNotEmpty ||
        options.apiKey.isEmpty) {
      throw StateError(
        'Qwen realtime requires a configured HTTPS endpoint and API key',
      );
    }
    final uri = base.replace(
      scheme: 'wss',
      path: '/api-ws/v1/realtime',
      queryParameters: {'model': modelFor(options)},
      fragment: '',
    );
    var timedOut = false;
    final connecting =
        (connector ?? WebSocket.connect)(
          uri.toString(),
          headers: {'Authorization': 'Bearer ${options.apiKey}'},
        ).then((socket) {
          if (timedOut) unawaited(socket.close());
          return socket;
        });
    final socket = await connecting.timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        timedOut = true;
        throw TimeoutException('Qwen realtime connection timed out');
      },
    );
    final session = QwenRealtimeTtsSession._(socket);
    // Failures can precede finish(), which still receives the original error.
    unawaited(session._done.future.catchError((Object _) {}));
    session._subscription = socket.listen(
      session._handle,
      onError: (Object error) => session._fail(error),
      onDone: () {
        if (!session._closed && !session._done.isCompleted) {
          session._fail(
            StateError('Qwen realtime disconnected before completion'),
          );
        }
      },
    );
    try {
      session._send('session.update', {
        'session': {
          'voice': options.voice,
          'mode': 'server_commit',
          'language_type': options.languageType,
          'response_format': 'pcm',
          'sample_rate': sampleRate,
        },
      });
      await session._ready.future.timeout(const Duration(seconds: 15));
      return session;
    } catch (_) {
      await session.cancel();
      rethrow;
    }
  }

  void append(String text) {
    if (_closed || _finishing) {
      throw StateError('Qwen realtime input is closed');
    }
    if (text.isEmpty) return;
    // Keep individual appends below the documented per-input character limit.
    for (var offset = 0; offset < text.length;) {
      var end = (offset + 600).clamp(0, text.length);
      if (end < text.length &&
          text.codeUnitAt(end - 1) >= 0xd800 &&
          text.codeUnitAt(end - 1) <= 0xdbff) {
        end--;
      }
      _send('input_text_buffer.append', {'text': text.substring(offset, end)});
      offset = end;
    }
  }

  Future<void> finish() async {
    if (_closed) return _done.future;
    if (!_finishing) {
      _finishing = true;
      _send('session.finish');
    }
    await _done.future.timeout(const Duration(seconds: 60));
  }

  void _send(String type, [Map<String, dynamic> fields = const {}]) {
    _socket.add(
      jsonEncode({'event_id': const Uuid().v4(), 'type': type, ...fields}),
    );
  }

  void _handle(dynamic message) {
    if (_closed) return;
    try {
      if (message is! String) {
        throw const FormatException('Unexpected Qwen realtime binary event');
      }
      final event = jsonDecode(message) as Map<String, dynamic>;
      switch (event['type']) {
        case 'session.updated':
          final settings = event['session'] as Map?;
          if (settings?['response_format'] != 'pcm' ||
              settings?['sample_rate'] != sampleRate) {
            throw const FormatException(
              'Qwen realtime returned an incompatible audio format',
            );
          }
          if (!_ready.isCompleted) _ready.complete();
        case 'response.audio.delta':
          final delta = event['delta'] as String;
          if (delta.length > 1400000) {
            throw const FormatException('Realtime audio frame is too large');
          }
          final bytes = base64Decode(delta);
          _receivedBytes += bytes.length;
          // Bound paused playback and the WAV replay cache to about 23 minutes.
          if (_receivedBytes > 64 * 1024 * 1024) {
            throw const FormatException('Realtime reply audio is too large');
          }
          if (bytes.length >= 4 &&
              ascii.decode(bytes.sublist(0, 4), allowInvalid: true) == 'RIFF') {
            throw const FormatException(
              'WAV headers cannot be played as realtime PCM',
            );
          }
          final joined = _oddByte == null
              ? bytes
              : (BytesBuilder()
                      ..addByte(_oddByte!)
                      ..add(bytes))
                    .takeBytes();
          final count = joined.length - joined.length % 2;
          _oddByte = count == joined.length ? null : joined.last;
          if (count > 0) _audio.add(Uint8List.sublistView(joined, 0, count));
        case 'response.done':
          final response = event['response'] as Map?;
          if (response?['status'] == 'failed' ||
              response?['status'] == 'incomplete') {
            throw StateError('Qwen realtime synthesis did not complete');
          }
        case 'session.finished':
          if (!_finishing || _oddByte != null) {
            throw const FormatException(
              'Qwen realtime finished with incomplete input/audio',
            );
          }
          if (!_done.isCompleted) _done.complete();
          _closed = true;
          unawaited(_audio.close());
          unawaited(_socket.close());
        case 'error':
          final error = event['error'] as Map?;
          throw StateError(
            'Qwen realtime: ${error?['code'] ?? 'synthesis_error'}',
          );
      }
    } catch (error) {
      _fail(error);
    }
  }

  void _fail(Object error) {
    if (_closed) return;
    _closed = true;
    if (!_ready.isCompleted) _ready.completeError(error);
    if (!_done.isCompleted) _done.completeError(error);
    _audio.addError(error);
    unawaited(_audio.close());
    unawaited(_socket.close());
  }

  Future<void> cancel() async {
    _closed = true;
    if (!_ready.isCompleted) _ready.complete();
    if (!_done.isCompleted) _done.complete();
    await _subscription?.cancel();
    unawaited(_audio.close());
    await _socket.close();
  }
}
