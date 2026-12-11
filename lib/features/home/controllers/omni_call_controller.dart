import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../../core/services/asr/asr_audio_capture.dart';
import '../../../core/services/screen_wakelock.dart';
import '../../../core/services/tts/realtime_pcm_player.dart';
import '../../../core/services/voice/qwen_omni_session.dart';

enum OmniCallPhase { idle, connecting, listening, thinking, speaking, ended }

/// One duplex call. The server owns turn detection; Android owns the audio route.
class OmniCallController extends ChangeNotifier {
  OmniCallController({
    required this.connect,
    required this.saveTranscript,
    this.onToolCall,
    this.onEnded,
    AsrAudioCapture? capture,
    RealtimePcmPlayer? player,
  }) : _capture = capture ?? RecordAsrAudioCapture(voiceProcessing: true),
       _player = player ?? RealtimePcmPlayer();

  final Future<QwenOmniSession> Function() connect;
  final Future<void> Function(String role, String text) saveTranscript;
  final Future<Map<String, dynamic>> Function(
    String name,
    Map<String, dynamic> arguments,
    String callId,
  )?
  onToolCall;
  final VoidCallback? onEnded;
  final AsrAudioCapture _capture;
  final RealtimePcmPlayer _player;
  OmniCallPhase phase = OmniCallPhase.idle;
  String userTranscript = '';
  String assistantTranscript = '';
  String? error;
  bool get active =>
      phase != OmniCallPhase.idle &&
      phase != OmniCallPhase.ended &&
      _stopping == null;
  bool get _canDeliverResult =>
      phase == OmniCallPhase.listening &&
      active &&
      !_userSpeaking &&
      !_waiting &&
      _reply == null &&
      _socket != null;

  QwenOmniSession? _socket;
  StreamSubscription<Map<String, dynamic>>? _events;
  StreamSubscription<Uint8List>? _mic;
  _Reply? _reply;
  int _trackId = 0;
  String? _currentUserItem;
  bool _userSpeaking = false;
  bool _waiting = false;
  bool _ownsRoute = false;
  bool _disposed = false;
  Future<void>? _stopping;
  VoidCallback? _previousInterrupt;
  VoidCallback? _previousCallInterrupt;
  final _results = <String, String>{};
  final _called = <String>{};
  final _pending = <String, _Transcript>{};
  final _saved = <String>{};
  Future<void> _writes = Future.value();

  void _update() {
    if (!_disposed) notifyListeners();
  }

  Future<void> start() async {
    if (phase != OmniCallPhase.idle || _disposed) return;
    phase = OmniCallPhase.connecting;
    _update();
    try {
      if (!_player.supported) {
        throw UnsupportedError(
          'Realtime call audio is unavailable on this platform',
        );
      }
      final permitted = await _capture.hasPermission();
      if (!active) return;
      if (!permitted) throw StateError('Microphone permission is required');
      _previousInterrupt = _player.onInterrupted;
      _previousCallInterrupt = _player.onCallInterrupted;
      _player.onInterrupted = _player.onCallInterrupted = () =>
          unawaited(stop());
      _ownsRoute = true;
      ScreenWakelock.setVoiceConversation(true);
      await _player.setVoiceConversation(true);
      if (!active) return;
      await _player.startVoiceConversationBackground();
      if (!active) return;
      final socket = await connect();
      if (!active) {
        await socket.close();
        return;
      }
      _socket = socket;
      _events = socket.events.listen(
        (event) {
          if (!active) return;
          try {
            _event(event);
          } catch (e) {
            _fail(e);
          }
        },
        onError: _fail,
        onDone: () => _fail(StateError('Realtime session disconnected')),
      );
      final stream = await _capture.start(sampleRate: 16000);
      if (!active) return;
      phase = OmniCallPhase.listening;
      _mic = stream.listen(
        (bytes) {
          if (!active) return;
          try {
            socket.appendAudio(bytes);
          } catch (e) {
            _fail(e);
          }
        },
        onError: _fail,
        onDone: () => _fail(StateError('Microphone disconnected')),
      );
      _update();
      _deliver();
    } catch (e) {
      if (active) {
        error = e.toString();
        await stop();
      }
    }
  }

