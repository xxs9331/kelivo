import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../../../utils/mcp_structured_image.dart';

import '../../../core/models/reasoning_request.dart';
import '../../../core/models/model_spec.dart';
import '../../../core/providers/settings_provider.dart';
import '../../../core/services/api/chat_api_service.dart';
import '../../../core/services/api/request_image_context.dart'
    show imageContextOwnerKey;
import '../../../core/services/api/stream/stream_chunk.dart';
import '../../../core/services/api/stream/stream_chunk_handler.dart';
import '../../../core/services/logging/context_log_models.dart';
import 'voice_conversation_prompt.dart';
import 'local_tools_service.dart';

class VoiceRequestContext {
  VoiceRequestContext({
    required this.config,
    required this.modelId,
    required this.messages,
    required this.tools,
    this.canControlPhone,
    this.onToolCall,
    this.headers,
    this.body,
    this.backendConfig,
    this.backendModelId,
  });
  final ProviderConfig config;
  final String modelId;
  final List<Map<String, dynamic>> messages;
  final List<Map<String, dynamic>> tools;
  final bool Function()? canControlPhone;
  List<Map<String, dynamic>> get frontendTools => [
    voiceBackendTool,
    cancelVoiceTaskTool,
    for (final tool in allowedTools)
      if ((tool['function'] as Map?)?['name'] == LocalToolNames.phoneControl)
        tool,
  ];
  List<Map<String, dynamic>> get allowedTools => canControlPhone?.call() == true
      ? tools
      : tools
            .where(
              (tool) =>
                  (tool['function'] as Map?)?['name'] !=
                  LocalToolNames.phoneControl,
            )
            .toList();
  final ToolCallHandler? onToolCall;
  final Map<String, String>? headers;
  final Map<String, dynamic>? body;
  final ProviderConfig? backendConfig;
  final String? backendModelId;
}

class VoiceBackendResult {
  VoiceBackendResult(
    this.id,
    this.question,
    this.text,
    this.failed,
    this.context, {
    this.conversationId,
    this.failureReason,
    this.phoneTask = false,
    this.phoneCalls = const [],
  });
  final String id;
  final String question;
  final String text;
  final bool failed;
  final VoiceRequestContext context;
  final String? conversationId;
  final String? failureReason;
  final bool phoneTask;
  final List<Map<String, dynamic>> phoneCalls;
  String? messageId;
  String? _savedText;
  bool _delivered = false;
  Future<String>? _saving;
}

/// One call's transient work; its context and final messages stay in the existing chat.
class VoiceCallRuntime extends ChangeNotifier {
  VoiceCallRuntime({
    this.backendTimeout = const Duration(seconds: 45),
    this.generateBackend,
    this.generateDraft,
    this.generateSpeech,
    this.cancelRequest = ChatApiService.cancelRequest,
  });
  final Duration backendTimeout;
  final Future<String> Function(VoiceRequestContext, String, String)?
  generateBackend;
  final Stream<StreamChunk> Function(VoiceRequestContext, String, String)?
  generateDraft;
  final Future<String> Function(
    VoiceRequestContext,
    VoiceBackendResult,
    String,
  )?
  generateSpeech;
  final void Function(String) cancelRequest;
  Future<VoiceRequestContext> Function(String, {String? excludeMessageId})?
  prepare;
  Future<String> Function(String, VoiceBackendResult, String)? persist;
  Future<void> Function(
    String conversationId,
    String role,
    String text,
    String model,
  )?
  persistTranscript;
  String failureText = '';
  String? conversationId;
  int _epoch = 0;
  bool _disposed = false;
  Future<VoiceRequestContext>? _prepared;
  final Set<String> _running = {};
  final Map<String, Map<String, dynamic>> _tasks = {};
  Map<String, dynamic>? get taskStatusMessage => _tasks.isEmpty
      ? null
      : {
          'role': 'system',
          'content':
              '以下是本次通话任务的真实状态，以此为准回答进度。running/saving 才是等待中，'
              'failed 已结束，不能说仍在查询或已催办。completed 仅表示工作流程返回，'
              '不等于操作成功，也不表示用户已经听到结果；以 result 的实际事实为准。'
              'superseded 已由新手机指令替代，不再引用它的旧提醒。'
              'save_failed 表示已有结果但保存失败，不要重复执行工具。'
              '只在用户明确追问进度时引用这些状态；闲聊时不主动复述、催问重试或拉回旧任务。'
              '追问进度不要重复发起任务。不要向用户解释内部交接。\n${jsonEncode(_tasks)}',
        };
  final Set<String> _validResults = {};
  final List<VoiceBackendResult> _ready = [];
  Future<void> _phoneSerial = Future.value();
  String? _phoneTaskId;
  final List<Map<String, dynamic>> _phoneHistory = [];
  int get pendingCount => _running.length;
  bool get hasReadyResult => _ready.isNotEmpty;
  _VoiceDraft? _draft;
  String? _speechRequest;

