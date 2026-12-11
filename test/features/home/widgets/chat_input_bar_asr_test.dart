import '../../../support/business_test_harness.dart';

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';

import 'package:Kelivo/core/models/chat_input_data.dart';
import 'package:Kelivo/core/providers/asr_provider.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/providers/tts_provider.dart';
import 'package:Kelivo/core/services/asr/asr_audio_capture.dart';
import 'package:Kelivo/core/services/asr/asr_service_options.dart';
import 'package:Kelivo/core/services/asr/system_asr_service.dart';
import 'package:Kelivo/core/services/screen_wakelock.dart';
import 'package:Kelivo/features/home/widgets/voice_conversation_view.dart';
import 'package:Kelivo/features/home/services/voice_call_runtime.dart';
import 'package:Kelivo/features/home/services/tool_approval_service.dart';
import 'package:Kelivo/features/home/services/local_tools_service.dart';
import 'package:Kelivo/features/home/widgets/chat_input_bar.dart';
import 'package:Kelivo/l10n/app_localizations.dart';

void main() {
  Widget harness({
    required SettingsProvider settings,
    required AsrProvider asr,
    TtsProvider? tts,
    required TextEditingController controller,
    ChatInputBarController? mediaController,
    String? modelId,
    Future<ChatInputSubmissionResult> Function(ChatInputData)? onSend,
    String? conversationId,
    VoiceCallRuntime? runtime,
    ToolApprovalService? approvals,
    AssistantProvider? assistants,
  }) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: settings),
        if (runtime != null) ChangeNotifierProvider.value(value: runtime),
        if (approvals != null) ChangeNotifierProvider.value(value: approvals),
        ChangeNotifierProvider.value(
          value:
              assistants ??
              AssistantProvider(preferences: createBusinessTestPreferences()),
        ),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ChatInputBar(
            conversationId: conversationId,
            controller: controller,
            mediaController: mediaController,
            asrProvider: asr,
            ttsProvider: tts,
            chatModelProviderKey: modelId == null ? null : 'Gemini',
            chatModelId: modelId,
            onSend: onSend ?? (_) async => ChatInputSubmissionResult.rejected,
          ),
        ),
      ),
    );
  }

  testWidgets('call surface taps keep the bottom hangup target separate', (
    tester,
  ) async {
    var interrupts = 0;
    var stops = 0;
    var settings = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: VoiceCallScreen(
          onInterrupt: () => interrupts++,
          onStop: () => stops++,
          onSettings: () => settings++,
          children: const [Expanded(child: Center(child: Text('caption')))],
        ),
      ),
    );
    await tester.tap(find.text('caption'));
    await tester.tapAt(const Offset(18, 120));
    final stop = find.byTooltip('End voice conversation');
    final r = tester.getRect(stop);
    await tester.tapAt(Offset(r.right + 12, r.center.dy));
    expect(stops, 0);
    expect(interrupts, 2);
    await tester.tap(find.byType(IconButton).first);
    expect(settings, 1);
    await tester.tap(stop);
    expect(interrupts, 2);
    expect(stops, 1);
  });

  testWidgets('microphone is hidden until the user adds an ASR service', (
    tester,
  ) async {
    final settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    final asr = AsrProvider();
    final controller = TextEditingController();
    addTearDown(asr.dispose);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      harness(settings: settings, asr: asr, controller: controller),
    );
    await tester.pump();

    expect(find.byTooltip('Voice input'), findsNothing);
  });

  testWidgets(
    'voice conversation shows its controls and sends final ASR through the composer',
    (tester) async {
      ScreenWakelock.debugReset(platformApply: (_) {});
      addTearDown(ScreenWakelock.debugReset);
      final settings = SettingsProvider(createBusinessTestPreferences());
      await settings.loaded;
      await settings.setAsrServices([SystemAsrOptions(id: 'system-test')]);
      final backend = _FakeSystemBackend();
      final asr = AsrProvider(
        systemService: SystemAsrService(backend: backend),
      );
      final tts = _VoiceTts();
      final controller = TextEditingController();
      final sent = <String>[];
      addTearDown(asr.dispose);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        harness(
          settings: settings,
          asr: asr,
          tts: tts,
          controller: controller,
          onSend: (data) async {
            sent.add(data.text);
            tts.busy = true;
            return ChatInputSubmissionResult.sent;
          },
        ),
      );
      await tester.tap(find.byTooltip('Voice conversation'));
      await tester.pump();
      expect(asr.isActive, isFalse);
      expect(find.text('Hold to talk'), findsWidgets);
      await tester.tap(find.text('Always on'));
      await tester.pump();
      expect(find.text('Listening… Pause to send'), findsOneWidget);
      expect(find.byType(VoiceConversationView), findsOneWidget);
      expect(ScreenWakelock.debugHeld, isTrue);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(asr.isListening, isTrue);
      expect(tts.voiceConversationActive, isTrue);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(find.byTooltip('Voice input'), findsNothing);
      backend.emitTranscript('你好', true);
      backend._onStatus?.call('done');
      await tester.pump();
      await tester.pump();
      expect(sent, ['你好']);
      expect(find.text('Speaking…'), findsOneWidget);
      expect(controller.text, isEmpty);
      expect(asr.isActive, isFalse);
      expect(find.text('Interrupt and speak'), findsOneWidget);
      await tester.tap(find.text('Speaking…'));
      await tester.pump();
      expect(find.byType(VoiceConversationView), findsOneWidget);
      expect(find.text('Speaking…'), findsNothing);
      await tester.ensureVisible(find.byTooltip('End voice conversation'));
      await tester.tap(find.byTooltip('End voice conversation'));
      await tester.pumpAndSettle();
      expect(tts.voiceConversationActive, isFalse);
      expect(ScreenWakelock.debugHeld, isFalse);
      expect(find.byType(VoiceConversationView), findsNothing);
      expect(find.byTooltip('Voice conversation'), findsOneWidget);
    },
  );

  testWidgets('call microphone captures on hold and sends on release', (
    tester,
  ) async {
    ScreenWakelock.debugReset(platformApply: (_) {});
    addTearDown(ScreenWakelock.debugReset);
    final settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    await settings.setAsrServices([SystemAsrOptions(id: 'system-test')]);
    final backend = _FakeSystemBackend();
    final asr = AsrProvider(systemService: SystemAsrService(backend: backend));
    final tts = _VoiceTts();
    final controller = TextEditingController();
    final sent = <String>[];
    addTearDown(asr.dispose);
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      harness(
        settings: settings,
        asr: asr,
        tts: tts,
        controller: controller,
        onSend: (data) async {
          sent.add(data.text);
          expect(data.voiceConversation, isTrue);
          tts.busy = true;
          return ChatInputSubmissionResult.sent;
        },
      ),
    );
    await tester.tap(find.byTooltip('Voice conversation'));
    await tester.pump();
    expect(asr.isActive, isFalse);
    final hold = find.byKey(const ValueKey('voice-hold-to-talk'));
    await tester.ensureVisible(hold);
    final finger = await tester.startGesture(tester.getCenter(hold));
    await tester.pump();
    expect(asr.isListening, isTrue);
    backend.emitTranscript('第一句', true);
    backend._onStatus?.call('done');
    await tester.pump();
    expect(sent, isEmpty);
    await finger.up();
    await tester.pump();
    await tester.pump();
    expect(sent, ['第一句']);
    expect(asr.isActive, isFalse);
    expect(find.text('Speaking…'), findsOneWidget);
    await tester.ensureVisible(find.byTooltip('End voice conversation'));
    await tester.tap(find.byTooltip('End voice conversation'));
    await tester.pumpAndSettle();
    expect(find.byType(VoiceConversationView), findsNothing);
  });

  testWidgets(
    'mobile call keeps controls visible and saves pause in settings',
    (tester) async {
      tester.view.physicalSize = const Size(360, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      ScreenWakelock.debugReset(platformApply: (_) {});
      addTearDown(ScreenWakelock.debugReset);
      final previewFont = Platform.environment['KELIVO_PREVIEW_FONT'];
      if (previewFont != null) {
        await tester.runAsync(() async {
          await (FontLoader('Roboto')..addFont(
                Future.value(
                  ByteData.sublistView(await File(previewFont).readAsBytes()),
                ),
              ))
              .load();
          await (FontLoader('packages/lucide_icons_flutter/Lucide')..addFont(
                rootBundle.load(
                  'packages/lucide_icons_flutter/assets/lucide.ttf',
                ),
              ))
              .load();
        });
      }
      final preferences = createBusinessTestPreferences();
      final settings = SettingsProvider(preferences);
      await settings.loaded;
      for (final id in ['Direct', 'Relay']) {
        await settings.setProviderConfig(
          id,
          ProviderConfig(
            id: id,
            name: id,
            enabled: true,
            apiKey: 'fixture',
            baseUrl: 'https://example.com/v1',
            models: ['deepseek-flash'],
            modelOverrides: {
              'deepseek-flash': {'name': '$id Flash'},
            },
          ),
        );
      }
      await settings.setVoiceModel(
        thinking: false,
        providerKey: 'Direct',
        modelId: 'deepseek-flash',
      );
      await settings.setVoiceModel(
        thinking: true,
        providerKey: 'Relay',
        modelId: 'deepseek-flash',
      );
      await settings.setAsrServices([SystemAsrOptions(id: 'system-test')]);
      final asr = AsrProvider(
        systemService: SystemAsrService(backend: _FakeSystemBackend()),
      );
      final tts = _VoiceTts();
      final controller = TextEditingController();
      addTearDown(asr.dispose);
      addTearDown(controller.dispose);
      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundaryKey,
          child: harness(
            settings: settings,
            asr: asr,
            tts: tts,
            controller: controller,
          ),
        ),
      );
      await tester.tap(find.byTooltip('Voice conversation'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        tester.getRect(find.byTooltip('End voice conversation')).bottom,
        lessThanOrEqualTo(720),
      );
      expect(
        tester.getRect(find.byKey(const ValueKey('voice-hold-to-talk'))).bottom,
        lessThanOrEqualTo(720),
      );
      expect(find.byType(Slider), findsNothing);
      expect(tester.takeException(), isNull, reason: 'initial call layout');
      final previewDirectory = Platform.environment['KELIVO_PREVIEW_DIR'];
      if (previewDirectory != null) {
        await tester.runAsync(() async {
          final boundary =
              boundaryKey.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          final screenshot = await boundary.toImage();
          final png = await screenshot.toByteData(
            format: ui.ImageByteFormat.png,
          );
          await File(
            '$previewDirectory/voice-call.png',
          ).writeAsBytes(png!.buffer.asUint8List());
          screenshot.dispose();
        });
      }
      await tester.tap(find.byTooltip('Call settings'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Pause before sending: 0.8 s'), findsOneWidget);
      expect(find.text('Direct / Direct Flash'), findsOneWidget);
      expect(find.text('Relay / Relay Flash'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('voice-fast-model')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(find.byType(TextField).last, 'Relay');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Relay Flash').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(settings.voiceConversationModel?.providerKey, 'Relay');
      expect(settings.voiceThinkingModel?.providerKey, 'Relay');
      await tester.tap(find.byKey(const ValueKey('voice-fast-model')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.drag(
        find.byKey(const ValueKey('model-selector-list')),
        const Offset(0, 600),
      );
      await tester.pump(const Duration(milliseconds: 600));
      await tester.ensureVisible(find.text('Follow current chat').last);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Follow current chat').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(settings.voiceConversationModel, isNull);
      expect(settings.voiceThinkingModel?.providerKey, 'Relay');
      final slider = find.byKey(const ValueKey('voice-auto-submit-pause'));
      await tester.drag(slider, const Offset(90, 0));
      await tester.pump();
      final selectedPause = settings.voiceAutoSubmitPauseMs;
      expect(selectedPause, greaterThan(1400));
      final restored = SettingsProvider(preferences);
      await restored.loaded;
      expect(restored.voiceAutoSubmitPauseMs, selectedPause);
      expect(tester.takeException(), isNull, reason: 'call settings layout');
      tts.voiceConversationActive = false;
      tts.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.byType(VoiceConversationView), findsNothing);
      expect(find.byType(Slider), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('call phone switch requires consent and can be turned off', (
    tester,
  ) async {
    tester.binding.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(
      tester.binding.platformDispatcher.clearAccessibilityFeaturesTestValue,
    );
    ScreenWakelock.debugReset(platformApply: (_) {});
    addTearDown(ScreenWakelock.debugReset);
    final settings = SettingsProvider(createBusinessTestPreferences());
    final assistants = AssistantProvider(
      preferences: createBusinessTestPreferences(),
    );
    await Future.wait([settings.loaded, assistants.loaded]);
    await assistants.setCurrentAssistant(
      await assistants.addAssistant(name: 'Phone'),
    );
    await settings.setAsrServices([SystemAsrOptions(id: 'system-test')]);
    final asr = AsrProvider(
      systemService: SystemAsrService(backend: _FakeSystemBackend()),
    );
    final tts = _VoiceTts();
    final controller = TextEditingController();
    addTearDown(asr.dispose);
    addTearDown(controller.dispose);
    const channel = MethodChannel('app.device_tools');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => {'enabled': true, 'connected': true},
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      harness(
        settings: settings,
        asr: asr,
        tts: tts,
        controller: controller,
        assistants: assistants,
      ),
    );
    await tester.tap(find.byTooltip('Voice conversation'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byTooltip('Call settings'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final toggle = find.byKey(const ValueKey('voice-phone-control'));
    expect(
      tester
          .widget<VoiceConversationView>(find.byType(VoiceConversationView))
          .assistant
          ?.id,
      assistants.currentAssistantId,
    );
    await tester.ensureVisible(toggle);
    await tester.pump();
    expect(settings.voicePhoneControlEnabled, isFalse);
    await tester.tap(find.text('Control phone during calls'));
    await tester.pumpAndSettle();
    expect(settings.voicePhoneControlEnabled, isFalse);
    final consent = find.text('Allow this assistant to use phone control');
    await tester.scrollUntilVisible(consent, 250);
    await tester.pumpAndSettle();
    await tester.tap(consent);
    await tester.pumpAndSettle();
    expect(settings.voicePhoneControlEnabled, isTrue);
    expect(
      assistants.currentAssistant!.localToolIds,
      contains(LocalToolNames.phoneControl),
    );
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(settings.voicePhoneControlEnabled, isFalse);
    expect(
      assistants.currentAssistant!.localToolIds,
      contains(LocalToolNames.phoneControl),
      reason: 'Text mode permission is preserved',
    );
    tts.voiceConversationActive = false;
    tts.notifyListeners();
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('system ASR replaces partials from a stable draft base', (
    tester,
  ) async {
    final settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    final option = SystemAsrOptions(id: 'system-test');
    await settings.setAsrServices(<AsrServiceOptions>[option]);
    final backend = _FakeSystemBackend();
    final asr = AsrProvider(systemService: SystemAsrService(backend: backend));
    final controller = TextEditingController(text: 'draft');
    addTearDown(asr.dispose);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      harness(settings: settings, asr: asr, controller: controller),
    );
    await tester.tap(find.byTooltip('Voice input'));
    await tester.pump();

    backend.emitTranscript('hello', false);
    await tester.pump();
    expect(controller.text, 'draft hello');
    backend.emitTranscript('hello world', false);
    await tester.pump();
    expect(controller.text, 'draft hello world');

    await tester.tap(find.byTooltip('Stop and transcribe to input'));
    await tester.pumpAndSettle();
    expect(controller.text, 'draft hello world');
    expect(find.byTooltip('Voice input'), findsOneWidget);
  });

  testWidgets(
    'call shows and approves its own backend permission while keeping other chats hidden',
    (tester) async {
      final settings = SettingsProvider(createBusinessTestPreferences());
      await settings.loaded;
      await settings.setAsrServices([SystemAsrOptions(id: 'system-test')]);
      final asr = AsrProvider(
        systemService: SystemAsrService(backend: _FakeSystemBackend()),
      );
      final tts = _VoiceTts();
      final composer = TextEditingController();
      final runtime = VoiceCallRuntime(cancelRequest: (_) {});
      final approvals = ToolApprovalService();
      addTearDown(asr.dispose);
      addTearDown(composer.dispose);
      await tester.pumpWidget(
        harness(
          settings: settings,
          asr: asr,
          tts: tts,
          controller: composer,
          runtime: runtime,
          approvals: approvals,
          conversationId: 'chat',
        ),
      );
      await tester.tap(find.byTooltip('Voice conversation'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      approvals.requestApproval(
        toolCallId: 'voice-backend-other:call-1',
        toolName: 'other-chat-tool',
        arguments: {},
        conversationId: 'other-chat',
      );
      final result = approvals.requestApproval(
        toolCallId: 'voice-backend-current:call-1',
        toolName: 'workspace_shell',
        arguments: {'command': 'fixture action'},
        conversationId: 'chat',
      );
      await tester.pump();
      expect(find.text('workspace_shell'), findsOneWidget);
      expect(find.text('other-chat-tool'), findsNothing);
      expect(find.textContaining('fixture action'), findsOneWidget);
      await tester.ensureVisible(find.text('Allow'));
      await tester.tap(find.text('Allow'));
      await tester.pump();
      expect((await result).approved, isTrue);
      expect(approvals.pendingRequests.single.conversationId, 'other-chat');
      tts.voiceConversationActive = false;
      tts.notifyListeners();
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
      approvals.dispose();
      runtime.dispose();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('cancelling ASR restores the exact original editing value', (
    tester,
  ) async {
    final settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    final option = SystemAsrOptions(id: 'system-test');
    await settings.setAsrServices(<AsrServiceOptions>[option]);
    final backend = _FakeSystemBackend();
    final asr = AsrProvider(systemService: SystemAsrService(backend: backend));
    final controller = TextEditingController(text: '保留内容')
      ..selection = const TextSelection(baseOffset: 1, extentOffset: 3);
    final original = controller.value;
    addTearDown(asr.dispose);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      harness(settings: settings, asr: asr, controller: controller),
    );
    await tester.tap(find.byTooltip('Voice input'));
    await tester.pump();
    backend.emitTranscript('临时识别', false);
    await tester.pump();

    await tester.tap(find.byTooltip('Discard recording'));
    await tester.pumpAndSettle();
    expect(controller.value, original);
  });

  testWidgets('voice waveform advances on a steady 60 ms sampling clock', (
    tester,
  ) async {
    final settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    final option = SystemAsrOptions(id: 'system-test');
    await settings.setAsrServices(<AsrServiceOptions>[option]);
    final backend = _FakeSystemBackend();
    final asr = AsrProvider(systemService: SystemAsrService(backend: backend));
    final controller = TextEditingController();
    addTearDown(asr.dispose);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      harness(settings: settings, asr: asr, controller: controller),
    );
    await tester.tap(find.byTooltip('Voice input'));
    await tester.pump();
    backend.emitSoundLevel(-12);
    await tester.pump();

    dynamic waveform = tester.widget(
      find.byKey(const ValueKey('voice-waveform')),
    );
    expect(waveform.levels, isEmpty);
    await tester.pump(const Duration(milliseconds: 65));
    waveform = tester.widget(find.byKey(const ValueKey('voice-waveform')));
    final firstCount = (waveform.levels as List<double>).length;
    expect(firstCount, greaterThan(0));
    final waveformPaint = find.descendant(
      of: find.byKey(const ValueKey('voice-waveform')),
      matching: find.byType(CustomPaint),
    );
    expect(waveformPaint, findsOneWidget);
    expect(tester.getSize(waveformPaint).width, greaterThan(0));
    expect(tester.getSize(waveformPaint).height, 32);

    await tester.pump(const Duration(milliseconds: 180));
    waveform = tester.widget(find.byKey(const ValueKey('voice-waveform')));
    expect((waveform.levels as List<double>).length, greaterThan(firstCount));

    await tester.tap(find.byTooltip('Discard recording'));
    await tester.pumpAndSettle();
  });

  testWidgets('local transcription shows a custom recognizing indicator', (
    tester,
  ) async {
    final settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    final option = SherpaOnnxAsrOptions(
      id: 'local-test',
      modelId: 'local-model',
    );
    await settings.setAsrServices(<AsrServiceOptions>[option]);
    final capture = _FakeAudioCapture();
    final transcription = Completer<String>();
    var transcriptionCalls = 0;
    final asr = AsrProvider(
      audioCaptureFactory: () => capture,
      localModelInstalledChecker: (_) async => true,
      localTranscriber: (_, _) {
        transcriptionCalls++;
        return transcription.future;
      },
    );
    await asr.refreshAvailability(option);
    final controller = TextEditingController();
    addTearDown(asr.dispose);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      harness(settings: settings, asr: asr, controller: controller),
    );
    await tester.tap(find.byTooltip('Voice input'));
    await tester.pump();
    capture.add(_pcm16(6000));
    await tester.pump(const Duration(milliseconds: 65));

    expect(asr.soundLevel, greaterThan(0));
    final dynamic localWaveform = tester.widget(
      find.byKey(const ValueKey('voice-waveform')),
    );
    expect((localWaveform.levels as List<double>).last, greaterThan(0));
    final localWaveformPaint = find.descendant(
      of: find.byKey(const ValueKey('voice-waveform')),
      matching: find.byType(CustomPaint),
    );
    expect(tester.getSize(localWaveformPaint).width, greaterThan(0));
    expect(tester.getSize(localWaveformPaint).height, 32);

    await tester.tap(find.byTooltip('Stop and transcribe to input'));
    await tester.pump();

    expect(
      find.byKey(const ValueKey('voice-transcribing-indicator')),
      findsOneWidget,
    );
    expect(find.text('Recognizing…'), findsOneWidget);
    expect(transcriptionCalls, 1);

    await tester.tap(find.byTooltip('Stop and transcribe to input'));
    await tester.pump();
    expect(transcriptionCalls, 1);

    transcription.complete('local result');
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    for (var attempt = 0; attempt < 10 && controller.text.isEmpty; attempt++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.pump(const Duration(milliseconds: 200));

    expect(controller.text, 'local result');
    expect(
      find.byKey(const ValueKey('voice-transcribing-indicator')),
      findsNothing,
    );
  });

  _audioRecordingTests(harness);
}

void _audioRecordingTests(
  Widget Function({
    required SettingsProvider settings,
    required AsrProvider asr,
    required TextEditingController controller,
    ChatInputBarController? mediaController,
    String? modelId,
    Future<ChatInputSubmissionResult> Function(ChatInputData)? onSend,
    String? conversationId,
  })
  harness,
) {
  late Directory tempDir;
  late PathProviderPlatform previousPathProvider;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('kelivo_voice_audio_');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempDir.path);
  });

  tearDown(() async {
    PathProviderPlatform.instance = previousPathProvider;
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  Future<List<DocumentAttachment>> waitForDocuments(
    WidgetTester tester,
    ChatInputBarController media,
  ) async {
    // File writes need real async time; allow for a loaded test machine.
    for (var attempt = 0; attempt < 500; attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      final docs = media.snapshotInput('').documents;
      if (docs.isNotEmpty) return docs;
    }
    return const [];
  }

  testWidgets('audio models get a recording microphone without ASR', (
    tester,
  ) async {
    final settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    final capture = _FakeAudioCapture();
    final asr = AsrProvider(audioCaptureFactory: () => capture);
    final controller = TextEditingController(text: 'draft');
    final media = ChatInputBarController();
    addTearDown(asr.dispose);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      harness(
        settings: settings,
        asr: asr,
        controller: controller,
        mediaController: media,
      ),
    );
    expect(find.byTooltip('Voice input'), findsNothing);

    await tester.pumpWidget(
      harness(
        settings: settings,
        asr: asr,
        controller: controller,
        mediaController: media,
        modelId: 'gemini-2.5-flash',
      ),
    );
    await tester.tap(find.byTooltip('Voice input'));
    await tester.pump();
    expect(asr.isListening, isTrue);
    expect(capture._controller.hasListener, isTrue);
    capture.add(Uint8List(16000));
    await tester.pump();

    expect(find.byTooltip('Send recording'), findsOneWidget);
    await tester.tap(find.byTooltip('Stop and attach as audio'));
    final docs = await waitForDocuments(tester, media);

    expect(
      docs,
      hasLength(1),
      reason: 'state=${asr.state}, error=${asr.error}',
    );
    expect(docs.single.mime, 'audio/wav');
    expect(docs.single.fileName, startsWith('voice_'));
    expect(File(docs.single.path).lengthSync(), 44 + 16000);
    expect(controller.text, 'draft');
  });

  testWidgets('ASR recordings can end as audio and keep the draft text', (
    tester,
  ) async {
    final settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    final option = SherpaOnnxAsrOptions(
      id: 'local-test',
      modelId: 'local-model',
    );
    await settings.setAsrServices(<AsrServiceOptions>[option]);
    final capture = _FakeAudioCapture();
    var transcriptionCalls = 0;
    final asr = AsrProvider(
      audioCaptureFactory: () => capture,
      localModelInstalledChecker: (_) async => true,
      localTranscriber: (_, _) async {
        transcriptionCalls++;
        return 'unused';
      },
    );
    await asr.refreshAvailability(option);
    final controller = TextEditingController(text: 'draft');
    final media = ChatInputBarController();
    addTearDown(asr.dispose);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      harness(
        settings: settings,
        asr: asr,
        controller: controller,
        mediaController: media,
        modelId: 'gemini-2.5-flash',
      ),
    );
    await tester.tap(find.byTooltip('Voice input'));
    await tester.pump();
    capture.add(Uint8List(16000));
    await tester.pump();

    expect(find.byTooltip('Stop and transcribe to input'), findsOneWidget);
    await tester.tap(find.byTooltip('Stop and attach as audio'));
    final docs = await waitForDocuments(tester, media);

    expect(docs.single.mime, 'audio/wav');
    expect(transcriptionCalls, 0);
    expect(controller.text, 'draft');
  });

  testWidgets('a recording cancelled while finishing is never sent', (
    tester,
  ) async {
    final settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    final capture = _FakeAudioCapture();
    final asr = AsrProvider(audioCaptureFactory: () => capture);
    final controller = TextEditingController(text: 'draft');
    final media = ChatInputBarController();
    var sends = 0;
    addTearDown(asr.dispose);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      harness(
        settings: settings,
        asr: asr,
        controller: controller,
        mediaController: media,
        modelId: 'gemini-2.5-flash',
        onSend: (_) async {
          sends++;
          return ChatInputSubmissionResult.sent;
        },
      ),
    );
    await tester.tap(find.byTooltip('Voice input'));
    await tester.pump();
    capture.add(Uint8List(16000));
    await tester.pump();

    capture.stopGate = Completer<void>();
    await tester.tap(find.byTooltip('Send recording'));
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    controller.text = 'typed after cancel';
    capture.stopGate!.complete();
    await waitForDocuments(tester, media);

    expect(sends, 0);
    expect(media.snapshotInput('').documents, isEmpty);
    expect(controller.text, 'typed after cancel');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    // Let the resume re-enable and tooltip timers run out.
    await tester.pump(const Duration(seconds: 2));
  });

  for (final asAudio in [false, true]) {
    testWidgets('switching conversation while finishing keeps the new draft '
        '(${asAudio ? 'audio' : 'text'})', (tester) async {
      final settings = SettingsProvider(createBusinessTestPreferences());
      await settings.loaded;
      final option = SherpaOnnxAsrOptions(
        id: 'local-test',
        modelId: 'local-model',
      );
      await settings.setAsrServices(<AsrServiceOptions>[option]);
      final capture = _FakeAudioCapture();
      final transcription = Completer<String>();
      final asr = AsrProvider(
        audioCaptureFactory: () => capture,
        localModelInstalledChecker: (_) async => true,
        localTranscriber: (_, _) => transcription.future,
      );
      await asr.refreshAvailability(option);
      final controller = TextEditingController(text: 'draft A');
      final media = ChatInputBarController();
      var sends = 0;
      addTearDown(asr.dispose);
      addTearDown(controller.dispose);
      Widget build(String conversationId) => harness(
        settings: settings,
        asr: asr,
        controller: controller,
        mediaController: media,
        modelId: 'gemini-2.5-flash',
        conversationId: conversationId,
        onSend: (_) async {
          sends++;
          return ChatInputSubmissionResult.sent;
        },
      );

      await tester.pumpWidget(build('A'));
      await tester.tap(find.byTooltip('Voice input'));
      await tester.pump();
      capture.add(Uint8List(16000));
      await tester.pump();

      if (asAudio) capture.stopGate = Completer<void>();
      await tester.tap(
        find.byTooltip(
          asAudio ? 'Stop and attach as audio' : 'Transcribe and send',
        ),
      );
      await tester.pump();
      await tester.pumpWidget(build('B'));
      controller.text = 'draft B';
      if (asAudio) {
        capture.stopGate!.complete();
      } else {
        transcription.complete('words from A');
      }
      await waitForDocuments(tester, media);

      expect(sends, 0);
      expect(controller.text, 'draft B');
      expect(media.snapshotInput('').documents, isEmpty);
      expect(find.byTooltip('Voice input'), findsOneWidget);
      // The abandoned finish still runs out its 2 s capture-done timeout.
      await tester.pump(const Duration(seconds: 3));
    });
  }

  testWidgets('a failed start throwing late keeps the retried recording', (
    tester,
  ) async {
    final settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    final denied = _FakeAudioCapture(permission: false)
      ..disposeGate = Completer<void>();
    final granted = _FakeAudioCapture();
    final captures = [denied, granted];
    final asr = AsrProvider(audioCaptureFactory: () => captures.removeAt(0));
    final controller = TextEditingController(text: 'draft');
    addTearDown(asr.dispose);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      harness(
        settings: settings,
        asr: asr,
        controller: controller,
        modelId: 'gemini-2.5-flash',
      ),
    );
    await tester.tap(find.byTooltip('Voice input'));
    await tester.pump();
    // The failure is published (and cleared) at once; its cleanup and the
    // start's throw are still pending.
    expect(asr.isActive, isFalse);
    await tester.tap(find.byTooltip('Voice input'));
    await tester.pump();
    expect(asr.isListening, isTrue);

    denied.disposeGate!.complete();
    await tester.pump();
    await tester.pump();

    expect(asr.isListening, isTrue);
    expect(find.byTooltip('Send recording'), findsOneWidget);
    expect(controller.text, 'draft');
    await tester.tap(find.byTooltip('Discard recording'));
    // Let the failure notice run out.
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('system ASR offers no audio option', (tester) async {
    final settings = SettingsProvider(createBusinessTestPreferences());
    await settings.loaded;
    await settings.setAsrServices(<AsrServiceOptions>[
      SystemAsrOptions(id: 'system-test'),
    ]);
    final asr = AsrProvider(
      systemService: SystemAsrService(backend: _FakeSystemBackend()),
    );
    final controller = TextEditingController();
    addTearDown(asr.dispose);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      harness(
        settings: settings,
        asr: asr,
        controller: controller,
        modelId: 'gemini-2.5-flash',
      ),
    );
    await tester.tap(find.byTooltip('Voice input'));
    await tester.pump();

    expect(find.byTooltip('Stop and transcribe to input'), findsOneWidget);
    expect(find.byTooltip('Stop and attach as audio'), findsNothing);
    await tester.tap(find.byTooltip('Discard recording'));
    await tester.pumpAndSettle();
  });
}

class _FakePathProviderPlatform extends PathProviderPlatform {
  _FakePathProviderPlatform(this.path);

  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

final class _FakeSystemBackend implements SystemAsrBackend {
  void Function(String status)? _onStatus;
  SystemAsrTranscriptCallback? _onTranscript;
  SystemAsrSoundLevelCallback? _onSoundLevel;

  void emitTranscript(String text, bool isFinal) {
    _onTranscript?.call(text, isFinal);
  }

  void emitSoundLevel(double level) {
    _onSoundLevel?.call(level);
  }

  @override
  Future<bool> initialize({
    required SystemAsrErrorCallback onError,
    required void Function(String status) onStatus,
  }) async {
    _onStatus = onStatus;
    return true;
  }

  @override
  Future<List<SystemAsrLocale>> locales() async => const <SystemAsrLocale>[];

  @override
  Future<SystemAsrLocale?> systemLocale() async => null;

  @override
  Future<void> listen({
    required String? localeId,
    required Duration? listenFor,
    required Duration pauseFor,
    required SystemAsrTranscriptCallback onTranscript,
    required SystemAsrSoundLevelCallback onSoundLevel,
  }) async {
    _onTranscript = onTranscript;
    _onSoundLevel = onSoundLevel;
    _onStatus?.call('listening');
  }

  @override
  Future<void> stop() async {
    _onTranscript?.call('hello world', true);
    _onStatus?.call('done');
  }

  @override
  Future<void> cancel() async {
    _onStatus?.call('done');
  }
}

final class _FakeAudioCapture implements AsrAudioCapture {
  final StreamController<Uint8List> _controller =
      StreamController<Uint8List>.broadcast();
  _FakeAudioCapture({this.permission = true});

  final bool permission;
  Completer<void>? stopGate;
  Completer<void>? disposeGate;

  void add(Uint8List chunk) => _controller.add(chunk);

  @override
  Future<bool> hasPermission() async => permission;

  @override
  Future<Stream<Uint8List>> start({required int sampleRate}) async =>
      _controller.stream;

  @override
  Future<void> stop() async {
    await stopGate?.future;
    if (!_controller.isClosed) await _controller.close();
  }

  @override
  Future<void> cancel() async {
    if (!_controller.isClosed) await _controller.close();
  }

  @override
  Future<void> dispose() async {
    await disposeGate?.future;
    if (!_controller.isClosed) await _controller.close();
  }
}

Uint8List _pcm16(int value) {
  final result = Uint8List(64);
  final data = ByteData.sublistView(result);
  for (var offset = 0; offset < result.length; offset += 2) {
    data.setInt16(offset, value, Endian.little);
  }
  return result;
}

class _VoiceTts extends ChangeNotifier implements TtsProvider {
  @override
  bool get hasStartedVoiceReply => false;
  @override
  Future<void> beginVoiceReply() async {}
  @override
  Future<void> speakVoicePreamble(String text) async {}
  @override
  Future<void> startVoiceConversationBackground() async {}
  @override
  bool get supportsVoiceBargeIn => false;
  @override
  Future<void> setVoiceConversation(bool enabled) async {
    voiceConversationActive = enabled;
  }

  bool busy = false;
  @override
  bool get isSpeaking => busy;
  @override
  bool voiceConversationActive = false;
  @override
  bool get isAvailable => true;
  @override
  bool get hasPendingSpeech => busy;
  @override
  String? get error => null;
  @override
  Future<void> stop() async {
    busy = false;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