  void _event(Map<String, dynamic> event) {
    final type = event['type'];
    final itemId = event['item_id'] as String?;
    if (type == 'input_audio_buffer.speech_started') {
      _currentUserItem = itemId;
      _userSpeaking = true;
      _waiting = false;
      _interrupt();
      if (itemId != null) _reserve(itemId, 'user');
      userTranscript = '';
      phase = OmniCallPhase.listening;
    } else if (type == 'input_audio_buffer.speech_stopped' ||
        type == 'input_audio_buffer.committed') {
      if (itemId != null && _saved.contains(itemId)) return;
      if (event['reason'] == 'turn_invalid') {
        final invalidId = itemId ?? _currentUserItem;
        if (invalidId != null) {
          _pending.remove(invalidId);
          _saved.add(invalidId);
          _flush();
        }
        if (itemId == null || _currentUserItem == itemId) {
          _userSpeaking = false;
          userTranscript = '';
          if (_reply == null) {
            _waiting = false;
            phase = OmniCallPhase.listening;
            _deliver();
          }
        }
        _update();
        return;
      }
      if (itemId != null) _reserve(itemId, 'user');
      _userSpeaking = false;
      _waiting = true;
      phase = OmniCallPhase.thinking;
    } else if (type == 'conversation.item.input_audio_transcription.text' ||
        type == 'conversation.item.input_audio_transcription.delta') {
      if (itemId != null &&
          (_saved.contains(itemId) ||
              (_currentUserItem != null && itemId != _currentUserItem))) {
        return;
      }
      userTranscript =
          '${event['text'] ?? event['delta'] ?? ''}${event['stash'] ?? ''}';
    } else if (type ==
            'conversation.item.input_audio_transcription.completed' ||
        type == 'conversation.item.input_audio_transcription.failed') {
      if (itemId == null) return;
      if (_saved.contains(itemId)) return;
      final text = (event['transcript'] as String? ?? '').trim();
      _reserve(itemId, 'user');
      _complete(itemId, text);
      if (text.isNotEmpty &&
          (_currentUserItem == null || itemId == _currentUserItem)) {
        userTranscript = text;
      }
    } else if (type == 'response.created') {
      // A requested tool follow-up may cross a server speech-start notification.
      if (_userSpeaking) {
        _socket!.cancelResponse();
        return;
      }
      final id = event['response']['id'] as String;
      if (_reply?.id == id) return;
      _interrupt(cancelServer: false);
      _reply = _Reply(id, ++_trackId);
      _reserve(id, 'assistant');
      assistantTranscript = '';
      _waiting = false;
      phase = OmniCallPhase.thinking;
    } else {
      final reply = _reply;
      final id = event['response_id'] ?? (event['response'] as Map?)?['id'];
      if (reply == null || id != reply.id) return;
      switch (type) {
        case 'response.audio.delta':
          final bytes = event['delta'] as Uint8List;
          if (bytes.isEmpty || reply.done) return;
          _queueAudio(reply, bytes);
          if (phase == OmniCallPhase.speaking) return;
          phase = OmniCallPhase.speaking;
        case 'response.audio_transcript.delta':
        case 'response.text.delta':
          assistantTranscript += event['delta'] as String? ?? '';
        case 'response.audio_transcript.done':
        case 'response.text.done':
          assistantTranscript =
              (event['transcript'] ?? event['text'] ?? assistantTranscript)
                  as String;
        case 'response.function_call_arguments.done':
          reply.calls[event['call_id'] as String] = event;
        case 'response.output_item.done':
          final item = event['item'];
          if (item is Map && item['type'] == 'function_call') {
            reply.calls[item['call_id'] as String] = item;
          }
        case 'response.done':
          if (reply.done) return;
          reply.done = true;
          final response = event['response'] as Map;
          if (response['status'] == 'failed') {
            throw StateError(
              'Realtime response failed: ${response['status_details'] ?? ''}',
            );
          }
          if (response['status'] == 'cancelled') {
            _interrupt();
            phase = OmniCallPhase.listening;
            _deliver();
            break;
          }
          for (final item in (response['output'] as List? ?? const [])) {
            if (item is Map && item['type'] == 'function_call') {
              reply.calls[item['call_id'] as String] = item;
            }
          }
          if (response['status'] == 'completed' && reply.calls.isNotEmpty) {
            unawaited(_runTools(reply));
          }
          unawaited(_finish(reply));
        default:
          return;
      }
    }
    _update();
  }

  bool _current(_Reply reply) => active && identical(_reply, reply);

  void _queueAudio(_Reply reply, Uint8List bytes) {
    if (!reply.hasAudio) {
      reply.hasAudio = true;
      reply.playback = _player.start(reply.track, sampleRate: 24000, speed: 1);
    }
    reply.playback = reply.playback
        .then((_) async {
          if (_current(reply)) await _player.write(reply.track, bytes);
        })
        .catchError((Object e) {
          if (_current(reply)) _fail(e);
        });
  }