  void cancelSpeech() {
    final id = _speechRequest;
    _speechRequest = null;
    if (id != null) cancelRequest(id);
  }

  /// Reconsider a saved result against the latest conversation before speaking.
  Future<String?> composeSpeech(VoiceBackendResult result) async {
    cancelSpeech();
    final id = _speechRequest = 'voice-speech-${const Uuid().v4()}';
    final epoch = _epoch;
    bool current() =>
        !_disposed &&
        epoch == _epoch &&
        _speechRequest == id &&
        isCurrent(result);
    try {
      return await (() async {
        final loader = prepare;
        if (loader == null && generateSpeech == null) {
          throw StateError('voice_context_unavailable');
        }
        final context = loader == null
            ? result.context
            : await loader(conversationId!, excludeMessageId: result.messageId);
        if (!current()) return null;
        final text =
            (await (generateSpeech?.call(context, result, id) ??
                    _composeSpeech(context, result, id)))
                .trim();
        if (!current()) return null;
        if (text == '<voice_silence>') return '';
        if (text.isEmpty) throw const FormatException('voice_speech_empty');
        return text;
      })().timeout(const Duration(seconds: 10));
    } catch (_) {
      cancelRequest(id);
      if (!current()) return null;
      rethrow;
    } finally {
      if (_speechRequest == id) _speechRequest = null;
    }
  }

  Future<String> _composeSpeech(
    VoiceRequestContext context,
    VoiceBackendResult result,
    String id,
  ) async {
    final handler = StreamChunkHandler();
    await for (final chunk in ChatApiService.sendMessageStream(
      config: context.config,
      modelId: context.modelId,
      messages: [
        ...context.messages,
        {'role': 'system', 'content': voiceResultPrompt},
        {
          'role': 'user',
          'content': jsonEncode({
            'task': result.question,
            'failed': result.failed,
            'reason': result.failureReason,
            'facts': result.text,
            'phoneCalls': result.phoneCalls,
          }),
        },
      ],
      reasoning: ReasoningRequest.off,
      maxTokens: 300,
      clientToolsOnly: true,
      tools: const [],
      extraHeaders: context.headers,
      extraBody: {
        for (final entry in (context.body ?? <String, dynamic>{}).entries)
          if (!const {
            'tools',
            'tool_choice',
            'functions',
            'function_call',
          }.contains(entry.key))
            entry.key: entry.value,
        if (context.modelId.toLowerCase().contains('deepseek'))
          'thinking': {'type': 'disabled'},
      },
      requestId: id,
      conversationId: conversationId,
      stream: false,
      allowImagesApiRouting: false,
    )) {
      handler.handle(chunk);
    }
    return handler.toResult().text;
  }

  void begin(String id, {bool prepareDraft = true}) {
    end();
    conversationId = id;
    if (prepareDraft) refresh();
  }

  void refresh() {
    final id = conversationId;
    final loader = prepare;
    if (loader != null && id != null) {
      _prepared = loader(id);
      // Preparation may fail before the first transcript or task arrives.
      unawaited(
        _prepared!.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      );
    }
  }

