import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/providers/tts_provider.dart';
import 'package:Kelivo/core/models/mobile_background_settings.dart';
import 'package:Kelivo/core/services/mobile_background.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:Kelivo/core/services/tts/network_tts.dart';
import 'package:Kelivo/core/services/tts/qwen_realtime_tts.dart';
import 'package:Kelivo/core/services/tts/realtime_pcm_player.dart';
import 'package:Kelivo/core/services/tts/tts_playback_models.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import '../../support/business_preferences_test_harness.dart';
import '../../support/qwen_realtime_test_socket.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  const channel = MethodChannel('flutter_tts');
  const audioGlobalChannel = MethodChannel('xyz.luan/audioplayers.global');
  const audioChannel = MethodChannel('xyz.luan/audioplayers');
  late Set<String> audioEventChannels;
  late int speakCallCount;
  late List<String> spokenTexts;
  late String? audioPlayerEventChannel;
  late BusinessPreferencesTestHarness harness;
  late BusinessPreferencesTestSession session;
  const backgroundChannel = MethodChannel('test.tts.background');
  final audioOwners = <String>{};
  var networkSources = 0;
  var networkResumes = 0;
  var rejectPause = false;
  Completer<void>? stopEntered;
  Completer<void>? stopGate;
  Completer<void>? speechGate;
  Completer<void>? preparedGate;
  final audioCalls = <String>[];
  final releaseModes = <String>[];
  final terminalAudioOwners = <Set<String>>[];

  setUp(() async {
    harness = await BusinessPreferencesTestHarness.create();
    session = await harness.open();
    audioOwners.clear();
    networkSources = 0;
    networkResumes = 0;
    rejectPause = false;
    stopEntered = null;
    stopGate = null;
    speechGate = null;
    preparedGate = null;
    audioCalls.clear();
    releaseModes.clear();
    terminalAudioOwners.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(backgroundChannel, (call) async {
          if (call.method == 'audioOwner') {
            final args = call.arguments as Map;
            if (args['active'] == true) {
              audioOwners.add(args['owner'] as String);
            } else {
              audioOwners.remove(args['owner']);
            }
          } else if (call.method == 'sync' &&
              (call.arguments as Map)['terminal'] != null) {
            terminalAudioOwners.add(Set.of(audioOwners));
          }
          return call.method == 'sync' ? <String, dynamic>{} : null;
        });
    audioEventChannels = <String>{};
    speakCallCount = 0;
    spokenTexts = <String>[];
    audioPlayerEventChannel = null;
    _mockAudioEventStream('xyz.luan/audioplayers.global/events');
    audioEventChannels.add('xyz.luan/audioplayers.global/events');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(audioGlobalChannel, (_) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(audioChannel, (call) async {
          audioCalls.add(call.method);
          if (call.method == 'setReleaseMode') {
            releaseModes.add((call.arguments as Map)['releaseMode'] as String);
          }
          if (call.method == 'stop' && stopGate != null) {
            if (stopEntered?.isCompleted == false) stopEntered!.complete();
            await stopGate!.future;
          }
          if (call.method == 'resume') networkResumes++;
          if (call.method == 'pause' && rejectPause) {
            throw PlatformException(code: 'audio_services_reset');
          }
          final args = call.arguments as Map<dynamic, dynamic>;
          final playerId = args['playerId'] as String;
          final eventChannel = 'xyz.luan/audioplayers/events/$playerId';
          if (call.method == 'create') {
            audioPlayerEventChannel = eventChannel;
            _mockAudioEventStream(eventChannel);
            audioEventChannels.add(eventChannel);
          } else if (call.method == 'setSourceUrl') {
            networkSources++;
            final gate = preparedGate;
            unawaited(() async {
              await gate?.future;
              await _emitAudioEvent(eventChannel, {
                'event': 'audio.onPrepared',
                'value': true,
              });
            }());
          }
          return null;
        });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          switch (call.method) {
            case 'getLanguages':
              return const <String>['en-US', 'zh-CN'];
            case 'getEngines':
              return const <String>['test-tts'];
            case 'isLanguageAvailable':
              return true;
            case 'speak':
              speakCallCount++;
              final arguments = call.arguments;
              final text = arguments is Map
                  ? arguments['text']?.toString()
                  : arguments?.toString();
              spokenTexts.add(text ?? '');
              await _emitTtsCallback('speak.onStart');
              await speechGate?.future;
              return 1;
            case 'stop':
              await _emitTtsCallback('speak.onComplete');
              return 1;
            default:
              return null;
          }
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(backgroundChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(audioGlobalChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(audioChannel, null);
    for (final channelName in audioEventChannels) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMessageHandler(channelName, null);
    }
    return harness.dispose();
  });

  test('maps network audio MIME types to matching file extensions', () {
    expect(ttsAudioFileExtensionForMime('audio/mpeg'), 'mp3');
    expect(ttsAudioFileExtensionForMime('audio/wav'), 'wav');
    expect(ttsAudioFileExtensionForMime('audio/flac'), 'flac');
    expect(ttsAudioFileExtensionForMime('audio/pcm'), 'pcm');
  });

  test(
    'realtime paragraphs use one track and wait for native drain before ending',
    () async {
      final socket = QwenRealtimeTestSocket();
      final pcm = _TestPcmPlayer()..drainGate = Completer<void>();
      final service = QwenTtsOptions(
        id: 'live',
        enabled: true,
        name: 'Qwen',
        apiKey: 'test',
        baseUrl: 'https://dashscope.aliyuncs.com',
        model: 'qwen3-tts-flash',
        voice: 'Cherry',
        languageType: 'Auto',
      );
      await session.preferences.setString(
        'tts_services_v1',
        jsonEncode([service.toJson()]),
      );
      await session.preferences.setString(
        'tts_selected_service_id_v1',
        service.id,
      );
      final provider = TtsProvider(
        preferences: session.preferences,
        pcmPlayer: pcm,
        realtimeConnector: (options) => QwenRealtimeTtsSession.connect(
          options,
          connector: (_, {headers}) async => socket,
        ),
      );
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      await provider.enqueueSpeech('reply', '第一段。\n\n');
      await _waitUntil(() => pcm.starts == 1 && socket.sent.length == 2);
      socket.emit({
        'type': 'response.audio.delta',
        'delta': base64Encode([1, 2, 3, 4]),
      });
      socket.emit({
        'type': 'response.done',
        'response': {'status': 'completed'},
      });
      await _waitUntil(() => pcm.samples.length == 4);
      expect(provider.canSeek, isFalse);
      await provider.pause();
      expect(provider.isPaused, isTrue);
      await provider.resume();
      expect(pcm.pauses, 1);
      expect(pcm.resumes, 1);
      await provider.enqueueSpeech('reply', '第一段。\n\n');
      await provider.enqueueSpeech('reply', '第一段。\n\n第二段。\n\n');
      socket.emit({
        'type': 'response.audio.delta',
        'delta': base64Encode([5, 6]),
      });
      await provider.enqueueSpeech('reply', '第一段。\n\n第二段。\n\n', complete: true);
      await _waitUntil(() => pcm.finishes == 1);
      await provider.enqueueSpeech('reply', '第一段。\n\n第二段。\n\n', complete: true);
      expect(provider.isSpeaking, isTrue);
      expect(provider.hasPendingSpeech, isTrue);
      expect(
        socket.sent
            .where((e) => e['type'] == 'input_text_buffer.append')
            .map((e) => e['text']),
        ['第一段。', ' 第二段。'],
      );
      expect(pcm.samples, [1, 2, 3, 4, 5, 6]);
      expect(pcm.starts, 1);
      expect(pcm.finishes, 1);
      expect(networkSources, 0);
      pcm.drainGate!.complete();
      await _waitUntil(() => !provider.hasPendingSpeech);
      expect(provider.playbackState.status, TtsPlaybackStatus.ended);
      expect(provider.canSaveNetworkAudio, isTrue);
      expect(provider.canSeek, isTrue);
    },
  );

  for (final preambleFirst in [true, false]) {
    test(
      'preamble shares the reply stream; preamble first: $preambleFirst',
      () async {
        final socket = QwenRealtimeTestSocket();
        final pcm = _TestPcmPlayer();
        final service = QwenTtsOptions(
          id: 'live',
          enabled: true,
          name: 'Qwen',
          apiKey: 'fixture',
          baseUrl: 'https://dashscope.aliyuncs.com',
          model: 'qwen3-tts-flash',
          voice: 'Cherry',
          languageType: 'Auto',
        );
        await session.preferences.setString(
          'tts_services_v1',
          jsonEncode([service.toJson()]),
        );
        await session.preferences.setString(
          'tts_selected_service_id_v1',
          service.id,
        );
        var connections = 0;
        final provider = TtsProvider(
          preferences: session.preferences,
          pcmPlayer: pcm,
          realtimeConnector: (options) {
            connections++;
            return QwenRealtimeTtsSession.connect(
              options,
              connector: (_, {headers}) async => socket,
            );
          },
        );
        addTearDown(provider.dispose);
        await _waitUntil(() => provider.isAvailable);
        provider.voiceConversationActive = true;
        await provider.beginVoiceReply();
        if (preambleFirst) {
          await provider.speakVoicePreamble('嗯，我想一下。');
        }
        await provider.enqueueSpeech('actual-reply', '先给你结论。\n\n');
        await _waitUntil(() => pcm.starts == 1);
        if (!preambleFirst) {
          await provider.speakVoicePreamble('嗯，我想一下。');
        }
        socket.emit({
          'type': 'response.audio.delta',
          'delta': base64Encode([1, 2]),
        });
        await provider.enqueueSpeech(
          'actual-reply',
          '先给你结论。\n\n再解释一下。',
          complete: true,
        );
        await _waitUntil(
          () => socket.sent.any((e) => e['type'] == 'session.finish'),
        );
        expect(connections, 1);
        expect(pcm.starts, 1);
        final texts = socket.sent
            .where((e) => e['type'] == 'input_text_buffer.append')
            .map((e) => e['text'])
            .join();
        expect(
          texts,
          preambleFirst ? '嗯，我想一下。 先给你结论。 再解释一下。' : '先给你结论。 再解释一下。',
        );
        await provider.stop();
        await provider.speakVoicePreamble('不应该再播放');
        expect(connections, 1);
        expect(provider.hasPendingSpeech, isFalse);
      },
    );
  }

  test(
    'consumed punctuation does not permit rewriting a preamble prefix',
    () async {
      final provider = TtsProvider(preferences: session.preferences);
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      provider.voiceConversationActive = true;
      await provider.beginVoiceReply();
      await provider.enqueueSpeech('reply', '……\n\n');
      await provider.speakVoicePreamble('嗯，我想一下。');
      await provider.enqueueSpeech('reply', '……\n\n好的。', complete: true);
      await _waitUntil(() => spokenTexts.isNotEmpty);
      expect(spokenTexts, ['好的。']);
      expect(provider.error, isNull);
    },
  );

  test(
    'an interrupted voice reply cannot adopt the next turn or speak again',
    () async {
      final provider = TtsProvider(preferences: session.preferences);
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      provider.voiceConversationActive = true;
      await provider.beginVoiceReply();
      await provider.enqueueSpeech('old', '旧回复。还有');
      await _waitUntil(() => spokenTexts.isNotEmpty);
      await provider.stop();
      await provider.beginVoiceReply();
      await provider.enqueueSpeech('old', '旧回复。\n\n迟到内容。', complete: true);
      await provider.enqueueSpeech('new', '新问题的答案。', complete: true);
      await _waitUntil(() => spokenTexts.length == 2);
      expect(spokenTexts, ['旧回复。', '新问题的答案。']);
      expect(provider.error, isNull);
    },
  );

  test('late native pause cannot restore a cancelled realtime reply', () async {
    final socket = QwenRealtimeTestSocket();
    final pcm = _TestPcmPlayer()..pauseGate = Completer<void>();
    final provider = TtsProvider(
      preferences: session.preferences,
      pcmPlayer: pcm,
      realtimeConnector: (options) => QwenRealtimeTtsSession.connect(
        options,
        connector: (_, {headers}) async => socket,
      ),
    );
    addTearDown(provider.dispose);
    await _waitUntil(() => provider.isAvailable);
    final service = QwenTtsOptions(
      enabled: true,
      name: 'Qwen',
      apiKey: 'test',
      baseUrl: 'https://dashscope.aliyuncs.com',
      model: 'qwen3-tts-flash',
      voice: 'Cherry',
      languageType: 'Auto',
    );
    unawaited(provider.speakWithNetworkService(service, '不恢复播放'));
    await _waitUntil(() => pcm.starts == 1);
    final paused = provider.pause();
    await provider.stop();
    pcm.pauseGate!.complete();
    await paused;
    expect(provider.isPaused, isFalse);
    expect(provider.playbackState.isActive, isFalse);
    expect(provider.hasPendingSpeech, isFalse);
  });

  test(
    'phone clauses reach one continuous TTS session before the reply finishes',
    () async {
      final socket = QwenRealtimeTestSocket();
      final pcm = _TestPcmPlayer();
      final service = QwenTtsOptions(
        id: 'live',
        enabled: true,
        name: 'Qwen',
        apiKey: 'fixture',
        baseUrl: 'https://dashscope.aliyuncs.com',
        model: 'qwen3-tts-flash',
        voice: 'Cherry',
        languageType: 'Auto',
      );
      await session.preferences.setString(
        'tts_services_v1',
        jsonEncode([service.toJson()]),
      );
      await session.preferences.setString(
        'tts_selected_service_id_v1',
        service.id,
      );
      var connections = 0;
      final provider = TtsProvider(
        preferences: session.preferences,
        pcmPlayer: pcm,
        realtimeConnector: (options) {
          connections++;
          return QwenRealtimeTtsSession.connect(
            options,
            connector: (_, {headers}) async => socket,
          );
        },
      );
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      provider.voiceConversationActive = true;
      await provider.beginVoiceReply();
      await provider.enqueueSpeech('reply', '两个地方一起看，主要看');
      await _waitUntil(() => pcm.starts == 1);
      expect(
        socket.sent
            .where((e) => e['type'] == 'input_text_buffer.append')
            .single['text'],
        '两个地方一起看，',
      );
      expect(socket.sent.where((e) => e['type'] == 'session.finish'), isEmpty);
      socket.emit({
        'type': 'response.audio.delta',
        'delta': base64Encode([1, 2]),
      });
      await provider.enqueueSpeech(
        'reply',
        '两个地方一起看，主要看明早温度和会不会下雨。',
        complete: true,
      );
      await _waitUntil(
        () => socket.sent.any((e) => e['type'] == 'session.finish'),
      );
      expect(connections, 1);
      expect(pcm.starts, 1);
      expect(
        socket.sent
            .where((e) => e['type'] == 'input_text_buffer.append')
            .map((e) => e['text']),
        ['两个地方一起看，', ' 主要看明早温度和会不会下雨。'],
      );
    },
  );

  test(
    'stopping mutes PCM without waiting for the realtime socket close',
    () async {
      final socket = QwenRealtimeTestSocket()
        ..autoFinish = false
        ..closeGate = Completer<void>();
      final pcm = _TestPcmPlayer();
      final provider = TtsProvider(
        preferences: session.preferences,
        pcmPlayer: pcm,
        realtimeConnector: (options) => QwenRealtimeTtsSession.connect(
          options,
          connector: (_, {headers}) async => socket,
        ),
      );
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      final service = QwenTtsOptions(
        enabled: true,
        name: 'Qwen',
        apiKey: 'test',
        baseUrl: 'https://dashscope.aliyuncs.com',
        model: 'qwen3-tts-flash',
        voice: 'Cherry',
        languageType: 'Auto',
      );
      unawaited(provider.speakWithNetworkService(service, '旧回复'));
      await _waitUntil(() => pcm.starts == 1);
      final stops = pcm.stops;
      try {
        await provider.stop().timeout(const Duration(seconds: 1));
        expect(pcm.stops, greaterThan(stops));
        expect(provider.hasPendingSpeech, isFalse);
        expect(socket.closeGate!.isCompleted, isFalse);
      } finally {
        socket.closeGate!.complete();
      }
    },
  );

  test(
    'stopping during a realtime connection cancels the late socket without playback',
    () async {
      final socket = QwenRealtimeTestSocket();
      final connection = Completer<QwenRealtimeTtsSession>();
      final pcm = _TestPcmPlayer();
      final provider = TtsProvider(
        preferences: session.preferences,
        pcmPlayer: pcm,
        realtimeConnector: (_) => connection.future,
      );
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      final service = QwenTtsOptions(
        enabled: true,
        name: 'Qwen',
        apiKey: 'test',
        baseUrl: 'https://dashscope.aliyuncs.com',
        model: 'qwen3-tts-flash',
        voice: 'Cherry',
        languageType: 'Auto',
      );
      unawaited(provider.speakWithNetworkService(service, '不播放'));
      await _waitUntil(() => !provider.canSeek);
      await provider.stop();
      connection.complete(
        await QwenRealtimeTtsSession.connect(
          service,
          connector: (_, {headers}) async => socket,
        ),
      );
      await _waitUntil(() => socket.closed);
      expect(pcm.starts, 0);
      expect(provider.hasPendingSpeech, isFalse);
      expect(provider.error, isNull);
    },
  );

  test(
    'finishing model input does not wait for a realtime connection',
    () async {
      final socket = QwenRealtimeTestSocket();
      final connection = Completer<QwenRealtimeTtsSession>();
      final pcm = _TestPcmPlayer();
      final service = QwenTtsOptions(
        id: 'live',
        enabled: true,
        name: 'Qwen',
        apiKey: 'test',
        baseUrl: 'https://dashscope.aliyuncs.com',
        model: 'qwen3-tts-flash',
        voice: 'Cherry',
        languageType: 'Auto',
      );
      await session.preferences.setString(
        'tts_services_v1',
        jsonEncode([service.toJson()]),
      );
      await session.preferences.setString(
        'tts_selected_service_id_v1',
        service.id,
      );
      final provider = TtsProvider(
        preferences: session.preferences,
        pcmPlayer: pcm,
        realtimeConnector: (_) => connection.future,
      );
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      await provider.enqueueSpeech('reply', '第一段。\n\n');
      await provider
          .enqueueSpeech('reply', '第一段。\n\n第二段。', complete: true)
          .timeout(const Duration(milliseconds: 250));
      expect(pcm.starts, 0);
      final live = await QwenRealtimeTtsSession.connect(
        service,
        connector: (_, {headers}) async => socket,
      );
      // Audio arriving before native startup is buffered, then played in order.
      socket.emit({
        'type': 'response.audio.delta',
        'delta': base64Encode([1, 2]),
      });
      connection.complete(live);
      await _waitUntil(() => pcm.finishes == 1);
      expect(socket.sent.map((e) => e['type']), [
        'session.update',
        'input_text_buffer.append',
        'input_text_buffer.append',
        'session.finish',
      ]);
      expect(provider.error, isNull);
    },
  );

  test(
    'streamed system paragraphs play once, wait for input and flush the tail',
    () async {
      final provider = TtsProvider(preferences: session.preferences);
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      await provider.enqueueSpeech('reply', '第一');
      expect(spokenTexts, isEmpty);
      await provider.enqueueSpeech('reply', '第一句。第二句！');
      expect(spokenTexts, isEmpty);
      await provider.enqueueSpeech('reply', '第一句。第二句！\n\n第二段');
      await _waitUntil(() => spokenTexts.length == 1);
      expect(spokenTexts, ['第一句。第二句！']);
      await _emitTtsCallback('speak.onComplete');
      await _emitTtsCallback('speak.onComplete');
      expect(provider.playbackState.status, TtsPlaybackStatus.buffering);
      await provider.enqueueSpeech('reply', '第一句。第二句！\n\n第二段');
      expect(spokenTexts, ['第一句。第二句！']);
      await provider.pause();
      await provider.resume();
      expect(spokenTexts, ['第一句。第二句！']);
      const reply = '第一句。第二句！\n\n第二段。还有一句！\n\n最后一段';
      await provider.enqueueSpeech('reply', reply, complete: true);
      await _waitUntil(() => spokenTexts.length == 2);
      await _emitTtsCallback('speak.onComplete');
      await _waitUntil(() => spokenTexts.length == 3);
      await _emitTtsCallback('speak.onComplete');
      expect(spokenTexts, ['第一句。第二句！', '第二段。还有一句！', '最后一段']);
      expect(provider.playbackState.status, TtsPlaybackStatus.ended);
      await provider.enqueueSpeech('reply', reply, complete: true);
      expect(spokenTexts.length, 3);
    },
  );

  test(
    'streamed Markdown does not speak unfinished code or link URLs',
    () async {
      final provider = TtsProvider(preferences: session.preferences);
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      await provider.enqueueSpeech('reply', '开头。\n\n`不要朗读！');
      await _waitUntil(() => spokenTexts.length == 1);
      await _emitTtsCallback('speak.onComplete');
      await provider.enqueueSpeech(
        'reply',
        '开头。\n\n`不要朗读！` [链接。](https://secret.test/x)后面。',
        complete: true,
      );
      await _waitUntil(() => spokenTexts.length == 2);
      expect(spokenTexts, ['开头。', '链接。后面。']);
      await _emitTtsCallback('speak.onComplete');
      expect(provider.playbackState.status, TtsPlaybackStatus.ended);
    },
  );

  test(
    'stop discards queued updates and completion cannot restart the reply',
    () async {
      final provider = TtsProvider(preferences: session.preferences);
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      await provider.enqueueSpeech('reply', '第一句。\n\n');
      await _waitUntil(() => spokenTexts.length == 1);
      await provider.stop();
      await provider.enqueueSpeech('reply', '第一句。\n\n第二句。', complete: true);
      expect(spokenTexts, ['第一句。']);
      expect(provider.isSpeaking, isFalse);
      await provider.enqueueSpeech('next-reply', '新的回复。', complete: true);
      await _waitUntil(() => spokenTexts.length == 2);
      expect(spokenTexts.last, '新的回复。');
      await provider.stop();
    },
  );

  test('stop during streaming preparation cannot start audio later', () async {
    final provider = TtsProvider(preferences: session.preferences);
    addTearDown(provider.dispose);
    await _waitUntil(() => provider.isAvailable);
    stopEntered = Completer<void>();
    stopGate = Completer<void>();
    final queued = provider.enqueueSpeech('reply', '第一句。\n\n');
    await stopEntered!.future;
    final stopped = provider.stop();
    stopGate!.complete();
    await Future.wait([queued, stopped]);
    expect(spokenTexts, isEmpty);
    await provider.enqueueSpeech('reply', '第一句。\n\n第二句。', complete: true);
    expect(spokenTexts, isEmpty);
  });

  test(
    'paragraph spacing and punctuation alone do not add empty synthesis',
    () async {
      final provider = TtsProvider(preferences: session.preferences);
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      await provider.enqueueSpeech('reply', '好！\n\n');
      await _waitUntil(() => spokenTexts.length == 1);
      await provider.enqueueSpeech('reply', '好！\n\n？\n\n');
      expect(provider.playbackState.totalChunks, 1);
      await provider.enqueueSpeech('reply', '好！\n\n？\n\n下一段。', complete: true);
      await _emitTtsCallback('speak.onComplete');
      await _waitUntil(() => spokenTexts.length == 2);
      expect(spokenTexts, ['好！', '下一段。']);
      await provider.stop();
    },
  );

  test(
    'network streaming synthesizes each paragraph once and prefetches ahead',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'kelivo-tts-stream',
      );
      final previousPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _FakePathProviderPlatform(directory.path);
      addTearDown(() async {
        PathProviderPlatform.instance = previousPaths;
        await directory.delete(recursive: true);
      });
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requested = <String>[];
      final firstResponse = Completer<void>();
      server.listen((request) async {
        final data = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        requested.add(data['input'] as String);
        if (requested.length == 1) await firstResponse.future;
        request.response.headers.contentType = ContentType('audio', 'mpeg');
        request.response.add([1, 2, 3, 4]);
        await request.response.close();
      });
      final service = OpenAiTtsOptions(
        id: 'stream',
        enabled: true,
        name: 'test',
        apiKey: '',
        baseUrl: 'http://${server.address.address}:${server.port}/v1',
        model: 'tts',
        voice: 'alloy',
      );
      await session.preferences.setString(
        'tts_services_v1',
        jsonEncode([service.toJson()]),
      );
      await session.preferences.setString(
        'tts_selected_service_id_v1',
        'stream',
      );
      final provider = TtsProvider(preferences: session.preferences);
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      await provider.setCacheNetworkAudioForReplay(true);
      const first = '好，去吧。便利店挑能直接吃的：饭团、三明治、牛奶、香蕉都不错，避开辣的。';
      const second = '买完路上别边走边吃，回去坐下再吃，吃完缓一会儿再洗漱。';
      const third = '这个点吃完就别再开电脑折腾了，十一点关灯。';
      await provider.enqueueSpeech('reply', '$first\n\n');
      await _waitUntil(() => requested.length == 1);
      await provider.enqueueSpeech('reply', '$first\n\n$second\n\n');
      await _waitUntil(() => requested.length == 2);
      expect(networkSources, 0);
      firstResponse.complete();
      await _waitUntil(() => networkResumes == 1);
      expect(releaseModes, ['ReleaseMode.stop']);
      final afterFirstStart = audioCalls.length;
      await _emitAudioEvent(audioPlayerEventChannel!, {
        'event': 'audio.onComplete',
      });
      await _waitUntil(() => networkResumes == 2);
      expect(
        audioCalls
            .skip(afterFirstStart)
            .where(
              (method) => [
                'stop',
                'release',
                'create',
                'setSourceUrl',
                'setPlaybackRate',
                'resume',
              ].contains(method),
            ),
        ['setSourceUrl', 'setPlaybackRate', 'resume'],
      );
      await _emitAudioEvent(audioPlayerEventChannel!, {
        'event': 'audio.onComplete',
      });
      await _waitUntil(
        () => provider.playbackState.status == TtsPlaybackStatus.buffering,
      );
      await provider.enqueueSpeech(
        'reply',
        '$first\n\n$second\n\n$third',
        complete: true,
      );
      await _waitUntil(() => networkResumes == 3);
      await _emitAudioEvent(audioPlayerEventChannel!, {
        'event': 'audio.onComplete',
      });
      await _waitUntil(
        () => provider.playbackState.status == TtsPlaybackStatus.ended,
      );
      expect(requested, [first, second, third]);
      // Cached replay preserves the exact paragraph layout, including its tail.
      unawaited(provider.replay());
      for (var i = 4; i <= 6; i++) {
        await _waitUntil(() => networkResumes == i);
        await _emitAudioEvent(audioPlayerEventChannel!, {
          'event': 'audio.onComplete',
        });
      }
      await _waitUntil(
        () => provider.playbackState.status == TtsPlaybackStatus.ended,
      );
      expect(requested, [first, second, third]);
      expect(audioCalls.where((method) => method == 'create').length, 1);
      expect(
        audioCalls.lastIndexOf('release'),
        greaterThan(audioCalls.lastIndexOf('resume')),
      );
      preparedGate = Completer<void>();
      await provider.enqueueSpeech('next', '准备时暂停。', complete: true);
      await _waitUntil(() => networkSources == 7);
      await provider.pause();
      preparedGate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(networkResumes, 6);
      await provider.stop();
    },
  );

  Future<MobileBackgroundCoordinator> iosBackground({
    bool speech = false,
  }) async {
    final background = MobileBackgroundCoordinator(
      platform: TargetPlatform.iOS,
      channel: backgroundChannel,
    );
    await background.configure(
      MobileBackgroundSettings(backgroundSpeechEnabled: speech),
      await AppLocalizations.delegate.load(const Locale('en')),
    );
    addTearDown(background.dispose);
    return background;
  }

  test(
    'iOS default pauses speech and capture retains priority over resume',
    () async {
      final background = await iosBackground();
      final provider = TtsProvider(
        preferences: session.preferences,
        background: background,
      );
      background.pauseSpeech = provider.pause;
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      background.didChangeAppLifecycleState(AppLifecycleState.paused);
      unawaited(provider.speakSystem('continue after capture'));
      await _waitUntil(() => provider.isPaused);
      expect(speakCallCount, 0);
      background.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await provider.resume();
      expect(speakCallCount, 1);
      await background.setAudioOwner('capture:2', true);
      expect(provider.isPaused, isTrue);
      await background.setAudioOwner('capture:old', false);
      await provider.resume();
      expect(speakCallCount, 1);
      expect(background.hasCaptureAudio, isTrue);
      await background.setAudioOwner('capture:2', false);
      await provider.resume();
      expect(speakCallCount, 2);
      await provider.stop();
      await background.flush();
      expect(audioOwners, isEmpty);
    },
  );

  test(
    'automatic system narration acknowledges cleanup and ownership before generation ends',
    () async {
      final background = await iosBackground(speech: true);
      background.didChangeAppLifecycleState(AppLifecycleState.paused);
      await background.start(
        id: 'generation',
        conversationId: 'chat',
        title: 'Test',
        cancel: () async {},
      );
      final provider = TtsProvider(
        preferences: session.preferences,
        background: background,
      );
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      stopEntered = Completer<void>();
      stopGate = Completer<void>();
      speechGate = Completer<void>();
      var handedOff = false;
      final handoff = provider
          .speak('read the completed answer', waitForCompletion: false)
          .then((_) async {
            handedOff = true;
            await background.finish(
              'generation',
              BackgroundTaskOutcome.completed,
            );
          });
      await stopEntered!.future;
      await background.flush();
      expect(handedOff, isFalse);
      expect(background.activeTaskIds, {'generation'});
      expect(terminalAudioOwners, isEmpty);
      stopGate!.complete();
      await handoff.timeout(const Duration(seconds: 3));
      await _waitUntil(() => speakCallCount == 1);
      expect(speechGate!.isCompleted, isFalse);
      expect(background.activeTaskIds, isEmpty);
      expect(terminalAudioOwners.single, contains('speechBuffering'));
      expect(provider.playbackState.isActive, isTrue);
      speechGate!.complete();
      await _emitTtsCallback('speak.onComplete');
      await _waitUntil(() => !provider.isSpeaking);
      await background.flush();
      expect(audioOwners, isEmpty);
    },
  );

  test(
    'automatic network narration takes over before the server responds',
    () async {
      final background = await iosBackground(speech: true);
      background.didChangeAppLifecycleState(AppLifecycleState.paused);
      await background.start(
        id: 'generation',
        conversationId: 'chat',
        title: 'Test',
        cancel: () async {},
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requested = Completer<void>();
      final response = Completer<void>();
      server.listen((request) async {
        await request.drain<void>();
        requested.complete();
        await response.future;
        request.response.headers.contentType = ContentType('audio', 'mpeg');
        request.response.add([1, 2, 3, 4]);
        await request.response.close();
      });
      final options = OpenAiTtsOptions(
        id: 'network',
        enabled: true,
        name: 'test',
        apiKey: '',
        baseUrl: 'http://${server.address.address}:${server.port}/v1',
        model: 'tts',
        voice: 'alloy',
      );
      await session.preferences.setString(
        'tts_services_v1',
        jsonEncode([options.toJson()]),
      );
      await session.preferences.setString(
        'tts_selected_service_id_v1',
        'network',
      );
      final provider = TtsProvider(
        preferences: session.preferences,
        background: background,
      );
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      await provider
          .speak('read after network buffering', waitForCompletion: false)
          .timeout(const Duration(seconds: 3));
      await background.finish('generation', BackgroundTaskOutcome.completed);
      await requested.future;
      expect(terminalAudioOwners, [
        {'speechBuffering'},
      ]);
      expect(provider.playbackState.status, TtsPlaybackStatus.buffering);
      expect(networkSources, 0);
      expect(response.isCompleted, isFalse);
      await provider.pause();
      await background.flush();
      expect(audioOwners, isEmpty);
      response.complete();
      await provider.stop();
    },
  );

  test(
    'empty or disabled background narration does not retain execution',
    () async {
      final background = await iosBackground();
      background.didChangeAppLifecycleState(AppLifecycleState.paused);
      final provider = TtsProvider(
        preferences: session.preferences,
        background: background,
      );
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      await provider.speak('```\ncode only\n```', waitForCompletion: false);
      await provider.speak(
        'background speech is off',
        waitForCompletion: false,
      );
      await background.flush();
      expect(audioOwners, isEmpty);
      expect(speakCallCount, 0);
      expect(provider.isPaused, isTrue);
      await provider.stop();
    },
  );

  test(
    'resuming a pending network request only holds the buffering lease',
    () async {
      final background = await iosBackground(speech: true);
      final provider = TtsProvider(
        preferences: session.preferences,
        background: background,
      );
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      final directory = await Directory.systemTemp.createTemp(
        'kelivo-tts-resume',
      );
      final previousPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _FakePathProviderPlatform(directory.path);
      addTearDown(() async {
        PathProviderPlatform.instance = previousPaths;
        await directory.delete(recursive: true);
      });
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requested = Completer<void>();
      final response = Completer<void>();
      server.listen((request) async {
        await request.drain<void>();
        requested.complete();
        await response.future;
        request.response.headers.contentType = ContentType('audio', 'mpeg');
        request.response.add([1, 2, 3, 4]);
        await request.response.close();
      });
      unawaited(
        provider.speakWithNetworkService(
          OpenAiTtsOptions(
            enabled: true,
            name: 'test',
            apiKey: '',
            baseUrl: 'http://${server.address.address}:${server.port}/v1',
            model: 'tts',
            voice: 'alloy',
          ),
          'pause and resume before the server answers',
        ),
      );
      await requested.future;
      await provider.pause();
      await provider.resume();
      await background.flush();
      expect(networkResumes, 0);
      expect(networkSources, 0);
      expect(audioOwners, {'speechBuffering'});
      expect(provider.playbackState.status, TtsPlaybackStatus.buffering);

      response.complete();
      await _waitUntil(() => networkResumes > 0);
      expect(audioOwners, contains('speech'));
      expect(networkSources, 1);
      await provider.pause();
      await background.flush();
      expect(audioOwners, isEmpty);
      final resumesBefore = networkResumes;
      await provider.resume();
      expect(networkResumes, resumesBefore + 1);
      expect(provider.playbackState.status, TtsPlaybackStatus.playing);
      expect(audioOwners, contains('speech'));
      await provider.stop();
      await background.flush();
      expect(audioOwners, isEmpty);
    },
  );

  test(
    'late network audio waits through capture and does not restart after stop',
    () async {
      final background = await iosBackground(speech: true);
      final provider = TtsProvider(
        preferences: session.preferences,
        background: background,
      );
      background.pauseSpeech = provider.pause;
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      final directory = await Directory.systemTemp.createTemp(
        'kelivo-tts-background',
      );
      final previousPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _FakePathProviderPlatform(directory.path);
      addTearDown(() async {
        PathProviderPlatform.instance = previousPaths;
        await directory.delete(recursive: true);
      });
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requested = Completer<void>();
      final response = Completer<void>();
      final answered = Completer<void>();
      server.listen((request) async {
        await request.drain<void>();
        requested.complete();
        await response.future;
        request.response.headers.contentType = ContentType('audio', 'mpeg');
        request.response.add([1, 2, 3, 4]);
        await request.response.close();
        answered.complete();
      });
      unawaited(
        provider.speakWithNetworkService(
          OpenAiTtsOptions(
            enabled: true,
            name: 'test',
            apiKey: '',
            baseUrl: 'http://${server.address.address}:${server.port}/v1',
            model: 'tts',
            voice: 'alloy',
          ),
          'wait for a network response',
        ),
      );
      await requested.future;
      rejectPause = true;
      await background.setAudioOwner('capture:1', true);
      background.didChangeAppLifecycleState(AppLifecycleState.paused);
      response.complete();
      await answered.future;
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(networkSources, 0);
      expect(provider.isPaused, isTrue);
      await provider.resume();
      expect(networkSources, 0);
      await provider.stop();
      await background.setAudioOwner('capture:1', false);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(networkSources, 0);
      await background.flush();
      expect(audioOwners, isEmpty);
    },
  );

  test(
    'changing system TTS speed keeps the current playback position',
    () async {
      final provider = TtsProvider(preferences: session.preferences);
      addTearDown(provider.dispose);

      await _waitUntil(() => provider.isAvailable);

      final text = List.filled(240, 'a').join();
      unawaited(provider.speakSystem(text));
      await _waitUntil(
        () => provider.playbackState.status == TtsPlaybackStatus.playing,
      );

      await _emitTtsCallback('speak.onProgress', {
        'text': text,
        'start': 0,
        'end': 80,
        'word': 'a',
      });
      final beforeSpeedChange = provider.playbackState.position;
      expect(beforeSpeedChange, greaterThan(Duration.zero));
      expect(beforeSpeedChange, lessThan(provider.playbackState.duration));

      await provider.setPlaybackSpeed(1.2);

      expect(provider.playbackState.status, isNot(TtsPlaybackStatus.ended));
      expect(provider.playbackState.position, beforeSpeedChange);
    },
  );

  test(
    'finished system TTS can be replayed from the floating player',
    () async {
      final provider = TtsProvider(preferences: session.preferences);
      addTearDown(provider.dispose);

      await _waitUntil(() => provider.isAvailable);

      unawaited(provider.speakSystem('hello again'));
      await _waitUntil(
        () => provider.playbackState.status == TtsPlaybackStatus.playing,
      );
      await _emitTtsCallback('speak.onComplete');
      await _waitUntil(
        () => provider.playbackState.status == TtsPlaybackStatus.ended,
      );

      expect(provider.playbackState.isActive, isFalse);
      expect(provider.playbackState.isPlayerVisible, isTrue);
      final callsBeforeReplay = speakCallCount;

      unawaited(provider.togglePause());
      await _waitUntil(
        () =>
            provider.playbackState.status == TtsPlaybackStatus.playing &&
            speakCallCount == callsBeforeReplay + 1,
      );

      expect(spokenTexts.last, 'hello again');
      expect(provider.playbackState.position, Duration.zero);
    },
  );

  test(
    'prepared UI text reaches system TTS and replay without being stripped',
    () async {
      final provider = TtsProvider(preferences: session.preferences);
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      const text = '-3 `literal value` *times* [data](local)';
      unawaited(provider.speakSystem(text, plainText: true));
      await _waitUntil(() => spokenTexts.isNotEmpty);
      expect(spokenTexts.single, text);
      await _emitTtsCallback('speak.onComplete');
      await _waitUntil(
        () => provider.playbackState.status == TtsPlaybackStatus.ended,
      );
      unawaited(provider.replay());
      await _waitUntil(() => spokenTexts.length == 2);
      expect(spokenTexts, [text, text]);
    },
  );

  test('system TTS strips supported Markdown code ranges', () async {
    final provider = TtsProvider(preferences: session.preferences);
    addTearDown(provider.dispose);

    await _waitUntil(() => provider.isAvailable);

    unawaited(
      provider.speakSystem(
        '保留\n'
        '``print("行内代码")``\n'
        '~~~dart\n'
        'print("波浪线围栏");\n'
        '~~~\n'
        '```dart\n'
        'print("未闭合围栏");',
      ),
    );
    await _waitUntil(
      () => provider.playbackState.status == TtsPlaybackStatus.playing,
    );

    expect(spokenTexts.last, '保留');
  });

  for (final kind in [NetworkTtsKind.openai, NetworkTtsKind.mimo]) {
    for (final replaceSession in [false, true]) {
      test(
        '${kind.name} prefetch cancellation is handled after '
        '${replaceSession ? 'starting another session' : 'stopping'}',
        () async {
          final provider = TtsProvider(preferences: session.preferences);
          addTearDown(provider.dispose);
          await _waitUntil(() => provider.isAvailable);
          final requests = <HttpRequest>[];
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => server.close(force: true));
          server.listen((request) async {
            await request.drain<void>();
            requests.add(request);
          });
          final baseUrl = 'http://${server.address.address}:${server.port}/v1';
          final TtsServiceOptions service = kind == NetworkTtsKind.mimo
              ? MimoTtsOptions(
                  enabled: true,
                  name: 'test',
                  apiKey: '',
                  baseUrl: baseUrl,
                  model: 'mimo-v2.5-tts',
                  voice: 'mimo_default',
                )
              : OpenAiTtsOptions(
                  enabled: true,
                  name: 'test',
                  apiKey: '',
                  baseUrl: baseUrl,
                  model: 'tts',
                  voice: 'alloy',
                );
          unawaited(
            provider.speakWithNetworkService(
              service,
              List.filled(650, 'a').join(),
            ),
          );
          await _waitUntil(() => requests.length == 3);

          if (replaceSession) {
            await provider.speak(
              'replacement session',
              waitForCompletion: false,
            );
            await _waitUntil(
              () => provider.playbackState.status == TtsPlaybackStatus.playing,
            );
          } else {
            await provider.stop();
          }
          for (final request in requests) {
            request.response.add([1, 2, 3, 4]);
            await request.response.close();
          }
          // Let the cancelled synthesis futures settle, including the two
          // prefetched chunks that the playback queue will never await.
          await Future<void>.delayed(const Duration(milliseconds: 100));
          expect(networkSources, 0);
          expect(provider.error, isNull);
          expect(
            provider.playbackState.status,
            replaceSession ? TtsPlaybackStatus.playing : TtsPlaybackStatus.idle,
          );
          await provider.stop();
        },
      );
    }
  }

  test('prefetch failures remain available to the playback queue', () async {
    final directory = await Directory.systemTemp.createTemp(
      'kelivo_tts_prefetch_error_',
    );
    final previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProviderPlatform(directory.path);
    addTearDown(() async {
      PathProviderPlatform.instance = previousPaths;
      await directory.delete(recursive: true);
    });
    final provider = TtsProvider(preferences: session.preferences);
    addTearDown(provider.dispose);
    await _waitUntil(() => provider.isAvailable);
    final requests = <String, HttpRequest>{};
    var requestCount = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      requestCount++;
      requests[(body['input'] as String)[0]] = request;
    });
    final playback = provider.speakWithNetworkService(
      OpenAiTtsOptions(
        enabled: true,
        name: 'test',
        apiKey: '',
        baseUrl: 'http://${server.address.address}:${server.port}/v1',
        model: 'tts',
        voice: 'alloy',
      ),
      ['a', 'b', 'c'].map((letter) => List.filled(220, letter).join()).join(),
    );
    await _waitUntil(() => requests.length == 3);
    for (final letter in ['b', 'c']) {
      requests[letter]!.response
        ..statusCode = HttpStatus.serviceUnavailable
        ..write('temporary provider failure');
      await requests[letter]!.response.close();
    }
    // The future must handle an error even before its chunk is consumed.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(provider.playbackState.status, TtsPlaybackStatus.buffering);
    expect(provider.error, isNull);

    requests['a']!.response.add([1, 2, 3, 4]);
    await requests['a']!.response.close();
    await _waitUntil(
      () => provider.playbackState.status == TtsPlaybackStatus.playing,
    );
    await _emitAudioEvent(audioPlayerEventChannel!, {
      'event': 'audio.onComplete',
    });
    await playback;
    expect(provider.playbackState.status, TtsPlaybackStatus.error);
    expect(provider.error, contains('503'));
    expect(provider.error, contains('temporary provider failure'));
    expect(networkSources, 1);
    expect(requestCount, 3);
  });

  test(
    'prepared UI values reach network TTS unchanged on first play and replay',
    () async {
      final previousPaths = PathProviderPlatform.instance;
      final directory = await Directory.systemTemp.createTemp(
        'kelivo_genui_speech_',
      );
      PathProviderPlatform.instance = _FakePathProviderPlatform(directory.path);
      addTearDown(() async {
        PathProviderPlatform.instance = previousPaths;
        await directory.delete(recursive: true);
      });
      final inputs = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        inputs.add(body['input'] as String);
        request.response.headers.contentType = ContentType('audio', 'mpeg');
        request.response.add([1, 2, 3, 4]);
        await request.response.close();
      });
      final provider = TtsProvider(preferences: session.preferences);
      addTearDown(provider.dispose);
      await _waitUntil(() => provider.isAvailable);
      const text = '-3 `kept` [data](https://example.invalid) _unit_';
      final playback = provider.speakWithNetworkService(
        OpenAiTtsOptions(
          enabled: true,
          name: 'Loopback',
          apiKey: '',
          baseUrl: 'http://${server.address.address}:${server.port}/v1',
          model: 'test',
          voice: 'alloy',
        ),
        text,
        plainText: true,
      );
      await _waitUntil(
        () => provider.playbackState.status == TtsPlaybackStatus.playing,
      );
      await _emitAudioEvent(audioPlayerEventChannel!, {
        'event': 'audio.onComplete',
      });
      await playback;
      expect(inputs, [text]);
      final replay = provider.replay();
      await _waitUntil(
        () =>
            inputs.length == 2 &&
            provider.playbackState.status == TtsPlaybackStatus.playing,
      );
      await _emitAudioEvent(audioPlayerEventChannel!, {
        'event': 'audio.onComplete',
      });
      await replay;
      expect(inputs, [text, text]);
    },
  );

  test('network replay uses cached audio only when enabled', () async {
    final originalPathProvider = PathProviderPlatform.instance;
    final tempDirectory = await Directory.systemTemp.createTemp(
      'kelivo_tts_replay_test_',
    );
    PathProviderPlatform.instance = _FakePathProviderPlatform(
      tempDirectory.path,
    );
    addTearDown(() async {
      PathProviderPlatform.instance = originalPathProvider;
      await tempDirectory.delete(recursive: true);
    });

    var requestCount = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requestCount++;
      await request.drain<void>();
      request.response.statusCode = HttpStatus.ok;
      request.response.add(const <int>[1, 2, 3]);
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));

    final provider = TtsProvider(preferences: session.preferences);
    addTearDown(provider.dispose);
    await _waitUntil(() => provider.isAvailable);

    expect(provider.cacheNetworkAudioForReplay, isFalse);
    await provider.setCacheNetworkAudioForReplay(true);
    expect(
      session.preferences.getBool('tts_cache_network_audio_for_replay_v1'),
      isTrue,
    );

    final service = OpenAiTtsOptions(
      enabled: true,
      name: 'Local TTS',
      apiKey: 'test-key',
      baseUrl: 'http://${server.address.address}:${server.port}/v1',
      model: 'test-model',
      voice: 'alloy',
    );
    unawaited(provider.speakWithNetworkService(service, 'hello network'));
    await _waitUntil(
      () =>
          requestCount == 1 &&
          provider.playbackState.status == TtsPlaybackStatus.playing,
    );
    await _emitAudioEvent(audioPlayerEventChannel!, {
      'event': 'audio.onComplete',
    });
    await _waitUntil(
      () => provider.playbackState.status == TtsPlaybackStatus.ended,
    );

    unawaited(provider.togglePause());
    await _waitUntil(
      () => provider.playbackState.status == TtsPlaybackStatus.playing,
    );
    expect(requestCount, 1);
    await _emitAudioEvent(audioPlayerEventChannel!, {
      'event': 'audio.onComplete',
    });
    await _waitUntil(
      () => provider.playbackState.status == TtsPlaybackStatus.ended,
    );

    await provider.setCacheNetworkAudioForReplay(false);
    unawaited(provider.togglePause());
    await _waitUntil(
      () =>
          requestCount == 2 &&
          provider.playbackState.status == TtsPlaybackStatus.playing,
    );
    await _emitAudioEvent(audioPlayerEventChannel!, {
      'event': 'audio.onComplete',
    });
    await _waitUntil(
      () => provider.playbackState.status == TtsPlaybackStatus.ended,
    );
  });
}

