import 'package:Kelivo/core/models/api_keys.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/voice/omni_chat_provider_profile.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final provider = ProviderConfig(
    id: 'personal',
    name: 'My chat',
    apiKey: 'fixture',
    enabled: true,
    baseUrl: 'https://dashscope-intl.aliyuncs.com/compatible-mode/v1',
  );

  test('reuses the enabled official provider and its configured headers', () {
    final profile = omniProfileFromChatProvider(provider)!;
    expect(profile.region, 'ap-southeast-1');
    expect(profile.workspaceId, isEmpty);
    expect(profile.apiKey, 'fixture');
    final withHeaders = omniProfileFromChatProvider(
      provider.copyWith(
        customHeaders: [
          {'name': 'X-DashScope-WorkSpace', 'value': 'my-space'},
          {'name': 'Authorization', 'value': 'Bearer active-fixture'},
        ],
      ),
    )!;
    expect(withHeaders.valid, isTrue);
    expect(withHeaders.workspaceId, 'my-space');
    expect(withHeaders.apiKey, 'active-fixture');
    expect(
      omniProfileFromChatProvider(provider.copyWith(enabled: false)),
      isNull,
    );
    expect(
      omniProfileFromChatProvider(
        provider.copyWith(
          baseUrl: 'https://dashscope.aliyuncs.com.example.invalid',
        ),
      ),
      isNull,
    );
  });

  test('uses the same multi-key selection as chat', () {
    final withKeys = provider.copyWith(
      baseUrl:
          'https://my-space.cn-beijing.maas.aliyuncs.com/compatible-mode/v1',
      multiKeyEnabled: true,
      apiKeys: const [
        ApiKeyConfig(
          id: 'first',
          key: 'off',
          isEnabled: false,
          createdAt: 0,
          updatedAt: 0,
        ),
        ApiKeyConfig(id: 'second', key: 'on', createdAt: 0, updatedAt: 0),
      ],
    );
    final profile = omniProfileFromChatProvider(withKeys)!;
    expect(profile.apiKey, 'on');
    expect(profile.workspaceId, 'my-space');
    expect(profile.region, 'cn-beijing');
  });
}