  Map<String, dynamic> handleFrontendTool(
    String name,
    Map<String, dynamic> arguments,
    VoiceRequestContext context, {
    required String input,
  }) {
    if (conversationId == null) return {'status': 'cancelled'};
    if (name == 'cancel_backend_task') return cancelTask(arguments['task_id']);
    String question;
    var phoneTask = name == LocalToolNames.phoneControl;
    if (name == 'ask_backend') {
      final value = arguments['question'];
      final type = arguments['task_type'];
      if (value is! String ||
          value.trim().isEmpty ||
          value.length > 8000 ||
          (type != 'general' && type != 'phone_control')) {
        return {
          'status': 'error',
          'error': 'invalid_arguments',
          'instruction':
              '请重新调用 ask_backend，question 必须是非空字符串，最多 8000 字符；task_type 必须为 general 或 phone_control。不要声称任务已经执行。',
        };
      }
      phoneTask = type == 'phone_control';
      question = '用户本轮要求：$input\n需要完成的工作：$value';
    } else {
      final available = context.allowedTools.any((tool) {
        final function = tool['function'];
        return function is Map && function['name'] == name;
      });
      if (!available) {
        return {
          'status': 'error',
          'error': 'unsupported_tool',
          'instruction':
              '历史中的工具不是当前可用工具。需要工作时只调用 ask_backend，并提供完整 question；不要声称已执行。',
        };
      }
      // Old tool names can leak from history; execute them only in the backend.
      question =
          '用户本轮要求：$input\n需要使用工具完成这项工作，请自行选择当前可用工具。'
          '前端尚未执行任何操作，不要照搬历史中的工具脚本。';
    }
    if (question.length > 8000) {
      return {
        'status': 'error',
        'error': 'task_too_large',
        'instruction': '请改用 ask_backend 简短描述完整任务，最多 8000 字符。',
      };
    }
    final reply = arguments['reply'];
    return {
      ...ask(question, context, phoneTask: phoneTask),
      if (reply is String && reply.length <= 40)
        'reply': reply.trim()
      else if (name == LocalToolNames.phoneControl)
        'reply': '',
    };
  }

  /// The spoken lead and the real lookup start together, without a second request.
  Stream<StreamChunk> frontendStream(Stream<StreamChunk> source) async* {
    bool hasText = false;
    await for (final chunk in source) {
      if (chunk is TextDelta && chunk.text.trim().isNotEmpty) hasText = true;
      yield chunk;
      if (chunk is! ToolCallResult) continue;
      Object? result = chunk.output;
      if (result is String) {
        try {
          result = jsonDecode(result);
        } on FormatException {
          continue;
        }
      }
      if (result is! Map ||
          result['status'] != 'accepted' ||
          !_validResults.contains(result['task_id'])) {
        continue;
      }
      yield const AssistantRoundEnd();
      final reply = result['reply'] is String ? result['reply'] as String : '';
      if (!hasText && reply.isNotEmpty) {
        final id = 'voice-lead-${result['task_id']}';
        yield TextStart(id);
        yield TextDelta(id: id, text: reply);
        yield TextEnd(id);
      }
      yield const Finish(finishReason: 'stop');
      return;
    }
  }

  Map<String, dynamic> ask(
    String question,
    VoiceRequestContext context, {
    bool phoneTask = false,
  }) {
    final cid = conversationId;
    question = question.trim();
    if (cid == null || question.isEmpty || question.length > 8000) {
      throw StateError('voice_backend_unavailable');
    }
    final id = 'voice-backend-${const Uuid().v4()}';
    final epoch = _epoch;
    if (phoneTask) {
      final previous = _phoneTaskId;
      _phoneTaskId = id;
      if (previous != null) {
        _tasks[previous]?['status'] = 'superseded';
        if (_running.contains(previous)) cancelRequest(previous);
      }
      _ready.removeWhere((result) => result.phoneTask);
    }
    _running.add(id);
    _tasks[id] = {'question': question, 'status': 'running'};
    _validResults.add(id);
    notifyListeners();
    // The foreground tool's cancellation zone must not own the background task.
    Zone.root.run(() {
      if (phoneTask) {
        _phoneSerial = _phoneSerial.then(
          (_) =>
              _runBackend(id, question, context, epoch, cid, phoneTask: true),
        );
      } else {
        unawaited(_runBackend(id, question, context, epoch, cid));
      }
    });
    return {
      'status': 'accepted',
      'task_id': id,
      'instruction': '请求已受理，尚未完成；结果随后接入同一对话，不要声称已完成。',
    };
  }

