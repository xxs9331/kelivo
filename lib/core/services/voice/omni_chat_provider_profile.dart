import '../../providers/settings_provider.dart';
import '../api_key_manager.dart';
import '../model_override_payload_parser.dart';
import 'omni_call_profile.dart';

OmniCallProfile? omniProfileFromChatProvider(ProviderConfig provider) {
  if (!provider.enabled || provider.isOAuth) return null;
  final headers = ModelOverridePayloadParser.customHeadersFromRows(
    provider.customHeaders,
  ).map((name, value) => MapEntry(name.toLowerCase(), value.trim()));
  final profile = OmniCallProfile.fromAliyunEndpoint(provider.baseUrl, () {
    final authorization = headers['authorization'];
    if (authorization == null) {
      return ApiKeyManager().effectiveKeyForProvider(provider);
    }
    return RegExp(
          r'^Bearer\s+(\S+)$',
          caseSensitive: false,
        ).firstMatch(authorization)?.group(1) ??
        '';
  });
  final workspace = headers['x-dashscope-workspace'];
  if (profile == null || profile.workspaceId.isNotEmpty || workspace == null) {
    return profile;
  }
  final withWorkspace = OmniCallProfile(
    workspaceId: workspace,
    region: profile.region,
    apiKey: profile.apiKey,
  );
  return withWorkspace.valid ? withWorkspace : profile;
}
