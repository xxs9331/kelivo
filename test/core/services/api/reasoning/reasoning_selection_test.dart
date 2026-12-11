import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/models/assistant.dart';
import 'package:Kelivo/core/models/model_spec.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/reasoning/reasoning_selection.dart';
import 'package:Kelivo/core/services/api/reasoning/reasoning_dialects.dart';
import 'package:Kelivo/core/services/model_spec/model_spec_resolver.dart';

import '../../../../support/business_test_harness.dart';

ProviderConfig _config() {
  return ProviderConfig(
    id: 'OpenAI',
    enabled: true,
    name: 'OpenAI',
    apiKey: 'test-key',
    baseUrl: 'https://api.openai.com/v1',
    providerType: ProviderKind.openai,
    models: const ['custom-model'],
    modelOverrides: const {
      'custom-model': {
        'type': 'chat',
        'abilities': ['reasoning'],
        'reasoning': {'defaultLevel': 'high'},
      },
    },
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('selectReasoningRequest', () {
    test(
      'voice frontend stays fast even for work; text choices remain unchanged',
      () async {
        final harness = await createBusinessTestHarness(initial: {});
        final settings = SettingsProvider(harness.preferences);
        await settings.loaded;
        final config = ProviderConfig(
          id: 'DeepSeek',
          enabled: true,
          name: 'DeepSeek',
          apiKey: 'fixture',
          baseUrl: 'https://api.deepseek.com',
          providerType: ProviderKind.openai,
          models: const ['deepseek-flash'],
        );
        await settings.setProviderConfig(config.id, config);
        await settings.setReasoningChoice(
          config.id,
          'deepseek-flash',
          ReasoningRequest.off,
        );
        for (final text in [
          '帮我算一下预算',
          '17乘以23是多少',
          '总结一下今天的工作',
          '帮我制定学习计划',
          '仔细想一下这道题',
          'Please calculate the budget',
          'Summarize our meeting',
        ]) {
          final request = selectReasoningRequest(
            settings: settings,
            config: config,
            modelId: 'deepseek-flash',
            voiceConversation: true,
          );
          expect(request.level, ReasoningLevel.off, reason: text);
          final body = <String, dynamic>{};
          applyReasoning(
            body,
            ModelSpecResolver.instance.spec(config, 'deepseek-flash'),
            request,
            transport: ReasoningTransport.chatCompletions,
          );
          expect(body['thinking'], {'type': 'disabled'});
        }
        for (final text in [
          '晚上好',
          '你今天怎么样',
          '周末想出去玩',
          '计划做好了',
          '不用总结了',
          '直接回答，17乘23是多少',
          'Today is 2026-10-14',
          "Don't summarize this",
        ]) {
          expect(
            selectReasoningRequest(
              settings: settings,
              config: config,
              modelId: 'deepseek-flash',
              voiceConversation: true,
            ),
            ReasoningRequest.off,
            reason: text,
          );
        }
        expect(
          selectReasoningRequest(
            settings: settings,
            config: config,
            modelId: 'deepseek-flash',
          ),
          ReasoningRequest.off,
        );
      },
    );
    test(
      'direct DeepSeek Flash calls disable thinking without changing text preferences',
      () async {
        final harness = await createBusinessTestHarness(initial: {});
        final settings = SettingsProvider(harness.preferences);
        await settings.loaded;
        final config = ProviderConfig(
          id: 'DeepSeek',
          enabled: true,
          name: 'DeepSeek',
          apiKey: 'fixture',
          baseUrl: 'https://api.deepseek.com/v1',
          providerType: ProviderKind.openai,
          models: const ['deepseek-flash'],
        );
        await settings.setProviderConfig(config.id, config);
        const remembered = ReasoningRequest(ReasoningLevel.high);
        await settings.setReasoningChoice(
          config.id,
          'deepseek-flash',
          remembered,
        );
        final request = selectReasoningRequest(
          settings: settings,
          config: config,
          modelId: 'deepseek-flash',
          voiceConversation: true,
        );
        expect(request, ReasoningRequest.off);
        expect(
          selectReasoningRequest(
            settings: settings,
            config: config,
            modelId: 'deepseek-flash',
          ),
          remembered,
        );
        final body = <String, dynamic>{};
        applyReasoning(
          body,
          ModelSpecResolver.instance.spec(config, 'deepseek-flash'),
          request,
          transport: ReasoningTransport.chatCompletions,
        );
        expect(body['thinking'], {'type': 'disabled'});
        expect(
          selectReasoningRequest(
            settings: settings,
            config: _config(),
            modelId: 'deepseek-flash',
            voiceConversation: true,
            assistant: const Assistant(
              id: 'other',
              name: 'Other',
              reasoning: remembered,
            ),
          ),
          ReasoningRequest.off,
        );
      },
    );
    test(
      'uses per-model memory, then assistant, then spec defaultLevel',
      () async {
        final harness = await createBusinessTestHarness(initial: {});
        final settings = SettingsProvider(harness.preferences);
        await settings.loaded;
        final config = _config();
        await settings.setProviderConfig(config.id, config);

        final specDefault = ReasoningRequest(
          ModelSpecResolver.instance
              .spec(config, 'custom-model')
              .reasoning
              .defaultLevel,
        );
        expect(specDefault, const ReasoningRequest(ReasoningLevel.high));
        expect(
          selectReasoningRequest(
            settings: settings,
            config: config,
            modelId: 'custom-model',
          ),
          specDefault,
        );

        const assistant = Assistant(
          id: 'a',
          name: 'A',
          reasoning: ReasoningRequest(ReasoningLevel.low, budgetTokens: 1024),
        );
        expect(
          selectReasoningRequest(
            settings: settings,
            config: config,
            modelId: 'custom-model',
            assistant: assistant,
          ),
          assistant.reasoning,
        );

        const remembered = ReasoningRequest(
          ReasoningLevel.max,
          budgetTokens: 128000,
        );
        await settings.setReasoningChoice(
          config.id,
          'custom-model',
          remembered,
        );
        expect(
          selectReasoningRequest(
            settings: settings,
            config: config,
            modelId: 'custom-model',
            assistant: assistant,
          ),
          remembered,
        );
      },
    );
  });
}
