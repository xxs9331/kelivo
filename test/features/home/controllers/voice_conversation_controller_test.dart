import 'dart:async';

import 'package:Kelivo/core/models/chat_input_data.dart';
import 'package:Kelivo/core/providers/asr_provider.dart';
import 'package:Kelivo/core/providers/tts_provider.dart';
import 'package:Kelivo/core/services/asr/asr_service_options.dart';
import 'package:Kelivo/core/services/screen_wakelock.dart';
import 'package:Kelivo/features/home/controllers/voice_conversation_controller.dart';
import 'package:Kelivo/features/home/services/voice_call_runtime.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late _Recognizer asr;
  late _Speech tts;
  late VoiceConversationController controller;
  late List<String> messages;
  var generating = false;
  var rejected = false;
  var interruptions = 0;
  late AsrServiceOptions recognizer;
  var pause = const Duration(milliseconds: 1400);

  setUp(() {
    ScreenWakelock.debugReset(platformApply: (_) {});
    asr = _Recognizer();
    tts = _Speech();
    messages = [];
    generating = false;
    rejected = false;
    interruptions = 0;
    recognizer = SystemAsrOptions();
    pause = const Duration(milliseconds: 1400);
    controller = VoiceConversationController(
      handsFree: true,
      autoSubmitPause: () => pause,
      asr: asr,
      tts: tts,
      selectedRecognizer: () => recognizer,
      generating: () => generating,
      interruptGeneration: () {
        interruptions++;
        generating = false;
      },
      submit: (text) async {
        expect(asr.isActive, isFalse);
        messages.add(text);
        generating = !rejected;
        return rejected
            ? ChatInputSubmissionResult.rejected
            : ChatInputSubmissionResult.sent;
      },
    );
  });
  tearDown(() async {
    await controller.stop();
    controller.dispose();
    ScreenWakelock.debugReset();
  });

  for (final failure in ['microphone', 'playback']) {
    test(
      'hangup releases call route even when $failure cleanup fails',
      () async {
        await controller.start();
        asr.failCancel = failure == 'microphone';
        tts.failStop = failure == 'playback';
        await controller.stop();
        expect(controller.active, isFalse);
        expect(tts.voiceConversationActive, isFalse);
        expect(tts.routes, [true, false]);
        expect(ScreenWakelock.debugHeld, isFalse);
        expect(controller.error, contains('disconnected'));
      },
    );
  }

  test(
    'background service failure ends the microphone and releases the screen',
    () async {
      tts.backgroundReady = Completer<void>();
      final starting = controller.start();
      await Future<void>.delayed(Duration.zero);
      expect(asr.isListening, isTrue);
      expect(ScreenWakelock.debugHeld, isTrue);
      tts.backgroundReady!.completeError(StateError('service denied'));
      await starting;
      expect(controller.phase, VoiceConversationPhase.error);
      expect(asr.isActive, isFalse);
      expect(tts.voiceConversationActive, isFalse);
      expect(ScreenWakelock.debugHeld, isFalse);
    },
  );

  for (final outcome in ['silence', 'failure', 'speech']) {
    test('result presentation handles $outcome without losing facts', () async {
      controller.dispose();
      final completion = Completer<String>();
      final wording = Completer<String>();
      final composing = Completer<void>();
      final saved = <String>[];
      final runtime = VoiceCallRuntime(
        cancelRequest: (_) {},
        generateBackend: (_, _, _) => completion.future,
        generateSpeech: (_, _, _) {
          composing.complete();
          return wording.future.then((text) {
            if (text == 'failure') throw StateError('connection lost');
            return text;
          });
        },
      );
      addTearDown(runtime.dispose);
      runtime.persist = (_, _, text) async {
        saved.add(text);
        return 'result';
      };
      controller = VoiceConversationController(
        asr: asr,
        tts: tts,
        selectedRecognizer: () => recognizer,
        generating: () => false,
        interruptGeneration: () {},
        submit: (_) async => ChatInputSubmissionResult.sent,
        runtime: runtime,
        conversationId: () => 'chat',
        deliveryFailure: '结果已保存，暂时无法播报。',
      );
      await controller.start();
      runtime.ask(
        '查结果',
        VoiceRequestContext(
          config: ProviderConfig(
            id: 'test',
            name: 'test',
            enabled: true,
            apiKey: '',
            baseUrl: 'https://example.com',
          ),
          modelId: 'test',
          messages: [],
          tools: [],
        ),
      );
      completion.complete('完整事实');
      await composing.future;
      if (outcome == 'failure') {
        wording.complete('failure');
      } else {
        if (outcome == 'speech') {
          asr.listening = true;
          asr.text = '等一下，我已经找到了';
          asr.voiceDetected = true;
        }
        wording.complete(outcome == 'silence' ? '<voice_silence>' : '旧措辞');
      }
      await Future<void>.delayed(Duration.zero);
      expect(controller.active, isTrue);
      expect(controller.error, isNull);
      expect(saved, ['完整事实']);
      if (outcome == 'failure') {
        expect(tts.played, ['结果已保存，暂时无法播报。']);
      } else {
        expect(tts.played, isEmpty);
      }
      expect(runtime.hasReadyResult, outcome == 'speech');
      if (outcome == 'speech') {
        expect(controller.phase, VoiceConversationPhase.listening);
        expect(asr.text, '等一下，我已经找到了');
      }
    });
  }

  test(
    'backend result waits while user holds microphone and then uses shared-chat message',
    () async {
      controller.dispose();
      final completion = Completer<String>();
      final runtime = VoiceCallRuntime(
        generateSpeech: (_, result, _) async => result.text,
        cancelRequest: (_) {},
        generateBackend: (_, _, _) => completion.future,
      );
      addTearDown(runtime.dispose);
      final saved = <String>[];
      final savedChats = <String>[];
      var conversationId = 'same-chat';
      runtime.persist = (id, result, text) async {
        savedChats.add(id);
        saved.add(text);
        return 'saved-message';
      };
      controller = VoiceConversationController(
        asr: asr,
        tts: tts,
        selectedRecognizer: () => recognizer,
        generating: () => generating,
        interruptGeneration: () => generating = false,
        submit: (text) async {
          messages.add(text);
          return ChatInputSubmissionResult.sent;
        },
        runtime: runtime,
        conversationId: () => conversationId,
        backendFailure: '这次没查到。',
      );
      await controller.start();
      await controller.pressToTalk();
      runtime.ask(
        '预算',
        VoiceRequestContext(
          config: ProviderConfig(
            id: 'fixture',
            enabled: true,
            name: 'fixture',
            apiKey: 'fixture',
            baseUrl: 'https://api.deepseek.com',
          ),
          modelId: 'deepseek-flash',
          messages: [],
          tools: [],
        ),
      );
      completion.complete('三百元。');
      await Future<void>.delayed(Duration.zero);
      expect(saved, ['三百元。']);
      expect(savedChats, ['same-chat']);
      expect(tts.played, isEmpty);
      expect(runtime.taskStatusMessage, isNotNull);
      asr.text = '继续聊聊';
      await controller.releaseToTalk();
      await Future<void>.delayed(Duration.zero);
      expect(messages, ['继续聊聊']);
      expect(saved, ['三百元。']);
      expect(tts.played, ['三百元。']);
      expect(tts.playedMessageIds, ['saved-message']);
      expect(runtime.taskStatusMessage, isNull);
      expect(controller.phase, VoiceConversationPhase.replying);
      await controller.stop();
      conversationId = 'another-chat';
      await controller.start();
      expect(runtime.conversationId, 'another-chat');
    },
  );

  test(
    'backend failure is spoken, and hangup during persistence cannot play late result',
    () async {
      for (final hangup in [false, true]) {
        controller.dispose();
        final runtime = VoiceCallRuntime(
          generateSpeech: (_, result, _) async =>
              result.failed ? '这次没查到。' : result.text,
          cancelRequest: (_) {},
          generateBackend: (_, _, _) => Future.error(StateError('offline')),
        );
        final write = Completer<String>();
        runtime.persist = (_, _, _) => write.future;
        controller = VoiceConversationController(
          asr: asr,
          tts: tts,
          selectedRecognizer: () => recognizer,
          generating: () => false,
          interruptGeneration: () {},
          submit: (_) async => ChatInputSubmissionResult.sent,
          runtime: runtime,
          conversationId: () => 'same-chat',
          backendFailure: '这次没查到。',
        );
        await controller.start();
        runtime.ask(
          '预算',
          VoiceRequestContext(
            config: ProviderConfig(
              id: 'fixture',
              enabled: true,
              name: 'fixture',
              apiKey: 'fixture',
              baseUrl: 'https://api.deepseek.com',
            ),
            modelId: 'deepseek-flash',
            messages: [],
            tools: [],
          ),
        );
        await Future<void>.delayed(Duration.zero);
        if (hangup) await controller.stop();
        final playedBefore = tts.played.length;
        write.complete('saved-message');
        await Future<void>.delayed(Duration.zero);
        expect(tts.played.length, playedBefore + (hangup ? 0 : 1));
        if (!hangup) {
          expect(tts.played.last, '这次没查到。');
          expect(runtime.taskStatusMessage, isNull);
        }
        await controller.stop();
        runtime.dispose();
      }
    },
  );

  for (final duringAsr in [true, false]) {
    test(
      'interruption while preparing backend speech requeues it (ASR=$duringAsr)',
      () async {
        controller.dispose();
        final completion = Completer<String>();
        final runtime = VoiceCallRuntime(
          generateSpeech: (_, result, _) async => result.text,
          generateBackend: (_, _, _) => completion.future,
        );
        addTearDown(runtime.dispose);
        var writes = 0;
        runtime.persist = (_, _, _) async {
          writes++;
          return 'saved-result';
        };
        controller = VoiceConversationController(
          asr: asr,
          tts: tts,
          selectedRecognizer: () => recognizer,
          generating: () => false,
          interruptGeneration: () {},
          submit: (_) async => ChatInputSubmissionResult.sent,
          runtime: runtime,
          conversationId: () => 'chat',
        );
        await controller.start();
        final gate = Completer<void>();
        if (duringAsr) {
          asr.cancelGate = gate;
        } else {
          tts.replyGate = gate;
        }
        runtime.ask(
          '查时长',
          VoiceRequestContext(
            config: ProviderConfig(
              id: 'fixture',
              name: 'fixture',
              enabled: true,
              apiKey: 'fixture',
              baseUrl: 'https://api.deepseek.com',
            ),
            modelId: 'deepseek-flash',
            messages: [],
            tools: [],
          ),
        );
        completion.complete('大约半小时。');
        await Future<void>.delayed(Duration.zero);
        expect(writes, 1);
        expect(controller.phase, VoiceConversationPhase.replying);
        final pressing = controller.pressToTalk();
        await Future<void>.delayed(Duration.zero);
        gate.complete();
        await pressing;
        await Future<void>.delayed(Duration.zero);
        expect(tts.played, isEmpty);
        expect(runtime.hasReadyResult, isTrue);
        expect(runtime.taskStatusMessage, isNotNull);
        await controller.releaseToTalk();
        await Future<void>.delayed(Duration.zero);
        expect(tts.played, ['大约半小时。']);
        expect(tts.playedMessageIds, ['saved-result']);
        expect(writes, 1);
        expect(runtime.hasReadyResult, isFalse);
        expect(runtime.taskStatusMessage, isNull);
      },
    );
  }

  test('a ready lookup continues as soon as the spoken lead ends', () async {
    controller.dispose();
    final result = Completer<String>();
    final runtime = VoiceCallRuntime(
      generateSpeech: (_, result, _) async => result.text,
      generateBackend: (_, _, _) => result.future,
    );
    addTearDown(runtime.dispose);
    runtime.persist = (_, _, _) async => 'result-message';
    tts.automatic = true;
    controller = VoiceConversationController(
      asr: asr,
      tts: tts,
      selectedRecognizer: () => recognizer,
      handsFree: true,
      generating: () => generating,
      interruptGeneration: () => generating = false,
      submit: (text) async {
        messages.add(text);
        generating = true;
        return ChatInputSubmissionResult.sent;
      },
      runtime: runtime,
      conversationId: () => 'chat',
      backendFailure: '这次没查到。',
    );
    await controller.start();
    asr.text = '明早天气怎么样';
    asr.listening = false;
    asr.notifyListeners();
    await Future<void>.delayed(Duration.zero);
    tts.busy = true;
    runtime.ask(
      '查天气',
      VoiceRequestContext(
        config: ProviderConfig(
          id: 'fixture',
          name: 'fixture',
          enabled: true,
          apiKey: 'fixture',
          baseUrl: 'https://api.deepseek.com',
        ),
        modelId: 'deepseek-flash',
        messages: [],
        tools: [],
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 550));
    result.complete('明早有雨。');
    await Future<void>.delayed(Duration.zero);
    expect(tts.played, isEmpty);
    generating = false;
    tts.busy = false;
    tts.notifyListeners();
    await Future<void>.delayed(Duration.zero);
    expect(tts.played, ['明早有雨。']);
    expect(tts.playedMessageIds, ['result-message']);
  });

  test(
    'long pause waits beyond 1.4 seconds and live adjustment takes effect',
    () async {
      pause = const Duration(milliseconds: 2400);
      await controller.start();
      expect(asr.silenceTimeout, pause + const Duration(milliseconds: 400));
      asr.text = '让我想一下';
      asr.level = .4;
      asr.notifyListeners();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      asr.level = 0;
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(messages, isEmpty);
      pause = const Duration(milliseconds: 500);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(messages, ['让我想一下']);
    },
  );

  test(
    'a trailing comma gives the speaker time to finish the same turn',
    () async {
      pause = const Duration(milliseconds: 500);
      await controller.start();
      asr.text = '我想问，';
      asr.notifyListeners();
      await Future<void>.delayed(const Duration(milliseconds: 680));
      expect(messages, isEmpty);
      asr.text = '我想问，明天几点出发？';
      asr.notifyListeners();
      await Future<void>.delayed(const Duration(milliseconds: 680));
      expect(messages, [asr.text]);
    },
  );

  test('hangup cancels a thinking reply and cannot restart speech', () async {
    await controller.start();
    asr.text = '帮我计算';
    asr.listening = false;
    asr.notifyListeners();
    await Future<void>.delayed(Duration.zero);
    expect(generating, isTrue);
    await controller.stop();
    expect(interruptions, 1);
    expect(generating, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 1250));
    expect(tts.preambles, 0);
    expect(controller.phase, VoiceConversationPhase.idle);
  });

  test(
    'push to talk captures only while held and interrupts explicitly',
    () async {
      controller.handsFree = false;
      await controller.start();
      expect(controller.phase, VoiceConversationPhase.ready);
      expect(asr.starts, 0);
      await controller.pressToTalk();
      asr.text = '你好';
      asr.listening = false;
      asr.notifyListeners();
      expect(messages, isEmpty);
      await controller.releaseToTalk();
      expect(messages, ['你好']);
      expect(controller.phase, VoiceConversationPhase.replying);
      expect(asr.isActive, isFalse);
      tts.busy = true;
      await controller.pressToTalk();
      expect(interruptions, 1);
      expect(tts.busy, isFalse);
      expect(asr.isListening, isTrue);
      asr.text = '换个问题';
      await controller.releaseToTalk();
      expect(messages, ['你好', '换个问题']);
      generating = false;
      controller.replyStateChanged();
      expect(controller.phase, VoiceConversationPhase.ready);
      expect(asr.isActive, isFalse);
    },
  );

  test('cancelled hold sends nothing; always-on remains optional', () async {
    controller.handsFree = false;
    await controller.start();
    await controller.pressToTalk();
    asr.text = '不发送';
    await controller.releaseToTalk(cancel: true);
    expect(messages, isEmpty);
    expect(controller.phase, VoiceConversationPhase.ready);
    await controller.setHandsFree(true);
    expect(asr.isListening, isTrue);
    await controller.setHandsFree(false);
    expect(asr.isActive, isFalse);
    expect(controller.phase, VoiceConversationPhase.ready);
  });

  test('slow replies do not repeatedly play a fixed filler', () async {
    controller.handsFree = false;
    await controller.start();
    await controller.pressToTalk();
    asr.text = '帮我总结';
    await controller.releaseToTalk();
    await Future<void>.delayed(const Duration(milliseconds: 1250));
    expect(tts.preambles, 0);
    await controller.pressToTalk();
    asr.text = '不用了';
    await controller.releaseToTalk();
    await Future<void>.delayed(const Duration(milliseconds: 1250));
    expect(tts.preambles, 0);
  });

  test('does not preface a fast reply or an ended call', () async {
    await controller.start();
    asr.text = '你好';
    asr.listening = false;
    asr.notifyListeners();
    await Future<void>.delayed(Duration.zero);
    tts.startedReply = true;
    await Future<void>.delayed(const Duration(milliseconds: 1250));
    expect(tts.preambles, 0);
    await controller.stop();
    await Future<void>.delayed(const Duration(milliseconds: 1250));
    expect(tts.preambles, 0);
  });

  test(
    'a late background service acknowledgement cannot revive an ended call',
    () async {
      tts.backgroundReady = Completer<void>();
      final starting = controller.start();
      await Future<void>.delayed(Duration.zero);
      await controller.stop();
      tts.backgroundReady!.complete();
      await starting;
      expect(controller.phase, VoiceConversationPhase.idle);
      expect(asr.isActive, isFalse);
      expect(ScreenWakelock.debugHeld, isFalse);
    },
  );

  test(
    'silence sends once; listening resumes only after generation and speech drain',
    () async {
      await controller.start();
      asr.text = '你好';
      asr.notifyListeners();
      await Future<void>.delayed(const Duration(milliseconds: 1550));
      expect(messages, ['你好']);
      expect(controller.phase, VoiceConversationPhase.replying);
      expect(asr.isActive, isFalse);
      tts.busy = true;
      generating = false;
      controller.replyStateChanged();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(asr.starts, 1);
      tts.busy = false;
      tts.notifyListeners();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(asr.starts, 2);
      expect(controller.phase, VoiceConversationPhase.listening);
      expect(tts.voiceConversationActive, isTrue);
    },
  );

  test(
    'silence with no speech does not send or restart the microphone',
    () async {
      await controller.start();
      await Future<void>.delayed(const Duration(milliseconds: 1550));
      expect(messages, isEmpty);
      expect(asr.finishes, 0);
      expect(asr.starts, 1);
    },
  );

  test(
    'recording-only ASR sends after sustained sound followed by silence',
    () async {
      await controller.start();
      asr.level = 0.4;
      asr.text = '离线识别的结果';
      await Future<void>.delayed(const Duration(milliseconds: 250));
      asr.level = 0;
      await Future<void>.delayed(const Duration(milliseconds: 1550));
      expect(messages, ['离线识别的结果']);
      expect(asr.finishes, 1);
      expect(asr.isActive, isFalse);
    },
  );

  test(
    'system final result sends immediately and interruption closes both engines',
    () async {
      await controller.start();
      asr.text = '第一条';
      asr.listening = false;
      asr.notifyListeners();
      await Future<void>.delayed(Duration.zero);
      expect(messages, ['第一条']);
      tts.busy = true;
      await controller.interrupt();
      expect(interruptions, 1);
      expect(tts.busy, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(asr.starts, 2);
    },
  );

  test(
    'double start and stopping during initialization cannot reopen the microphone',
    () async {
      tts.gate = Completer<void>();
      final starting = controller.start();
      await controller.start();
      final stopping = controller.stop();
      tts.gate!.complete();
      await Future.wait([starting, stopping]);
      expect(asr.starts, 0);
      expect(controller.active, isFalse);
      expect(tts.voiceConversationActive, isFalse);
    },
  );

  test(
    'stopping during transcription prevents a stale message submission',
    () async {
      await controller.start();
      asr.finishGate = Completer<String>();
      asr.text = '不要发送';
      asr.listening = false;
      asr.notifyListeners();
      await controller.stop();
      asr.finishGate!.complete('不要发送');
      await Future<void>.delayed(Duration.zero);
      expect(messages, isEmpty);
      expect(controller.active, isFalse);
    },
  );

  test(
    'late cancellation cleanup cannot stop a restarted voice conversation',
    () async {
      await controller.start();
      asr.cancelGate = Completer<void>();
      final stopping = controller.stop();
      await controller.start();
      expect(controller.phase, VoiceConversationPhase.listening);
      expect(tts.stops, 2);
      asr.cancelGate!.complete();
      await stopping;
      expect(tts.stops, 2);
      expect(asr.isListening, isTrue);
      expect(tts.voiceConversationActive, isTrue);
    },
  );

  test(
    'a rejected message ends voice mode without retrying or losing its transcript',
    () async {
      rejected = true;
      await controller.start();
      asr.text = '保留草稿';
      asr.listening = false;
      asr.notifyListeners();
      await Future<void>.delayed(Duration.zero);
      expect(messages, ['保留草稿']);
      expect(controller.phase, VoiceConversationPhase.error);
      expect(asr.text, '保留草稿');
      expect(tts.voiceConversationActive, isFalse);
    },
  );
  test(
    'opening speech automatically stops the reply and retains the recording',
    () async {
      tts.automatic = true;
      recognizer = DashScopeAsrOptions(apiKey: 'fixture');
      await controller.start();
      asr.text = '第一条';
      asr.listening = false;
      asr.notifyListeners();
      await Future<void>.delayed(Duration.zero);
      expect(asr.standby, isTrue);
      expect(asr.starts, 2);
      tts.busy = true;
      asr.text = '等等，我想换个问题';
      asr.level = 0.4;
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(interruptions, 0);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(interruptions, 1);
      expect(tts.busy, isFalse);
      expect(controller.phase, VoiceConversationPhase.listening);
      expect(asr.starts, 2);
      expect(asr.promotions, 1);
      expect(asr.text, '等等，我想换个问题');
      asr.level = 0;
      await Future<void>.delayed(const Duration(milliseconds: 1550));
      expect(messages, ['第一条', '等等，我想换个问题']);
    },
  );

  test(
    'growing quiet partial speech stops playback before recognition ends',
    () async {
      tts.automatic = true;
      await controller.start();
      asr.text = '第一条';
      asr.listening = false;
      asr.notifyListeners();
      await Future<void>.delayed(Duration.zero);
      tts.words = '今天可以去便利店买晚饭。';
      tts.busy = true;
      asr.level = .01;
      for (final text in [
        '等等我想',
        '等等我想问',
        '等等我想问另一',
        '等等我想问另一个',
        '等等我想问另一个问题',
      ]) {
        asr.text = text;
        asr.notifyListeners();
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      expect(asr.finalTranscript, isFalse);
      expect(interruptions, 1);
      expect(tts.busy, isFalse);
      expect(controller.phase, VoiceConversationPhase.listening);
      expect(asr.text, '等等我想问另一个问题');
      expect(messages, ['第一条']);
    },
  );

  for (final echo in [false, true]) {
    test(
      'stale partial text and growing playback echo cannot interrupt (echo=$echo)',
      () async {
        tts.automatic = true;
        await controller.start();
        asr.text = '第一条';
        asr.listening = false;
        asr.notifyListeners();
        await Future<void>.delayed(Duration.zero);
        tts.words = '今天可以先去便利店买一点吃的。';
        tts.busy = true;
        asr.level = .01;
        for (final text in [
          '今天可以',
          '今天可以先去',
          '今天可以先去便利',
          '今天可以先去便利店',
          '今天可以先去便利店买',
        ]) {
          asr.text = echo ? text : '等等我想问';
          asr.notifyListeners();
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
        expect(interruptions, 0);
        expect(tts.busy, isTrue);
      },
    );
  }

  test('loud non-speech does not interrupt a reply', () async {
    tts.automatic = true;
    recognizer = DashScopeAsrOptions(apiKey: 'fixture');
    await controller.start();
    asr.text = '第一条';
    asr.listening = false;
    asr.notifyListeners();
    await Future<void>.delayed(Duration.zero);
    tts.busy = true;
    asr.voiceDetected = false;
    asr.level = 0.9;
    await Future<void>.delayed(const Duration(milliseconds: 350));
    expect(interruptions, 0);
    expect(controller.phase, VoiceConversationPhase.replying);
    expect(tts.busy, isTrue);
  });

  test(
    'system recognition suppresses echoed text and keeps the new interruption',
    () async {
      tts.automatic = true;
      await controller.start();
      asr.text = '第一条';
      asr.listening = false;
      asr.notifyListeners();
      await Future<void>.delayed(Duration.zero);
      tts.words = '今天可以先去便利店买一点吃的。';
      tts.busy = true;
      asr.level = .4;
      asr.text = '今天可以先去便利店';
      asr.notifyListeners();
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(interruptions, 0);
      asr.text = '今天可以先去便利店等等，我不去了';
      asr.level = .9;
      asr.notifyListeners();
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(interruptions, 1);
      expect(asr.text, '等等，我不去了');
      expect(controller.phase, VoiceConversationPhase.listening);
    },
  );

  test(
    'reply completion keeps standby ready without opening cloud recognition',
    () async {
      tts.automatic = true;
      recognizer = DashScopeAsrOptions(apiKey: 'fixture');
      await controller.start();
      asr.text = '第一条';
      asr.listening = false;
      asr.notifyListeners();
      await Future<void>.delayed(Duration.zero);
      generating = false;
      tts.notifyListeners();
      await Future<void>.delayed(Duration.zero);
      expect(asr.promotions, 0);
      expect(asr.standby, isTrue);
      expect(asr.starts, 2);
      expect(controller.phase, VoiceConversationPhase.listening);
      expect(interruptions, 0);
    },
  );

  test('system handoff keeps a partial continuation after the echo', () async {
    tts.automatic = true;
    await controller.start();
    asr.text = '第一条';
    asr.listening = false;
    asr.notifyListeners();
    await Future<void>.delayed(Duration.zero);

    tts.words = '知道了';
    asr.text = '知道了';
    asr.notifyListeners();
    generating = false;
    tts.notifyListeners();
    asr.text = '知道了我还想';
    asr.notifyListeners();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(controller.phase, VoiceConversationPhase.listening);
    expect(asr.text, '我还想');
    asr.listening = false;
    asr.notifyListeners();
    await Future<void>.delayed(Duration.zero);
    expect(messages, ['第一条', '我还想']);
  });

  for (final alreadyDone in [false, true]) {
    test(
      'quiet system final interrupts playback and preserves words (done=$alreadyDone)',
      () async {
        tts.automatic = true;
        await controller.start();
        asr.text = '第一条';
        asr.listening = false;
        asr.notifyListeners();
        await Future<void>.delayed(Duration.zero);
        tts.words = '今天可以先去便利店买一点吃的。';
        tts.busy = true;
        asr.text = '今天可以先去便利店';
        asr.finalTranscript = true;
        asr.notifyListeners();
        await Future<void>.delayed(Duration.zero);
        expect(interruptions, 0);
        asr.text = '今天可以先去便利店等等';
        asr.level = .01;
        asr.listening = !alreadyDone;
        asr.notifyListeners();
        await Future<void>.delayed(Duration.zero);
        expect(interruptions, 1);
        expect(tts.busy, isFalse);
        if (alreadyDone) {
          expect(messages, ['第一条', '等等']);
        } else {
          expect(controller.phase, VoiceConversationPhase.listening);
          expect(asr.text, '等等');
        }
      },
    );
  }

  test('playback stops before a slow recognizer promotion completes', () async {
    tts.automatic = true;
    recognizer = DashScopeAsrOptions(apiKey: 'fixture');
    await controller.start();
    asr.text = '第一条';
    asr.listening = false;
    asr.notifyListeners();
    await Future<void>.delayed(Duration.zero);
    tts.busy = true;
    asr.promotionGate = Completer<void>();
    final interrupted = controller.interrupt();
    await Future<void>.delayed(Duration.zero);
    expect(tts.busy, isFalse);
    expect(controller.phase, VoiceConversationPhase.interrupting);
    asr.promotionGate!.complete();
    await interrupted;
    expect(controller.phase, VoiceConversationPhase.listening);
  });
}

class _Recognizer extends ChangeNotifier implements AsrProvider {
  @override
  Future<bool> requestVoicePermission(AsrServiceOptions? options) async => true;
  @override
  bool get isStandby => standby;
  @override
  bool get isVoiceDetected => voiceDetected ?? (level >= 0.08);
  bool? voiceDetected;
  bool standby = false;
  int promotions = 0;
  Completer<void>? promotionGate;
  @override
  Future<void> activateStandby({
    bool discardBufferedAudio = false,
    String ignoredTranscriptPrefix = '',
  }) async {
    promotions++;
    await promotionGate?.future;
    standby = false;
    if (discardBufferedAudio) {
      text = '';
    } else if (ignoredTranscriptPrefix.isNotEmpty &&
        text.startsWith(ignoredTranscriptPrefix)) {
      text = text.substring(ignoredTranscriptPrefix.length).trim();
    }
  }

  double level = 0;
  bool listening = false;
  String text = '';
  bool finalTranscript = false;
  @override
  bool get isTranscriptFinal => finalTranscript;
  int starts = 0;
  Duration? silenceTimeout;
  int finishes = 0;
  Completer<String>? finishGate;
  Completer<void>? cancelGate;
  bool failCancel = false;
  @override
  bool get isActive => listening;
  @override
  bool get isListening => listening;
  @override
  String get transcript => text;
  @override
  String? get error => null;
  @override
  double get soundLevel => level;
  @override
  bool canUse(AsrServiceOptions? options) => options != null;
  @override
  Future<void> start(
    AsrServiceOptions? options, {
    bool voiceConversation = false,
    bool standby = false,
    Duration? silenceTimeout,
  }) async {
    starts++;
    this.silenceTimeout = silenceTimeout;
    this.standby = standby;
    text = '';
    finalTranscript = false;
    listening = true;
  }

  @override
  Future<String> finish() async {
    finishes++;
    listening = false;
    return finishGate?.future ?? Future.value(text);
  }

  @override
  Future<void> cancel() async {
    listening = false;
    await cancelGate?.future;
    if (failCancel) throw StateError('microphone disconnected');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Speech extends ChangeNotifier implements TtsProvider {
  final List<String> played = [];
  final List<String> playedMessageIds = [];
  @override
  Future<void> enqueueSpeech(
    String messageId,
    String content, {
    bool complete = false,
  }) async {
    played.add(content);
    playedMessageIds.add(messageId);
    busy = true;
  }

  int preambles = 0;
  bool startedReply = false;
  Completer<void>? replyGate;
  @override
  bool get hasStartedVoiceReply => startedReply;
  @override
  Future<void> beginVoiceReply() async {
    startedReply = false;
    await replyGate?.future;
  }

  @override
  Future<void> speakVoicePreamble(String text) async {
    preambles++;
    startedReply = true;
  }

  Completer<void>? backgroundReady;
  @override
  Future<void> startVoiceConversationBackground() async {
    await backgroundReady?.future;
  }

  bool automatic = false;
  bool failStop = false;
  final routes = <bool>[];
  String words = '';
  @override
  String get spokenText => words;
  @override
  bool get supportsVoiceBargeIn => automatic;
  @override
  Future<void> setVoiceConversation(bool enabled) async {
    routes.add(enabled);
    voiceConversationActive = enabled;
  }

  int stops = 0;
  bool busy = false;
  @override
  bool get isSpeaking => busy;
  Completer<void>? gate;
  @override
  bool voiceConversationActive = false;
  @override
  bool get isAvailable => true;
  @override
  String? get error => null;
  @override
  bool get hasPendingSpeech => busy;
  @override
  Future<void> stop() async {
    stops++;
    await gate?.future;
    if (failStop) throw StateError('playback disconnected');
    busy = false;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
