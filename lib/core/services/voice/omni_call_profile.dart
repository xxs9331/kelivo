import '../asr/asr_service_options.dart';
import '../tts/network_tts.dart';

class OmniCallProfile {
  const OmniCallProfile({
    required this._workspaceId,
    required this.region,
    required this.apiKey,
  });

  static const preferenceKey = 'qwen_omni_call_v1';
  static const model = 'qwen3.8-omni-flash-realtime';
  static const tokenPlanModel = 'qwen-audio-3.0-realtime-plus';
  static const tokenPlanWorkspace = 'token-plan';
  static const regions = ['cn-beijing', 'ap-southeast-1'];
  static final _dnsLabel = RegExp(
    r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$',
  );

  final String _workspaceId;
  final String region;
  final String apiKey;

  bool get isTokenPlan =>
      _workspaceId.toLowerCase() == tokenPlanWorkspace ||
      apiKey.startsWith('sk-sp-');
  String get workspaceId => isTokenPlan ? tokenPlanWorkspace : _workspaceId;
  String get modelId => isTokenPlan ? tokenPlanModel : model;

  bool get validWorkspace => _dnsLabel.hasMatch(workspaceId);
  bool get _validKey => apiKey.isNotEmpty && !apiKey.contains(RegExp(r'\s'));
  bool get _validRegion =>
      isTokenPlan ? region == 'cn-beijing' : regions.contains(region);
  bool get valid =>
      validWorkspace &&
      _validRegion &&
      _validKey &&
      (!isTokenPlan || apiKey.startsWith('sk-sp-'));

  static OmniCallProfile? tokenPlanFromKey(String key) {
    if (!key.trim().startsWith('sk-sp-')) return null;
    return _candidate(tokenPlanWorkspace, 'cn-beijing', key);
  }

  static OmniCallProfile? _candidate(
    String workspace,
    String region,
    String key,
  ) {
    final profile = OmniCallProfile(
      workspaceId: workspace.trim(),
      region: region.trim().isEmpty ? regions.first : region.trim(),
      apiKey: key.trim(),
    );
    if (!profile._validRegion ||
        !profile._validKey ||
        (profile.isTokenPlan && !profile.valid)) {
      return null;
    }
    if (profile.workspaceId.isNotEmpty && !profile.validWorkspace) return null;
    return profile;
  }

  /// Legacy DashScope hosts identify a region but carry no workspace ID.
  static OmniCallProfile? fromAliyunEndpoint(
    String endpoint,
    String Function() readApiKey,
  ) {
    final uri = Uri.tryParse(endpoint.trim());
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'wss') ||
        uri.userInfo.isNotEmpty ||
        (uri.hasPort && uri.port != 443)) {
      return null;
    }
    switch (uri.host.split('.')) {
      case ['dashscope', 'aliyuncs', 'com']:
        return _candidate('', 'cn-beijing', readApiKey());
      case ['dashscope-intl', 'aliyuncs', 'com']:
        return _candidate('', 'ap-southeast-1', readApiKey());
      case [final ws, final region, 'maas', 'aliyuncs', 'com']
          when _dnsLabel.hasMatch(ws) && regions.contains(region):
        return _candidate(ws, region, readApiKey());
      default:
        return null;
    }
  }

  static OmniCallProfile? fromVoiceService(Object? service) {
    if (service is QwenAudioAsrOptions) {
      if (service.endpoint.trim().isEmpty) {
        return _candidate(service.workspaceId, service.region, service.apiKey);
      }
      final endpoint = fromAliyunEndpoint(
        service.endpoint,
        () => service.apiKey,
      );
      if (endpoint == null ||
          endpoint.valid ||
          service.workspaceId.trim().isEmpty) {
        return endpoint;
      }
      // On the generic ASR endpoint, the workspace is supplied in a header.
      return _candidate(service.workspaceId, endpoint.region, service.apiKey);
    }
    if (service is DashScopeAsrOptions) {
      return fromAliyunEndpoint(service.websocketUrl, () => service.apiKey);
    }
    if (service is QwenAudioTtsOptions && service.enabled) {
      return _candidate(service.workspaceId, service.region, service.apiKey);
    }
    if (service is QwenTtsOptions && service.enabled) {
      return fromAliyunEndpoint(service.baseUrl, () => service.apiKey);
    }
    return null;
  }

  Uri get endpoint {
    if (!valid) throw const FormatException('Invalid Qwen Omni configuration');
    return Uri(
      scheme: 'wss',
      host: '$workspaceId.$region.maas.aliyuncs.com',
      path: '/api-ws/v1/realtime',
      queryParameters: {'model': modelId},
    );
  }
}
