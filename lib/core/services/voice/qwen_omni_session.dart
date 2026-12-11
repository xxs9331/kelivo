import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../tts/network_tts.dart' show QwenAudioWebSocketConnector;
import 'omni_call_profile.dart';

/// A duplex Omni call. Events stay in wire order; audio deltas contain PCM bytes.
class QwenOmniSession {
  QwenOmniSession._(this._socket);

  final WebSocket _socket;
  final _events = StreamController<Map<String, dynamic>>();
  final _ready = Completer<void>();
  String? _activeResponse;
  String? _cancelledResponse;
  int? _partialSample;
  bool _closed = false;
  Future<void>? _closing;

  Stream<Map<String, dynamic>> get events => _events.stream;

  static Future<QwenOmniSession> connect({
    required Uri endpoint,
    required String apiKey,
    required String instructions,
    List<Map<String, dynamic>> tools = const [],
    String? voice,
    QwenAudioWebSocketConnector? connector,
  }) async {
    if (endpoint.scheme != 'wss' ||
        endpoint.host.isEmpty ||
        endpoint.userInfo.isNotEmpty ||
        endpoint.hasFragment ||
        apiKey.isEmpty ||
        apiKey.contains(RegExp(r'\s'))) {
      throw const FormatException('Invalid Qwen Omni endpoint or API key');
    }
    const timeout = Duration(seconds: 15);
    var expired = false;
    final connecting =
        (connector ?? WebSocket.connect)(
          endpoint.toString(),
          headers: {'Authorization': 'Bearer $apiKey'},
        ).then((socket) {
          if (expired) unawaited(socket.close());
          return socket;
        });
    final socket = await connecting.timeout(
      timeout,
      onTimeout: () {
        expired = true;
        throw TimeoutException('Qwen Omni connection timed out');
      },
    );
    final session = QwenOmniSession._(socket);
    socket.listen(
      session._receive,
      onError: session._fail,
      onDone: () {
        if (!session._closed) {
          session._fail(StateError('Qwen Omni connection closed'));
        }
      },
    );
    final tokenPlan =
        endpoint.queryParameters['model'] == OmniCallProfile.tokenPlanModel;
    try {
      session._send('session.update', {
        'session': {
          'modalities': ['text', 'audio'],
          'instructions': instructions,
          if (tokenPlan) ...{
            'turn_detection': {'type': 'smart_turn_v2'},
            'voice': voice ?? 'longanqian',
            'input_audio_format': 'pcm',
            'output_audio_format': 'pcm',
          } else ...{
            'turn_detection': {'type': 'semantic_vad'},
            'input_audio_transcription': {'model': 'qwen3-asr-flash-realtime'},
            'audio': {
              'input': {
                'format': {
                  'type': 'pcm',
                  'sample_rate': 16000,
                  'sample_format': 's16le',
                  'channels': 1,
                  'packing': 'interleaved',
                  'channel_layout': 'mono',
                },
              },
              'output': {
                'voice': voice ?? 'Tina',
                'format': {'type': 'pcm', 'sample_rate': 24000},
              },
            },
          },
          if (tools.isNotEmpty) 'tools': tools,
        },
      });
      await session._ready.future.timeout(timeout);
      return session;
    } catch (_) {
      await session.close();
      rethrow;
    }
  }

  void appendAudio(Uint8List pcm16) {
    if (pcm16.isEmpty) return;
    if (pcm16.length.isOdd) throw const FormatException('Invalid PCM16 input');
    _send('input_audio_buffer.append', {'audio': base64Encode(pcm16)});
  }

  void cancelResponse() {
    if (_activeResponse == null || _activeResponse == _cancelledResponse) {
      return;
    }
    _cancelledResponse = _activeResponse;
    _partialSample = null;
    _send('response.cancel');
  }

  void submitToolResult(String callId, String output) {
    if (callId.isEmpty) throw ArgumentError.value(callId, 'callId');
    _send('conversation.item.create', {
      'item': {
        'type': 'function_call_output',
        'call_id': callId,
        'output': output,
      },
    });
  }

  void requestResponse() => _send('response.create');

  void _send(String type, [Map<String, dynamic> fields = const {}]) {
    if (_closed) throw StateError('Qwen Omni session is closed');
    _socket.add(jsonEncode({'type': type, ...fields}));
  }

  void _receive(dynamic message) {
    if (_closed) return;
    try {
      final event = jsonDecode(message as String) as Map<String, dynamic>;
      final type = event['type'] as String;
      switch (type) {
        case 'session.updated':
          final session = event['session'];
          final output = session?['audio']?['output']?['format'];
          final flatOutput = session?['output_audio_format'];
          if ((flatOutput != null && flatOutput != 'pcm') ||
              (output != null &&
                  (output['type'] != 'pcm' ||
                      output['sample_rate'] != 24000))) {
            throw const FormatException(
              'Unsupported Qwen Omni playback format',
            );
          }
          if (!_ready.isCompleted) _ready.complete();
          return;
        case 'response.created':
          _activeResponse = event['response']['id'] as String;
          _partialSample = null;
        case 'response.audio.done':
          if (event['response_id'] == _activeResponse &&
              _partialSample != null) {
            throw const FormatException('Incomplete Qwen Omni PCM sample');
          }
        case 'response.done':
          if (event['response']['id'] == _activeResponse) {
            _activeResponse = null;
            _partialSample = null;
          }
        case 'response.audio.delta':
          if (event['response_id'] != _activeResponse ||
              _cancelledResponse == event['response_id']) {
            return;
          }
          final delta = event['delta'] as String;
          if (delta.length > 1398104) {
            throw const FormatException('Qwen Omni audio frame is too large');
          }
          final audio = base64Decode(delta);
          if (audio.length > 1024 * 1024) {
            throw const FormatException('Qwen Omni audio frame is too large');
          }
          // Android AudioTrack accepts complete little-endian 16-bit samples.
          final pcm = _partialSample == null
              ? audio
              : (BytesBuilder()
                      ..addByte(_partialSample!)
                      ..add(audio))
                    .takeBytes();
          final evenLength = pcm.length - pcm.length % 2;
          _partialSample = pcm.length.isOdd ? pcm.last : null;
          if (evenLength == 0) return;
          event['delta'] = Uint8List.sublistView(pcm, 0, evenLength);
        case 'error':
          throw StateError(
            'Qwen Omni: ${event['error']?['code'] ?? 'session_error'}',
          );
      }
      if (_ready.isCompleted) _events.add(event);
    } catch (error) {
      _fail(error);
    }
  }

  void _fail(Object error) {
    if (_closed) return;
    if (!_ready.isCompleted) {
      _ready.completeError(error);
    } else {
      _events.addError(error);
    }
    unawaited(close());
  }

  Future<void> close() {
    _closed = true;
    unawaited(_events.close());
    return _closing ??= _socket.close().then<void>((_) {});
  }
}