  Future<void> _runBackend(
    String id,
    String question,
    VoiceRequestContext context,
    int epoch,
    String cid, {
    bool phoneTask = false,
  }) async {
    if (_disposed || epoch != _epoch || !_running.contains(id)) return;
    if (phoneTask && _phoneTaskId != id) {
      _running.remove(id);
      _tasks.remove(id);
      notifyListeners();
      return;
    }
    if (phoneTask ||
        (context.backendConfig != null && context.backendModelId != null)) {
      context = VoiceRequestContext(
        config: context.backendConfig ?? context.config,
        modelId: context.backendModelId ?? context.modelId,
        messages: !phoneTask
            ? context.messages
            : [
                ...context.messages,
                if (_phoneHistory.isNotEmpty)
                  {
                    'role': 'system',
                    'content':
                        '这是同一部手机上连续操作的最新指令。以下为实际工具返回的历史摘要，'
                        '已发生的操作不要重复；先读取当前屏幕，再根据用户最新要求继续。'
                        '发送等操作结果不明时先核查，不能重发。\n${jsonEncode(_phoneHistory)}',
                  },
              ],
        tools: context.tools,
        canControlPhone: context.canControlPhone,
        onToolCall: context.onToolCall,
        headers: context.headers,
        body: context.body,
      );
    }
    String text = '';
    bool failed = false;
    String? failureReason;
    final phoneCalls = <Future<dynamic>>[];
    final diagnostics = <Map<String, dynamic>>[];
    var acceptingTools = true;
    try {
      final action = generateBackend;
      text =
          await (action != null
                  ? action(context, question, id)
                  : _backend(
                      context,
                      question,
                      id,
                      phoneTask: phoneTask,
                      epoch: epoch,
                      canUsePhone: () =>
                          acceptingTools &&
                          epoch == _epoch &&
                          _running.contains(id) &&
                          _phoneTaskId == id,
                      pendingPhoneCalls: phoneCalls,
                      diagnostics: diagnostics,
                    ))
              .timeout(backendTimeout);
      if (text.trim().isEmpty) {
        failed = true;
        failureReason = 'empty_response';
      }
    } catch (error) {
      failed = true;
      failureReason = error is TimeoutException ? 'timeout' : 'request_failed';
      cancelRequest(id);
    }
    acceptingTools = false;
    // Cancellation stops the model, but an Android action already sent must drain.
    for (final call in phoneCalls) {
      try {
        await call;
      } catch (_) {}
    }
    if (_disposed || epoch != _epoch || !_running.remove(id)) return;
    final result = VoiceBackendResult(
      id,
      question,
      text.trim(),
      failed,
      context,
      conversationId: cid,
      failureReason: failureReason,
      phoneTask: phoneTask,
      phoneCalls: diagnostics,
    );
    _tasks[id]!['status'] = 'saving';
    if (persist != null) {
      try {
        await save(result, failed ? failureText : result.text);
      } catch (_) {
        // Keep the computed result queued so delivery can retry the write.
      }
    }
    if (_disposed || epoch != _epoch || !_validResults.contains(id)) return;
    if (!isCurrent(result)) {
      _tasks.remove(id);
      notifyListeners();
      return;
    }
    _tasks[id] = {
      'question': question,
      'status': result.messageId == null && persist != null
          ? 'save_failed'
          : failed
          ? 'failed'
          : 'completed',
      if (failureReason != null) 'reason': failureReason,
      'saved': result.messageId != null,
      if (!failed) 'result': result.text,
    };
    _ready.add(result);
    notifyListeners();
  }