  Future<void> _finish(_Reply reply) async {
    try {
      if (reply.hasAudio) {
        await reply.playback;
        if (!_current(reply)) return;
        await _player.finish(reply.track);
      }
      if (!_current(reply)) return;
      _complete(reply.id, assistantTranscript.trim());
      _reply = null;
      phase = OmniCallPhase.listening;
      _deliver();
      _update();
    } catch (e) {
      if (_current(reply) || (active && _reply == null)) _fail(e);
    }
  }

  Future<void> _runTools(_Reply reply) async {
    final results = <String, String>{};
    for (final entry in reply.calls.entries) {
      if (!active) return;
      if (!_called.add(entry.key)) continue;
      final item = entry.value;
      Map<String, dynamic> result;
      try {
        final args = jsonDecode(item['arguments'] as String);
        if (args is! Map<String, dynamic> || onToolCall == null) {
          throw const FormatException('Invalid tool request');
        }
        result = await onToolCall!(item['name'] as String, args, entry.key);
        results[entry.key] = jsonEncode(result);
      } catch (_) {
        results[entry.key] =
            '{"status":"error","reason":"tool_unavailable_or_invalid_arguments"}';
      }
    }
    if (!active) return;
    _results.addAll(results);
    _deliver();
  }

  void interruptPlayback() {
    if (!active || _reply == null) return;
    _interrupt();
    _waiting = false;
    phase = OmniCallPhase.listening;
    _update();
  }

  void _interrupt({bool cancelServer = true}) {
    final reply = _reply;
    if (reply == null) return;
    _reply = null;
    if (reply.hasAudio) unawaited(_player.stop().catchError(_fail));
    if (cancelServer && !reply.done) _socket!.cancelResponse();
    // The streamed transcript can run ahead of the sound the user actually heard.
    _complete(reply.id, '');
    assistantTranscript = '';
  }

  void _deliver() {
    if (!_canDeliverResult || _results.isEmpty) return;
    _waiting = true;
    phase = OmniCallPhase.thinking;
    try {
      for (final result in _results.entries) {
        _socket!.submitToolResult(result.key, result.value);
      }
      _results.clear();
      _socket!.requestResponse();
      _update();
    } catch (e) {
      _fail(e);
    }
  }

  void _reserve(String id, String role) {
    if (!_saved.contains(id)) _pending.putIfAbsent(id, () => _Transcript(role));
  }

  void _complete(String id, String text) {
    final transcript = _pending[id];
    if (transcript == null) return;
    transcript.text = text;
    _flush();
  }

  void _flush() {
    while (_pending.isNotEmpty) {
      final id = _pending.keys.first;
      final transcript = _pending[id]!;
      final text = transcript.text;
      if (text == null) return;
      _pending.remove(id);
      _saved.add(id);
      if (text.isNotEmpty) {
        _writes = _writes
            .then((_) => saveTranscript(transcript.role, text))
            .catchError((Object e) {
              error = e.toString();
              if (active) unawaited(stop());
            });
      }
    }
  }

  void _fail(Object e) {
    if (!active) return;
    error = e.toString();
    unawaited(stop());
  }

  Future<void> stop() {
    final stopping = _stopping;
    if (stopping != null) return stopping;
    final done = Completer<void>();
    _stopping = done.future;
    unawaited(_end().then(done.complete, onError: done.completeError));
    return done.future;
  }

  Future<void> _end() async {
    try {
      onEnded?.call();
    } finally {
      final work = <Future<void>>[
        if (_ownsRoute) _player.stop(),
        if (_events != null) _events!.cancel(),
        if (_mic != null) _mic!.cancel(),
        if (_socket != null) _socket!.close(),
        _capture.dispose(),
      ];
      if (_ownsRoute) {
        _player.onInterrupted = _previousInterrupt;
        _player.onCallInterrupted = _previousCallInterrupt;
        work.add(_player.setVoiceConversation(false));
        ScreenWakelock.setVoiceConversation(false);
      }
      for (final transcript in _pending.values) {
        transcript.text ??= '';
      }
      _flush();
      try {
        await Future.wait([...work, _writes]);
      } catch (e) {
        error ??= e.toString();
      }
      phase = OmniCallPhase.ended;
      _update();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(stop());
    super.dispose();
  }
}

class _Transcript {
  _Transcript(this.role);
  final String role;
  String? text;
}

class _Reply {
  _Reply(this.id, this.track);
  final String id;
  final int track;
  bool done = false;
  bool hasAudio = false;
  Future<void> playback = Future.value();
  final calls = <String, Map>{};
}