Future<void> _waitUntil(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for TTS provider condition');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _emitTtsCallback(String method, [dynamic arguments]) async {
  final data = const StandardMethodCodec().encodeMethodCall(
    MethodCall(method, arguments),
  );
  final completer = Completer<void>();
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage('flutter_tts', data, (_) => completer.complete());
  await completer.future;
}

Future<void> _emitAudioEvent(String channel, Map<String, dynamic> event) async {
  final data = const StandardMethodCodec().encodeSuccessEnvelope(event);
  final completer = Completer<void>();
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(channel, data, (_) => completer.complete());
  await completer.future;
}

void _mockAudioEventStream(String channel) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMessageHandler(channel, (message) async {
        final methodCall = const StandardMethodCodec().decodeMethodCall(
          message,
        );
        if (methodCall.method == 'listen' || methodCall.method == 'cancel') {
          return const StandardMethodCodec().encodeSuccessEnvelope(null);
        }
        fail(
          'Unexpected audioplayers event stream method ${methodCall.method}',
        );
      });
}

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.path);

  final String path;

  @override
  Future<String?> getTemporaryPath() async => path;
}

class _TestPcmPlayer extends RealtimePcmPlayer {
  @override
  Future<void> setVoiceConversation(bool enabled) async {}
  int starts = 0;
  int stops = 0;
  int finishes = 0;
  int pauses = 0;
  int resumes = 0;
  final samples = <int>[];
  Completer<void>? drainGate;
  Completer<void>? pauseGate;
  @override
  bool get supported => true;
  @override
  Future<void> start(
    int session, {
    required int sampleRate,
    required double speed,
  }) async {
    starts++;
    expect(sampleRate, 24000);
  }

  @override
  Future<void> write(int session, Uint8List bytes) async {
    samples.addAll(bytes);
  }

  @override
  Future<void> finish(int session) async {
    finishes++;
    await drainGate?.future;
  }

  @override
  Future<void> stop() async {
    stops++;
  }

  @override
  Future<void> pause() async {
    pauses++;
    await pauseGate?.future;
  }

  @override
  Future<void> resume() async {
    resumes++;
  }

  @override
  Future<void> setSpeed(double speed) async {}
  @override
  Future<Duration> position() async => Duration.zero;
}