  Future<String> _backend(
    VoiceRequestContext context,
    String question,
    String id, {
    required bool phoneTask,
    required int epoch,
    required bool Function() canUsePhone,
    required List<Future<dynamic>> pendingPhoneCalls,
    required List<Map<String, dynamic>> diagnostics,
  }) async {
    void recordPhoneCall(Map<String, dynamic> observation) {
      diagnostics.add(observation);
      if (diagnostics.length > 40) diagnostics.removeAt(0);
      if (!_disposed && epoch == _epoch) {
        _phoneHistory.add(observation);
        if (_phoneHistory.length > 40) _phoneHistory.removeAt(0);
      }
    }

    final result = await ChatApiService.generateMessage(
      config: context.config,
      modelId: context.modelId,
      messages: [
        for (final message in context.messages)
          if (message['content'] != voiceConversationPrompt)
            if (message['content'] is String)
              {
                ...message,
                'content': (message['content'] as String).replaceAll(
                  voiceConversationPrompt,
                  '',
                ),
              }
            else
              message,
        {'role': 'system', 'content': voiceBackendPrompt},
        {'role': 'user', 'content': question},
      ],
      reasoning: const ReasoningRequest(ReasoningLevel.high),
      tools: context.allowedTools.isEmpty ? null : context.allowedTools,
      onToolCall: context.onToolCall == null
          ? null
          : (name, arguments, {String? toolCallId}) async {
              if (name == LocalToolNames.phoneControl &&
                  context.canControlPhone?.call() != true) {
                return {
                  'error': 'permission_denied',
                  'message': 'Phone control is disabled for this call.',
                };
              }
              if (name == LocalToolNames.phoneControl) {
                if (!phoneTask || !canUsePhone()) {
                  return {
                    'error': phoneTask ? 'superseded' : 'phone_task_required',
                    'message':
                        'Do not execute phone actions from this request. Follow the latest phone task.',
                  };
                }
                final call = context.onToolCall!(
                  name,
                  arguments,
                  toolCallId: '$id:${toolCallId ?? const Uuid().v4()}',
                );
                pendingPhoneCalls.add(call);
                dynamic value;
                try {
                  value = await call;
                } catch (_) {
                  recordPhoneCall({
                    'action': arguments['action'],
                    'error': 'request_failed',
                    'outcome_unknown': true,
                  });
                  rethrow;
                }
                Object? decoded;
                try {
                  decoded = value is Map
                      ? value
                      : jsonDecode(ClientToolResult.fromHandler(value).content);
                } on FormatException {
                  decoded = null;
                }
                final output = decoded is Map ? decoded : const {};
                final info = output['diagnostics'];
                final observation = <String, dynamic>{
                  'action': arguments['action'],
                  if (arguments['package_name'] is String)
                    'requested_package': arguments['package_name'],
                  for (final key in [
                    'success',
                    'verified_foreground',
                    'screen_readable',
                    'read_error',
                    'error',
                    'package_name',
                  ])
                    if (output[key] is String || output[key] is bool)
                      key: output[key],
                  'node_count': output['nodes'] is List
                      ? (output['nodes'] as List).length
                      : 0,
                  if (info is Map)
                    for (final key in [
                      'device_locked',
                      'screen_on',
                      'package_name',
                      'window_id',
                      'node_count',
                      'visited_nodes',
                    ])
                      if (info[key] is bool ||
                          info[key] is int ||
                          info[key] is String)
                        key: info[key],
                };
                recordPhoneCall(observation);
                return value;
              }
              if (name == LocalToolNames.textToSpeech ||
                  name == LocalToolNames.askUser) {
                return {
                  'status': 'deferred_to_voice_reply',
                  'instruction':
                      '不要直接播音或等待界面输入。把结果或需要澄清的信息写入最终事实摘要，对话模型会结合最新上下文接话。',
                };
              }
              return context.onToolCall!(
                name,
                arguments,
                toolCallId: '$id:${toolCallId ?? const Uuid().v4()}',
              );
            },
      extraHeaders: context.headers,
      extraBody: {
        ...?context.body,
        if (context.modelId.toLowerCase().contains('deepseek'))
          'thinking': {'type': 'enabled'},
      },
      requestId: id,
      conversationId: conversationId,
      allowImagesApiRouting: false,
    );
    return result.text;
  }

  VoiceBackendResult? takeReady() => _ready.isEmpty ? null : _ready.removeAt(0);
  // Realtime function calls keep their original call ID while waiting for tools.
  Future<VoiceBackendResult?> waitForTask(String id) {
    final done = Completer<VoiceBackendResult?>();
    void changed() {
      final index = _ready.indexWhere((result) => result.id == id);
      if (index < 0 &&
          _validResults.contains(id) &&
          _tasks[id]?['status'] != 'superseded') {
        return;
      }
      removeListener(changed);
      done.complete(index < 0 ? null : _ready.removeAt(index));
    }

    addListener(changed);
    changed();
    return done.future;
  }

  void returnReady(VoiceBackendResult result) {
    if (conversationId != null &&
        isCurrent(result) &&
        !_ready.contains(result)) {
      _ready.insert(0, result);
    }
  }

  bool isCurrent(VoiceBackendResult result) =>
      !result._delivered &&
      _validResults.contains(result.id) &&
      (!result.phoneTask || _phoneTaskId == result.id);

  void markDelivered(VoiceBackendResult result) {
    result._delivered = true;
    if (_tasks.remove(result.id) != null) notifyListeners();
  }

