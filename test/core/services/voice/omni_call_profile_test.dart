import 'package:Kelivo/core/services/asr/asr_service_options.dart';
import 'package:Kelivo/core/services/tts/network_tts.dart';
import 'package:Kelivo/core/services/voice/omni_call_profile.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('subscription credentials select the fixed Token Plan voice endpoint', () {
    const expected =
        'wss://token-plan.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime?model=qwen-audio-3.0-realtime-plus';
    const key = 'sk-sp-example';
    final profiles = [
      OmniCallProfile.fromAliyunEndpoint(
        'https://token-plan.cn-beijing.maas.aliyuncs.com/apps/anthropic',
        () => 'sk-sp-team-fixture',
      ),
      OmniCallProfile.fromAliyunEndpoint(
        'https://other.cn-beijing.maas.aliyuncs.com/compatible-mode/v1',
        () => key,
      ),
      OmniCallProfile.fromVoiceService(DashScopeAsrOptions(apiKey: key)),
      OmniCallProfile.fromVoiceService(
        QwenAudioTtsOptions(
          enabled: true,
          name: 'TTS',
          apiKey: key,
          workspaceId: '',
          model: 'tts',
          voice: 'voice',
        ),
      ),
      OmniCallProfile.tokenPlanFromKey(key),
    ];
    for (final profile in profiles) {
      expect(profile?.isTokenPlan, isTrue);
      expect(profile?.endpoint.toString(), expected);
      expect(profile?.workspaceId, 'token-plan');
    }
  });

  test(
    'rejects unsupported subscription regions, Coding Plan and third-party URLs',
    () {
      const key = 'sk-sp-example';
      for (final url in [
        'https://token-plan.ap-southeast-1.maas.aliyuncs.com',
        'https://dashscope-intl.aliyuncs.com',
      ]) {
        expect(OmniCallProfile.fromAliyunEndpoint(url, () => key), isNull);
      }
      for (final url in [
        'https://coding.dashscope.aliyuncs.com/v1',
        'https://token-plan.cn-beijing.maas.aliyuncs.com.example.com',
        'wss://example.com',
      ]) {
        expect(
          OmniCallProfile.fromAliyunEndpoint(
            url,
            () => throw StateError('untrusted endpoint read the credential'),
          ),
          isNull,
        );
      }
      const manual = OmniCallProfile(
        workspaceId: 'workspace',
        region: 'ap-southeast-1',
        apiKey: key,
      );
      expect(() => manual.endpoint, throwsFormatException);
    },
  );

  test('reuses workspace and key from a single Qwen voice service', () {
    final asr = QwenAudioAsrOptions(
      workspaceId: 'ws-asr',
      region: 'ap-southeast-1',
      apiKey: 'test-asr',
    );
    final tts = QwenAudioTtsOptions(
      enabled: true,
      name: 'Qwen',
      workspaceId: 'ws-tts',
      apiKey: 'test-tts',
      model: 'tts',
      voice: 'voice',
    );
    final a = OmniCallProfile.fromVoiceService(asr)!;
    final t = OmniCallProfile.fromVoiceService(tts)!;
    expect(
      (a.endpoint.host, a.apiKey),
      ('ws-asr.ap-southeast-1.maas.aliyuncs.com', 'test-asr'),
    );
    expect(
      (t.endpoint.host, t.apiKey),
      ('ws-tts.cn-beijing.maas.aliyuncs.com', 'test-tts'),
    );
    expect(
      OmniCallProfile.fromVoiceService(
        asr.copyWith(endpoint: 'wss://proxy.example/test'),
      ),
      isNull,
    );
  });

  test(
    'legacy official host supplies a key, while workspace in host or ASR header completes the profile',
    () {
      const host = 'wss://dashscope-intl.aliyuncs.com/api-ws/v1/realtime';
      final dash = DashScopeAsrOptions(apiKey: 'test', websocketUrl: host);
      final partial = OmniCallProfile.fromVoiceService(dash)!;
      expect(
        (partial.workspaceId, partial.region, partial.apiKey),
        ('', 'ap-southeast-1', 'test'),
      );
      expect(partial.valid, isFalse);
      final asr = QwenAudioAsrOptions(
        apiKey: 'test',
        workspaceId: 'ws-header',
        endpoint: host,
      );
      expect(
        OmniCallProfile.fromVoiceService(asr)?.endpoint.host,
        'ws-header.ap-southeast-1.maas.aliyuncs.com',
      );
      final supplied = dash.copyWith(
        websocketUrl: 'wss://ws-in-url.cn-beijing.maas.aliyuncs.com',
      );
      expect(
        OmniCallProfile.fromVoiceService(supplied)?.workspaceId,
        'ws-in-url',
      );
    },
  );
}
