import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:Kelivo/core/services/asr/asr_audio_capture.dart';
import 'package:Kelivo/core/services/tts/realtime_pcm_player.dart';
import 'package:Kelivo/core/services/voice/qwen_omni_session.dart';
import 'package:Kelivo/features/home/controllers/omni_call_controller.dart';

class _Socket extends Fake implements QwenOmniSession {
  final input = StreamController<Map<String, dynamic>>(sync: true);
  @override
  Stream<Map<String, dynamic>> get events => input.stream;
  final outputs = <String>[];
  int requests = 0;
  int cancels = 0;
  int micBytes = 0;
  @override
  void appendAudio(Uint8List bytes) => micBytes += bytes.length;
  @override
  void cancelResponse() => cancels++;
  @override
  void submitToolResult(String id, String result) => outputs.add('$id $result');
  @override
  void requestResponse() => requests++;
  @override
  Future<void> close() async {
    unawaited(input.close());
  }

  void emit(String type, [Map<String, dynamic> values = const {}]) {
    input.add({'type': type, ...values});
  }

  void response(String id) => emit('response.created', {
    'response': {'id': id},
  });
  void done(String id) => emit('response.done', {
    'response': {'id': id, 'status': 'completed'},
  });
  void audio(String id) =>
      emit('response.audio.delta', {'response_id': id, 'delta': Uint8List(2)});
}

class _Mic extends Fake implements AsrAudioCapture {
  final frames = StreamController<Uint8List>(sync: true);
  int? rate;
  @override
  Future<bool> hasPermission() async => true;
  @override
  Future<Stream<Uint8List>> start({required int sampleRate}) async {
    rate = sampleRate;
    return frames.stream;
  }

  @override
  Future<void> dispose() async {
    unawaited(frames.close());
  }
}

class _Player extends RealtimePcmPlayer {
  final writes = <int>[];
  final drain = Completer<void>();
  bool callMode = false;
  int stops = 0;
  @override
  bool get supported => true;
  @override
  Future<void> setVoiceConversation(bool enabled) async => callMode = enabled;
  @override
  Future<void> startVoiceConversationBackground() async {}
  @override
  Future<void> start(
    int session, {
    required int sampleRate,
    required double speed,
  }) async {
    expect(sampleRate, 24000);
  }

  @override
  Future<void> write(int session, Uint8List bytes) async => writes.add(session);
  @override
  Future<void> finish(int session) => drain.future;
  @override
  Future<void> stop() async => stops++;
}

Future<void> tick() => Future<void>.delayed(Duration.zero);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('tap interrupts playback without a speech detection event', () async {
    final socket = _Socket();
    final mic = _Mic();
    final player = _Player();
    final call = OmniCallController(
      connect: () async => socket,
      capture: mic,
      player: player,
      saveTranscript: (_, _) async {},
    );
    addTearDown(call.dispose);
    await call.start();
    socket.response('old');
    socket.audio('old');
    await tick();
    expect(call.phase, OmniCallPhase.speaking);
    call.interruptPlayback();
    expect(call.phase, OmniCallPhase.listening);
    expect(player.stops, 1);
    expect(socket.cancels, 1);
    socket.audio('old');
    mic.frames.add(Uint8List(4));
    await tick();
    expect(player.writes, [1]);
    expect(socket.micBytes, 4);
    await call.stop();
  });

  test(
    'duplex audio yields immediately; late ASR is saved in spoken order',
    () async {
      final socket = _Socket();
      final mic = _Mic();
      final player = _Player();
      final saved = <String>[];
      var ended = 0;
      final call = OmniCallController(
        connect: () async => socket,
        saveTranscript: (role, text) async => saved.add('$role $text'),
        capture: mic,
        player: player,
        onEnded: () => ended++,
      );
      addTearDown(call.dispose);
      await call.start();
      socket.emit('input_audio_buffer.speech_started', {'item_id': 'noise'});
      socket.emit('input_audio_buffer.speech_stopped', {
        'item_id': 'noise',
        'reason': 'turn_invalid',
      });
      expect(call.phase, OmniCallPhase.listening);
      socket.emit('input_audio_buffer.committed', {'item_id': 'noise'});
      expect(call.phase, OmniCallPhase.listening);
      expect(mic.rate, 16000);
      mic.frames.add(Uint8List(4));
      expect(socket.micBytes, 4);
      socket.emit('input_audio_buffer.speech_started', {'item_id': 'u'});
      socket.emit('input_audio_buffer.speech_stopped', {'item_id': 'u'});
      socket.response('old');
      socket.audio('old');
      socket.emit('response.audio_transcript.done', {
        'response_id': 'old',
        'transcript': '尚未播完',
      });
      await tick();
      expect(player.writes, [1]);
      socket.emit('input_audio_buffer.speech_started', {'item_id': 'u2'});
      expect(player.stops, 1);
      expect(socket.cancels, 1);
      socket.audio('old');
      socket.done('old');
      socket.emit('input_audio_buffer.speech_stopped', {'item_id': 'u2'});
      socket.response('next');
      socket.emit('response.audio_transcript.done', {
        'response_id': 'next',
        'transcript': '接着说',
      });
      socket.audio('next');
      socket.done('next');
      player.drain.complete();
      await tick();
      expect(saved, isEmpty);
      socket.emit('conversation.item.input_audio_transcription.completed', {
        'item_id': 'u2',
        'transcript': '先听我说',
      });
      socket.emit('conversation.item.input_audio_transcription.completed', {
        'item_id': 'u',
        'transcript': '你好',
      });
      await call.stop();
      await call.stop();
      expect(player.writes, [1, 2]);
      expect(saved, ['user 你好', 'user 先听我说', 'assistant 接着说']);
      expect(player.callMode, isFalse);
      expect(ended, 1);
    },
  );

  test(
    'a background tool result waits for the current user and assistant turns',
    () async {
      final socket = _Socket();
      final backend = Completer<Map<String, dynamic>>();
      final calls = <String>[];
      final call = OmniCallController(
        connect: () async => socket,
        capture: _Mic(),
        player: _Player(),
        saveTranscript: (_, _) async {},
        onToolCall: (name, args, callId) {
          expect(callId, 'f1');
          calls.add(name);
          expect(args['question'], 'how');
          return backend.future;
        },
      );
      addTearDown(call.dispose);
      await call.start();
      socket.response('tool');
      socket.emit('response.function_call_arguments.done', {
        'response_id': 'tool',
        'name': 'ask_backend',
        'call_id': 'f1',
        'arguments': '{"question":"how"}',
      });
      socket.done('tool');
      socket.emit('input_audio_buffer.speech_started', {'item_id': 'u2'});
      backend.complete({'status': 'completed'});
      await tick();
      expect(socket.outputs, isEmpty);
      socket.emit('input_audio_buffer.speech_stopped', {'item_id': 'u2'});
      socket.response('interleave');
      socket.done('interleave');
      await tick();
      expect(calls, ['ask_backend']);
      expect(socket.outputs, ['f1 {"status":"completed"}']);
      expect(socket.requests, 1);
      await call.stop();
    },
  );
}