  Future<String> save(VoiceBackendResult result, String spokenText) async {
    final saving = result._saving;
    if (saving != null) {
      await saving;
      return save(result, spokenText);
    }
    final saved = result.messageId;
    if (saved != null && result._savedText == spokenText) return saved;
    final cid = result.conversationId ?? conversationId;
    final writer = persist;
    if (cid == null || writer == null) {
      throw StateError('voice_backend_no_chat');
    }
    final write = writer(cid, result, spokenText);
    result._saving = write;
    try {
      result.messageId = await write;
      result._savedText = spokenText;
      final task = _tasks[result.id];
      if (task != null) {
        task['saved'] = true;
        task['status'] = result.failed ? 'failed' : 'completed';
      }
      return result.messageId!;
    } finally {
      result._saving = null;
    }
  }

  Map<String, dynamic> cancelTask(Object? id) {
    if (id is! String || !_validResults.remove(id)) {
      return {'status': 'error', 'error': 'unknown_task'};
    }
    if (_running.remove(id)) cancelRequest(id);
    _ready.removeWhere((result) => result.id == id);
    _tasks[id]?['status'] = 'cancelled';
    notifyListeners();
    return {'status': 'cancelled', 'task_id': id};
  }

  /// Three complete sentences start a draft; subsequent pairs revise that draft.
  void preview(String transcript, {bool quiet = false}) {
    if (conversationId == null || _prepared == null) return;
    final ends = RegExp(
      r'[。！？!?]|\.(?:\s|$)',
    ).allMatches(transcript).map((m) => m.end).toList();
    if ((ends.length < 3 && transcript.length < 70 && !quiet) ||
        transcript.trim().length < 6) {
      if (_draft != null && !_draft!.text.startsWith(transcript.trim())) {
        _discardDraft();
      }
      return;
    }
    final count = ends.length;
    final boundary = count >= 3 ? 3 + ((count - 3) ~/ 2) * 2 : 0;
    final text = quiet
        ? transcript.trim()
        : boundary > 0
        ? transcript.substring(0, ends[boundary - 1]).trim()
        : transcript.substring(0, (transcript.length ~/ 70) * 70).trim();
    if (text.isEmpty || text == _draft?.text) return;
    _discardDraft();
    final draft = _draft = _VoiceDraft(text);
    final epoch = _epoch;
    unawaited(_runDraft(draft, epoch));
  }

  Future<void> _runDraft(_VoiceDraft draft, int epoch) async {
    try {
      final context = await _prepared!;
      if (epoch != _epoch || !identical(draft, _draft)) return;
      draft.context = context;
      final stream =
          generateDraft?.call(context, draft.text, draft.id) ??
          ChatApiService.sendMessageStream(
            config: context.config,
            modelId: context.modelId,
            messages: [
              ...context.messages,
              {'role': 'user', 'content': draft.text},
            ],
            reasoning: ReasoningRequest.off,
            requestId: draft.id,
            conversationId: conversationId,
            maxTokens: 400,
            clientToolsOnly: true,
            tools: context.frontendTools,
            extraHeaders: context.headers,
            extraBody: context.body,
            onToolCall: (name, arguments, {String? toolCallId}) async {
              // Prepare early, but never execute before the user's final confirmation.
              await draft.confirmed.future;
              if (draft.claimed &&
                  epoch == _epoch &&
                  identical(draft, _draft)) {
                return jsonEncode(
                  handleFrontendTool(
                    name,
                    arguments,
                    draft.confirmedContext!,
                    input: draft.text,
                  ),
                );
              }
              draft.failed = true;
              return jsonEncode({
                'status': 'deferred',
                'instruction': '用户还没说完，不能执行任务。',
              });
            },
          );
      await for (final chunk in frontendStream(stream)) {
        if (epoch != _epoch || !identical(draft, _draft)) break;
        if (draft.claimed) {
          draft.live.add(chunk);
        } else {
          draft.chunks.add(chunk);
        }
      }
    } catch (error, stack) {
      draft.failed = true;
      if (draft.claimed && !draft.live.isClosed) {
        draft.live.addError(error, stack);
      }
    } finally {
      if (!draft.live.isClosed) unawaited(draft.live.close());
    }
  }

