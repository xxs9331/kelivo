import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../../../core/providers/assistant_provider.dart';
import '../../../core/providers/tts_provider.dart';
import '../../../core/services/chat/chat_service.dart';
import '../../../core/services/voice/omni_call_profile.dart';
import '../../../core/services/voice/qwen_omni_session.dart';
import '../../../l10n/app_localizations.dart';
import '../controllers/omni_call_controller.dart';
import 'voice_call_runtime.dart';
import 'voice_conversation_prompt.dart';
import 'energy_diary.dart';
import 'energy_widget_tool.dart';
import 'tool_handler_service.dart';

const _callContextTool = {
  'type': 'function',
  'function': {
    'name': 'read_chat_history',
    'description': '需要此前聊天的细节或本次通话中的任务 ID 时调用。返回当前聊天的近期文字及任务状态。',
    'parameters': {'type': 'object', 'properties': <String, dynamic>{}},
  },
};

OmniCallController createOmniChatCall(
  BuildContext context, {
  required String conversationId,
  required OmniCallProfile profile,
}) {
  final toolService = ToolHandlerService(contextProvider: context);
  final chat = context.read<ChatService>();
  final voice = context.read<VoiceCallRuntime>();
  final tts = context.read<TtsProvider>();
  final assistants = context.read<AssistantProvider>();
  final conversation = chat.getConversation(conversationId);
  if (conversation == null || voice.conversationId != null) {
    throw StateError('Voice conversation unavailable');
  }
  final assistant = conversation.assistantId == null
      ? assistants.currentAssistant
      : assistants.getById(conversation.assistantId!);
  final failureText = AppLocalizations.of(
    context,
  )!.voiceConversationBackendFailed;
  late final OmniCallController call;
  bool ownsCall() => call.active && voice.conversationId == conversationId;
  bool canUpdateWidget() =>
      EnergyWidgetTool.supported &&
      !chat.isTemporaryConversation(conversationId);
  var began = false;
  call = OmniCallController(
    player: tts.voicePcmPlayer,
    connect: () async {
      if (!call.active || voice.conversationId != null) {
        throw StateError('Voice conversation unavailable');
      }
      voice.failureText = failureText;
      voice.begin(conversationId, prepareDraft: false);
      began = true;
      return QwenOmniSession.connect(
        endpoint: profile.endpoint,
        apiKey: profile.apiKey,
        instructions: [
          if (assistant != null) assistant.systemPrompt,
          spokenReplyStyle,
          '你正在和用户实时通话。沿用对方的语言和聊天语气，直接回应，给对方接话的空间。'
              '用户问能否看到日记或日记内容，直接调用 read_energy_diary。成功后依据正文答复，失败时只报返回的具体原因。用户报出实际时间节点时调用 record_energy_event 记录。'
              '接续文字对话时先调用 read_chat_history 核对前文，避免让用户重述或重新安排已经定好的事。用户要改桌面提示或发布精力评估时调用可用的 update_energy_widget，依据工具结果说明是否更新。需要查证或执行操作时使用 ask_backend，'
              '根据返回的实际结果回答。用户打断播报时听对方继续说。'
              '只有用户明确要求取消某项工作时，才按具体任务 ID 调用 cancel_backend_task。',
        ].join('\n'),
        tools: [
          voiceBackendTool,
          cancelVoiceTaskTool,
          _callContextTool,
          if (canUpdateWidget()) EnergyWidgetTool.definition,
          EnergyDiary.readDefinition,
          EnergyDiary.recordDefinition,
        ],
      );
    },
    saveTranscript: (role, text) async {
      final save = voice.persistTranscript;
      if (save == null) throw StateError('Voice conversation unavailable');
      await save(conversationId, role, text, profile.modelId);
    },
    onToolCall: (name, arguments, callId) async {
      if (!ownsCall()) return {'status': 'cancelled'};
      if (name == EnergyWidgetTool.name) {
        if (!canUpdateWidget()) {
          return {'status': 'error', 'reason': 'widget_unavailable'};
        }
        final prepare = voice.prepare;
        if (prepare == null) {
          return {'status': 'error', 'reason': 'tool_unavailable'};
        }
        final prepared = await prepare(conversationId);
        if (!ownsCall()) return {'status': 'cancelled'};
        final execute = prepared.onToolCall;
        if (execute == null ||
            !prepared.allowedTools.any(
              (tool) => tool['function']?['name'] == name,
            )) {
          return {'status': 'error', 'reason': 'tool_unavailable'};
        }
        final raw = await execute(name, arguments, toolCallId: callId);
        final result = raw is String ? jsonDecode(raw) : raw;
        return result is Map<String, dynamic>
            ? result
            : {'status': 'error', 'reason': 'invalid_tool_result'};
      }
      if (name == EnergyDiary.readName || name == EnergyDiary.recordName) {
        try {
          final diary = await toolService.diaryForCall(conversationId);
          if (!ownsCall()) return {'status': 'cancelled'};
          return await diary.run(name, arguments, callId);
        } catch (error) {
          return {'status': 'error', 'reason': error.toString()};
        }
      }
      if (name == 'read_chat_history') {
        final messages = await chat.loadSelectedContextMessages(
          conversationId,
          limit: assistant?.limitContextMessages == true
              ? assistant!.contextMessageSize.clamp(0, 16)
              : 16,
        );
        if (!ownsCall()) return {'status': 'cancelled'};
        return {
          'messages': [
            for (final message in messages)
              if ((message.role == 'user' || message.role == 'assistant') &&
                  message.content.isNotEmpty)
                {
                  'role': message.role,
                  'content': message.content.characters.take(2048).toString(),
                },
          ],
          if (voice.taskStatusMessage case final status?)
            'tasks': status['content'],
        };
      }
      if (name == 'cancel_backend_task') {
        return voice.cancelTask(arguments['task_id']);
      }
      if (name != 'ask_backend') {
        return {'status': 'error', 'error': 'unsupported_tool'};
      }
      final prepare = voice.prepare;
      if (prepare == null) {
        return {'status': 'error', 'error': 'voice_backend_unavailable'};
      }
      final backend = await prepare(conversationId);
      if (!ownsCall()) return {'status': 'cancelled'};
      final reply = voice.handleFrontendTool(
        name,
        arguments,
        backend,
        input: call.userTranscript,
      );
      final id = reply['task_id'];
      if (id is! String) return reply;
      final result = await voice.waitForTask(id);
      if (result == null || !ownsCall()) {
        return {'status': 'cancelled', 'task_id': id};
      }
      if (result.messageId == null) {
        await voice.save(result, result.failed ? failureText : result.text);
      }
      if (!ownsCall() || !voice.isCurrent(result)) {
        return {'status': 'cancelled'};
      }
      voice.markDelivered(result);
      return {
        'status': result.failed ? 'failed' : 'completed',
        'task_id': id,
        if (result.failed)
          'error': result.failureReason
        else
          'result': result.text,
      };
    },
    onEnded: () {
      if (began && voice.conversationId == conversationId) voice.end();
    },
  );
  return call;
}
