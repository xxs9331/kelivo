import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/voice/omni_call_profile.dart';
import 'package:Kelivo/core/services/asr/asr_service_options.dart';
import 'package:Kelivo/core/database/business_settings_router.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:Kelivo/features/home/utils/model_display_helper.dart';
import '../../support/business_test_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const key = 'voice_auto_submit_pause_ms_v1';
  test(
    'Omni configuration is device-local and only addresses official workspaces',
    () async {
      final harness = await createBusinessTestHarness();
      final settings = SettingsProvider(harness.preferences);
      await settings.loaded;
      const profile = OmniCallProfile(
        workspaceId: 'ws-test',
        region: 'cn-beijing',
        apiKey: 'fixture',
      );
      await settings.saveOmniCallProfile(profile);
      final stored = (await settings.resolveOmniCallProfile()).profile;
      expect(
        stored?.endpoint.toString(),
        'wss://ws-test.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime?model=qwen3.8-omni-flash-realtime',
      );
      expect(stored?.apiKey, 'fixture');
      expect(
        BusinessKeyRegistry.classify(OmniCallProfile.preferenceKey),
        BusinessKeyDisposition.localOnly,
      );
      expect(harness.preferences.get(OmniCallProfile.preferenceKey), isNull);
      const invalid = OmniCallProfile(
        workspaceId: 'evil.tld/',
        region: 'cn-beijing',
        apiKey: 'fixture',
      );
      expect(() => invalid.endpoint, throwsFormatException);
      await expectLater(
        settings.saveOmniCallProfile(invalid),
        throwsFormatException,
      );
      await settings.saveOmniCallProfile(null);
      expect((await settings.resolveOmniCallProfile()).profile, isNull);
    },
  );

  test(
    'Omni reuses the selected account across key changes, including old generic endpoints',
    () async {
      final harness = await createBusinessTestHarness();
      final settings = SettingsProvider(harness.preferences);
      await settings.loaded;
      QwenAudioAsrOptions asr(String key, {String workspace = ''}) =>
          QwenAudioAsrOptions(id: 'voice', apiKey: key, workspaceId: workspace);
      await settings.setAsrServices([asr('first')]);
      final initial = await settings.resolveOmniCallProfile();
      expect(initial.sourceId, 'asr/voice');
      expect(initial.profile?.apiKey, 'first');
      expect(initial.profile?.valid, isFalse);

      const completed = OmniCallProfile(
        workspaceId: 'ws-old',
        region: 'cn-beijing',
        apiKey: 'first',
      );
      await settings.saveOmniCallProfile(completed, sourceId: initial.sourceId);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getStringList(OmniCallProfile.preferenceKey),
        isNot(contains('first')),
      );
      await settings.setAsrServices([asr('replacement')]);
      final linked = (await settings.resolveOmniCallProfile()).profile!;
      expect((linked.workspaceId, linked.apiKey), ('ws-old', 'replacement'));
      await settings.setAsrServices([asr('replacement', workspace: 'ws-new')]);
      expect(
        (await settings.resolveOmniCallProfile()).profile?.workspaceId,
        'ws-new',
      );
      await settings.saveOmniCallProfile(completed);
      expect(
        (await settings.resolveOmniCallProfile()).profile?.apiKey,
        'first',
      );
      await settings.saveOmniCallProfile(null);
      expect(
        (await settings.resolveOmniCallProfile()).profile?.apiKey,
        'replacement',
      );
    },
  );

  test(
    'asks which account to use when a paid voice service and a subscription coexist',
    () async {
      final harness = await createBusinessTestHarness();
      final settings = SettingsProvider(harness.preferences);
      await settings.loaded;
      await settings.setAsrServices([
        QwenAudioAsrOptions(
          id: 'metered',
          apiKey: 'metered-key',
          workspaceId: 'ws-m',
        ),
        QwenAudioAsrOptions(id: 'plan', apiKey: 'sk-sp-fixture'),
      ]);
      await settings.setSelectedAsrServiceId('metered');
      final choices = await settings.resolveOmniCallProfile();
      expect(choices.profile, isNull);
      final plan = choices.sources['asr/plan']!.profile;
      expect(plan.modelId, OmniCallProfile.tokenPlanModel);
      await settings.saveOmniCallProfile(plan, sourceId: 'asr/plan');
      expect(
        (await settings.resolveOmniCallProfile()).profile?.endpoint.host,
        'token-plan.cn-beijing.maas.aliyuncs.com',
      );
    },
  );

  test('call phone control is off by default and stays device-local', () async {
    const phoneKey = 'voice_phone_control_enabled_v1';
    final harness = await createBusinessTestHarness();
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    expect(settings.voicePhoneControlEnabled, isFalse);
    expect(
      BusinessKeyRegistry.classify(phoneKey),
      BusinessKeyDisposition.localOnly,
    );
    await settings.setVoicePhoneControlEnabled(true);
    expect(settings.copyWith().voicePhoneControlEnabled, isTrue);
    final restored = SettingsProvider(harness.preferences);
    await restored.loaded;
    expect(restored.voicePhoneControlEnabled, isTrue);
    await restored.setVoicePhoneControlEnabled(false);
    final local = await SharedPreferences.getInstance();
    expect(local.get(phoneKey), isFalse);
    expect(harness.preferences.get(phoneKey), isNull);
  });
  test(
    'voice roles save provider separately, inherit and clear independently',
    () async {
      final harness = await createBusinessTestHarness();
      final settings = SettingsProvider(harness.preferences);
      await settings.loaded;
      await settings.setCurrentModel('chat', 'ordinary');
      expect(resolveVoiceModel(settings).providerKey, 'chat');
      for (final key in [
        'voice_conversation_model_v1',
        'voice_thinking_model_v1',
      ]) {
        expect(
          BusinessKeyRegistry.classify(key),
          BusinessKeyDisposition.preference,
        );
      }
      await settings.setVoiceModel(
        thinking: false,
        providerKey: 'direct',
        modelId: 'deepseek-flash',
      );
      expect(resolveVoiceModel(settings, thinking: true).providerKey, 'direct');
      await settings.setVoiceModel(
        thinking: true,
        providerKey: 'relay',
        modelId: 'deepseek-flash',
      );
      final restored = SettingsProvider(harness.preferences);
      await restored.loaded;
      expect(resolveVoiceModel(restored).providerKey, 'direct');
      expect(resolveVoiceModel(restored, thinking: true).providerKey, 'relay');
      expect(resolveChatModel(restored).providerKey, 'chat');
      expect(
        settings.copyWith().voiceThinkingModel,
        restored.voiceThinkingModel,
      );
      await settings.clearSelectionsForModel('direct', 'unrelated');
      expect(settings.voiceConversationModel, isNotNull);
      await settings.clearSelectionsForModel('direct', 'deepseek-flash');
      expect(resolveVoiceModel(settings).providerKey, 'chat');
      expect(resolveVoiceModel(settings, thinking: true).providerKey, 'relay');
      await settings.clearSelectionsForProvider('relay');
      expect(resolveVoiceModel(settings, thinking: true).providerKey, 'chat');
      expect(harness.preferences.get('voice_thinking_model_v1'), isNull);
      await settings.setVoiceModel(
        thinking: false,
        providerKey: 'direct',
        modelId: 'custom::flash',
      );
      final reloaded = SettingsProvider(harness.preferences);
      await reloaded.loaded;
      expect(reloaded.voiceConversationModel?.modelId, 'custom::flash');
      await settings.setVoiceModel(thinking: false);
      expect(settings.voiceConversationModel, isNull);
    },
  );
  for (final value in <Object>['bad', '::flash', 'direct::', 123]) {
    test('invalid voice model $value inherits safely', () async {
      final harness = await createBusinessTestHarness(
        initial: {'voice_conversation_model_v1': value},
      );
      final settings = SettingsProvider(harness.preferences);
      await settings.loaded;
      expect(settings.voiceConversationModel, isNull);
    });
  }
  test('pause setting is registered, saved, reloaded and copied', () async {
    final harness = await createBusinessTestHarness();
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;
    expect(settings.voiceAutoSubmitPauseMs, 800);
    expect(
      BusinessKeyRegistry.classify(key),
      BusinessKeyDisposition.preference,
    );
    await settings.setVoiceAutoSubmitPauseMs(2300);
    expect(harness.preferences.getInt(key), 2300);
    expect(settings.copyWith().voiceAutoSubmitPauseMs, 2300);
    final restored = SettingsProvider(harness.preferences);
    await restored.loaded;
    expect(restored.voiceAutoSubmitPauseMs, 2300);
    await settings.setVoiceAutoSubmitPauseMs(-1);
    expect(settings.voiceAutoSubmitPauseMs, 500);
    await settings.setVoiceAutoSubmitPauseMs(60000);
    expect(settings.voiceAutoSubmitPauseMs, 5000);
  });
  for (final entry in <Object, int>{'bad': 800, -1: 500, 60000: 5000}.entries) {
    test('restored pause ${entry.key} is safe', () async {
      final harness = await createBusinessTestHarness(
        initial: {key: entry.key},
      );
      final settings = SettingsProvider(harness.preferences);
      await settings.loaded;
      expect(settings.voiceAutoSubmitPauseMs, entry.value);
    });
  }
}