  Stream<StreamChunk>? claimDraft(String text, VoiceRequestContext context) {
    final draft = _draft;
    if (draft == null) return null;
    final previous = draft.context;
    final matches =
        previous != null &&
        !draft.failed &&
        !draft.claimed &&
        text.trim() == draft.text &&
        context.config.id == previous.config.id &&
        jsonEncode(context.config.toJson()) ==
            jsonEncode(previous.config.toJson()) &&
        jsonEncode(context.headers) == jsonEncode(previous.headers) &&
        jsonEncode(context.body) == jsonEncode(previous.body) &&
        context.modelId == previous.modelId &&
        _history([
              ...previous.messages,
              {'role': 'user', 'content': text.trim()},
            ]) ==
            _history(context.messages);
    if (!matches) {
      _discardDraft();
      return null;
    }
    draft.claimed = true;
    draft.confirmedContext = context;
    draft.confirmed.complete();
    final buffered = List<StreamChunk>.of(draft.chunks);
    draft.chunks.clear();
    return _replayDraft(buffered, draft.live.stream);
  }

  static String _history(List<Map<String, dynamic>> messages) => jsonEncode(
    messages.map((message) {
      final content = message['content'];
      return {
        for (final entry in message.entries)
          if (entry.key != kelivoContextSegmentsKey &&
              // The confirmed user turn acquires its local row ID when saved.
              !(entry.key == imageContextOwnerKey &&
                  identical(message, messages.last)))
            entry.key: entry.value,
        'content':
            content is List &&
                content.every((part) => part is Map && part['type'] == 'text')
            ? content.map((part) => (part as Map)['text'] ?? '').join()
            : content,
      };
    }).toList(),
  );

  Stream<StreamChunk> _replayDraft(
    List<StreamChunk> buffered,
    Stream<StreamChunk> live,
  ) async* {
    yield* Stream.fromIterable(buffered);
    yield* live;
  }

  void _discardDraft() {
    final previous = _draft;
    _draft = null;
    if (previous != null) {
      cancelRequest(previous.id);
      if (!previous.confirmed.isCompleted) previous.confirmed.complete();
    }
  }

  void cancelDraft() => _discardDraft();

  void end() {
    if (conversationId == null) return;
    cancelSpeech();
    _epoch++;
    conversationId = null;
    _prepared = null;
    _discardDraft();
    for (final id in _running) {
      cancelRequest(id);
    }
    _running.clear();
    _validResults.clear();
    _ready.clear();
    _tasks.clear();
    _phoneTaskId = null;
    _phoneHistory.clear();
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    end();
    super.dispose();
  }
}

class _VoiceDraft {
  _VoiceDraft(this.text);
  final String text;
  final String id = 'voice-draft-${const Uuid().v4()}';
  VoiceRequestContext? context;
  VoiceRequestContext? confirmedContext;
  bool failed = false;
  bool claimed = false;
  final Completer<void> confirmed = Completer<void>();
  final List<StreamChunk> chunks = [];
  final StreamController<StreamChunk> live = StreamController<StreamChunk>();
}

const voiceBackendTool = <String, dynamic>{
  'type': 'function',
  'function': {
    'name': 'ask_backend',
    'description':
        '需要查证、计算或执行操作时调用。工作立即开始，结果接入同一对话。reply 是这时自然接住用户的话，与查询同时说出；不要向用户介绍内部流程。',
    'parameters': {
      'type': 'object',
      'properties': {
        'task_type': {
          'type': 'string',
          'enum': ['general', 'phone_control'],
          'description':
              '操作手机、读屏或继续之前的手机操作选 phone_control；查询资料、日记、计算等选 general。手机操作按最新要求串行接续，普通查询可并行。',
        },
        'question': {
          'type': 'string',
          'description': '完整后台任务，引用本轮用户要求并说明需要查证或执行的内容。',
        },
        'reply': {
          'type': 'string',
          'description':
              '需要接话时用最多40字简短回应，也可留空；不要为了等待而填词。操作手机时不解说步骤。不要说后台、任务交接，不编造结果，也不固定说嗯我想一下。',
          'maxLength': 40,
        },
      },
      'required': ['task_type', 'question', 'reply'],
      'additionalProperties': false,
    },
  },
};

const cancelVoiceTaskTool = <String, dynamic>{
  'type': 'function',
  'function': {
    'name': 'cancel_backend_task',
    'description': '仅在用户明确要求取消某项后台工作时调用。只打断播报或继续闲聊时，任务继续。标的不清楚时先问用户。',
    'parameters': {
      'type': 'object',
      'properties': {
        'task_id': {'type': 'string', 'description': 'ask_backend 已返回的任务 ID'},
      },
      'required': ['task_id'],
      'additionalProperties': false,
    },
  },
};
