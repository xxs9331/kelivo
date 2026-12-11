import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/models/assistant.dart';
import '../../../core/providers/assistant_provider.dart';
import '../../../core/providers/settings_provider.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_settings_rows.dart';
import '../controllers/voice_conversation_controller.dart';
import '../services/tool_approval_service.dart';
import '../services/local_tool_toggle.dart';
import '../services/local_tools_service.dart';
import '../../settings/pages/phone_control_settings_page.dart';
import '../../../shared/widgets/ios_tile_button.dart';
import '../../model/widgets/model_select_sheet.dart';
import 'assistant_avatar.dart';

class VoiceConversationView extends StatefulWidget {
  const VoiceConversationView({
    super.key,
    required this.controller,
    this.assistant,
  });
  final VoiceConversationController controller;
  final Assistant? assistant;

  @override
  State<VoiceConversationView> createState() => _VoiceConversationViewState();
}

class _VoiceConversationViewState extends State<VoiceConversationView>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1800),
  );
  late final Listenable _changes = Listenable.merge([
    widget.controller,
    widget.controller.asr,
    widget.controller.tts,
  ]);
  bool _closing = false;
  bool _changingPhoneControl = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_closeWhenEnded);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _pulse.stop();
    } else {
      _pulse.repeat(reverse: true);
    }
    _closeWhenEnded();
  }

  void _closeWhenEnded() {
    if (widget.controller.active || _closing) return;
    _closing = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final route = ModalRoute.of(context);
      final navigator = Navigator.of(context);
      if (route?.isActive == true) {
        navigator.popUntil((candidate) => identical(candidate, route));
        navigator.pop();
      }
    });
  }

  @override
  void dispose() {
    widget.controller.removeListener(_closeWhenEnded);
    _pulse.dispose();
    super.dispose();
  }

  Future<void> _showSettings() async {
    final settings = context.read<SettingsProvider>();
    final l10n = AppLocalizations.of(context)!;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: AnimatedBuilder(
          animation: settings,
          builder: (context, _) => Padding(
            padding: const EdgeInsets.fromLTRB(24, 4, 24, 28),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.voiceConversationSettings,
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const SizedBox(height: 24),
                  Text(
                    l10n.voiceConversationPauseLabel(
                      (settings.voiceAutoSubmitPauseMs / 1000).toStringAsFixed(
                        1,
                      ),
                    ),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  Slider(
                    key: const ValueKey('voice-auto-submit-pause'),
                    value: settings.voiceAutoSubmitPauseMs.toDouble(),
                    min: SettingsProvider.voiceAutoSubmitMinMs.toDouble(),
                    max: SettingsProvider.voiceAutoSubmitMaxMs.toDouble(),
                    divisions: 45,
                    label:
                        '${(settings.voiceAutoSubmitPauseMs / 1000).toStringAsFixed(1)} s',
                    onChanged: (value) => unawaited(
                      settings.setVoiceAutoSubmitPauseMs(value.round()),
                    ),
                  ),
                  Text(l10n.voiceConversationPauseHint),
                  const SizedBox(height: 16),
                  for (final thinking in [false, true])
                    ListTile(
                      key: ValueKey(
                        thinking ? 'voice-thinking-model' : 'voice-fast-model',
                      ),
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        thinking
                            ? l10n.voiceConversationThinkingModel
                            : l10n.voiceConversationFastModel,
                      ),
                      subtitle: Text(_modelLabel(settings, thinking, l10n)),
                      trailing: const Icon(Lucide.ChevronRight),
                      onTap: () => _selectModel(settings, thinking, l10n),
                    ),
                  Text(l10n.voiceConversationModelsHint),
                  if (DeviceLocalTools.phoneControlSupported) ...[
                    const SizedBox(height: 16),
                    IosSwitchRow(
                      key: const ValueKey('voice-phone-control'),
                      label: l10n.voiceConversationPhoneControl,
                      subtitle: l10n.voiceConversationPhoneControlHint,
                      value: settings.voicePhoneControlEnabled,
                      onChanged: (value) =>
                          unawaited(_setPhoneControl(settings, value)),
                    ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(l10n.phoneControlTitle),
                      trailing: const Icon(Lucide.ChevronRight),
                      onTap: () => PhoneControlSettingsPage.open(context),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _setPhoneControl(SettingsProvider settings, bool value) async {
    if (_changingPhoneControl) return;
    _changingPhoneControl = true;
    try {
      if (value) {
        final id = widget.assistant?.id;
        final assistants = context.read<AssistantProvider>();
        final assistant = id == null ? null : assistants.getById(id);
        if (assistant == null) return;
        if (!assistant.localToolIds.contains(LocalToolNames.phoneControl)) {
          await setLocalToolEnabled(
            context,
            assistant: assistant,
            toolId: LocalToolNames.phoneControl,
            value: true,
          );
          if (!mounted ||
              assistants
                      .getById(id!)
                      ?.localToolIds
                      .contains(LocalToolNames.phoneControl) !=
                  true) {
            return;
          }
        }
      }
      if (!mounted || !widget.controller.active) return;
      await settings.setVoicePhoneControlEnabled(value);
      widget.controller.runtime?.cancelDraft();
      widget.controller.runtime?.refresh();
    } finally {
      _changingPhoneControl = false;
    }
  }

  String _modelLabel(
    SettingsProvider settings,
    bool thinking,
    AppLocalizations l10n,
  ) {
    final selection = thinking
        ? settings.voiceThinkingModel
        : settings.voiceConversationModel;
    if (selection == null) {
      return thinking
          ? l10n.voiceConversationFollowFast
          : l10n.voiceConversationFollowChat;
    }
    final config = settings.getProviderConfig(selection.providerKey);
    final name = config.modelOverrides[selection.modelId]?['name'] as String?;
    return '${config.name} / ${name ?? selection.modelId}';
  }

  Future<void> _selectModel(
    SettingsProvider settings,
    bool thinking,
    AppLocalizations l10n,
  ) async {
    final current = thinking
        ? settings.voiceThinkingModel
        : settings.voiceConversationModel;
    final selection = await showModelSelector(
      context,
      initialProviderKey: current?.providerKey,
      initialModelId: current?.modelId,
      allowInherit: true,
      inheritLabel: thinking
          ? l10n.voiceConversationFollowFast
          : l10n.voiceConversationFollowChat,
    );
    if (!mounted || selection == null) return;
    await settings.setVoiceModel(
      thinking: thinking,
      providerKey: selection.isInherit ? null : selection.providerKey,
      modelId: selection.isInherit ? null : selection.modelId,
    );
    if (mounted) widget.controller.runtime?.refresh();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;
    final call = widget.controller;
    final surfaceLuminance = cs.surface.computeLuminance();
    final foregroundLuminance = cs.onSurface.computeLuminance();
    final contrast = surfaceLuminance > foregroundLuminance
        ? (surfaceLuminance + .05) / (foregroundLuminance + .05)
        : (foregroundLuminance + .05) / (surfaceLuminance + .05);
    final textColor = contrast >= 4.5
        ? cs.onSurface
        : surfaceLuminance > .179
        ? Colors.black
        : Colors.white;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(call.stop());
      },
      child: ListenableBuilder(
        listenable: _changes,
        builder: (context, _) {
          final replying = call.phase == VoiceConversationPhase.replying;
          final speaking = replying && call.tts.isSpeaking;
          final listening = call.phase == VoiceConversationPhase.listening;
          final controlsEnabled =
              call.active &&
              call.phase != VoiceConversationPhase.connecting &&
              call.phase != VoiceConversationPhase.sending &&
              call.phase != VoiceConversationPhase.interrupting;
          final label = switch (call.phase) {
            VoiceConversationPhase.ready => l10n.voiceConversationReady,
            VoiceConversationPhase.listening =>
              call.handsFree
                  ? l10n.voiceConversationListening
                  : l10n.voiceConversationRelease,
            VoiceConversationPhase.sending => l10n.voiceConversationSending,
            VoiceConversationPhase.replying =>
              speaking
                  ? l10n.voiceConversationSpeaking
                  : l10n.voiceConversationThinking,
            VoiceConversationPhase.interrupting =>
              l10n.voiceConversationInterrupting,
            _ => l10n.voiceConversationConnecting,
          };
          return VoiceCallScreen(
            onSettings: _showSettings,
            onInterrupt: replying ? () => unawaited(call.interrupt()) : null,
            onStop: () => unawaited(call.stop()),
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: SegmentedButton<bool>(
                  segments: [
                    ButtonSegment(
                      value: false,
                      label: Text(l10n.voiceConversationHold),
                      icon: const Icon(Lucide.Mic, size: 16),
                    ),
                    ButtonSegment(
                      value: true,
                      label: Text(l10n.voiceConversationAlwaysOn),
                      icon: const Icon(Lucide.AudioLines, size: 16),
                    ),
                  ],
                  selected: {call.handsFree},
                  showSelectedIcon: false,
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                  ),
                  onSelectionChanged: controlsEnabled
                      ? (values) => unawaited(call.setHandsFree(values.single))
                      : null,
                ),
              ),
              VoiceCallBody(
                assistant: widget.assistant,
                pulse: _pulse,
                speaking: speaking,
                listening: listening,
                label: label,
                transcript: call.transcript,
                conversationId: call.runtime?.conversationId,
                backendPending: call.backendPending,
                textColor: textColor,
              ),
              if (!call.handsFree)
                Semantics(
                  button: true,
                  enabled: controlsEnabled,
                  label: call.holdingToTalk
                      ? l10n.voiceConversationRelease
                      : l10n.voiceConversationHold,
                  onTap: controlsEnabled
                      ? () => unawaited(
                          call.holdingToTalk
                              ? call.releaseToTalk()
                              : call.pressToTalk(),
                        )
                      : null,
                  child: Listener(
                    key: const ValueKey('voice-hold-to-talk'),
                    onPointerDown: controlsEnabled
                        ? (_) => unawaited(call.pressToTalk())
                        : null,
                    onPointerUp: (_) => unawaited(call.releaseToTalk()),
                    onPointerCancel: (_) =>
                        unawaited(call.releaseToTalk(cancel: true)),
                    child: Container(
                      padding: const EdgeInsets.all(22),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: call.holdingToTalk
                            ? cs.primary
                            : cs.secondaryContainer,
                      ),
                      child: Icon(
                        Lucide.Mic,
                        size: 28,
                        color: call.holdingToTalk
                            ? cs.onPrimary
                            : cs.onSecondaryContainer,
                      ),
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(28, 0, 28, 12),
                child: Text(
                  replying
                      ? l10n.voiceConversationInterrupt
                      : call.handsFree
                      ? l10n.voiceConversationAlwaysOnHint
                      : l10n.voiceConversationHoldHint,
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  style: TextStyle(color: textColor, fontSize: 11, height: 1.4),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class VoiceCallScreen extends StatelessWidget {
  const VoiceCallScreen({
    super.key,
    this.onSettings,
    required this.onInterrupt,
    required this.onStop,
    this.model,
    required this.children,
  });
  final VoidCallback? onInterrupt;
  final VoidCallback onStop;
  final VoidCallback? onSettings;
  final String? model;
  final List<Widget> children;
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Dialog.fullscreen(
      backgroundColor: Theme.of(context).colorScheme.surface,
      child: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                excludeFromSemantics: true,
                onTap: onInterrupt,
                child: Semantics(
                  explicitChildNodes: true,
                  onTap: onInterrupt,
                  label: onInterrupt == null
                      ? null
                      : l10n.voiceConversationInterrupt,
                  child: Column(
                    children: [
                      ListTile(
                        title: Text(l10n.voiceConversationStart),
                        subtitle: model == null ? null : Text(model!),
                        trailing: onSettings == null
                            ? null
                            : IconButton(
                                icon: const Icon(Lucide.Settings2),
                                tooltip: l10n.voiceConversationSettings,
                                onPressed: onSettings,
                              ),
                      ),
                      ...children,
                    ],
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              child: IconButton.filled(
                tooltip: l10n.voiceConversationStop,
                onPressed: onStop,
                icon: const Icon(Icons.call_end_rounded),
                iconSize: 26,
                style: IconButton.styleFrom(
                  minimumSize: const Size(56, 56),
                  backgroundColor: Theme.of(context).colorScheme.error,
                  foregroundColor: Theme.of(context).colorScheme.onError,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class VoiceCallApprovals extends StatelessWidget {
  const VoiceCallApprovals({super.key, required this.conversationId});

  final String? conversationId;

  @override
  Widget build(BuildContext context) {
    final approval = context.watch<ToolApprovalService?>();
    if (approval == null || conversationId == null) {
      return const SizedBox.shrink();
    }
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return Column(
      children: [
        for (final request in approval.pendingRequests)
          if (request.conversationId == conversationId &&
              request.toolCallId.startsWith('voice-backend-')) ...[
            const SizedBox(height: 24),
            Text(l10n.toolApprovalPending),
            const SizedBox(height: 8),
            Text(request.toolName),
            const SizedBox(height: 8),
            Text(
              const JsonEncoder.withIndent('  ').convert(request.arguments),
              style: const TextStyle(fontSize: 12),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: IosTileButton(
                    label: l10n.toolApprovalDeny,
                    icon: Lucide.X,
                    backgroundColor: cs.error,
                    onTap: () => approval.deny(
                      request.toolCallId,
                      conversationId: request.conversationId,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: IosTileButton(
                    label: l10n.workspaceToolApprove,
                    icon: Lucide.Check,
                    backgroundColor: cs.primary,
                    onTap: () => approval.approve(
                      request.toolCallId,
                      conversationId: request.conversationId,
                    ),
                  ),
                ),
              ],
            ),
          ],
      ],
    );
  }
}

class VoiceCallBody extends StatelessWidget {
  const VoiceCallBody({
    super.key,
    required this.assistant,
    required this.pulse,
    required this.speaking,
    required this.listening,
    required this.label,
    required this.transcript,
    required this.conversationId,
    required this.textColor,
    this.backendPending = false,
    this.transcriptMaxLines = 2,
  });
  final Assistant? assistant;
  final Animation<double> pulse;
  final bool speaking, listening, backendPending;
  final int? transcriptMaxLines;
  final String label, transcript;
  final String? conversationId;
  final Color textColor;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;
    return Expanded(
      child: LayoutBuilder(
        builder: (context, constraints) => SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 20),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Semantics(
                    image: true,
                    label: assistant?.name ?? 'Kelivo',
                    child: AnimatedBuilder(
                      animation: pulse,
                      builder: (context, _) => Container(
                        width: 210,
                        height: 210,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: RadialGradient(
                            colors: [
                              cs.primary.withValues(alpha: .15),
                              cs.primary.withValues(alpha: 0),
                            ],
                            stops: const [.45, 1],
                          ),
                        ),
                        child: Transform.scale(
                          scale: 1 + pulse.value * (speaking ? .05 : .02),
                          child: Container(
                            width: 148,
                            height: 148,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: LinearGradient(
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                                colors: [
                                  Color.alphaBlend(
                                    cs.primary.withValues(alpha: .16),
                                    cs.surface,
                                  ),
                                  Color.alphaBlend(
                                    cs.tertiary.withValues(alpha: .12),
                                    cs.surface,
                                  ),
                                ],
                              ),
                              border: Border.all(
                                color: cs.primary.withValues(alpha: .16),
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: cs.primary.withValues(alpha: .08),
                                  blurRadius: 20,
                                  offset: const Offset(0, 8),
                                ),
                              ],
                            ),
                            child:
                                (assistant?.avatar?.trim().isNotEmpty ?? false)
                                ? AssistantAvatar(
                                    assistant: assistant,
                                    size: 116,
                                  )
                                : Icon(Lucide.Bot, size: 64, color: cs.primary),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    assistant?.name ?? 'Kelivo',
                    style: Theme.of(
                      context,
                    ).textTheme.headlineSmall?.copyWith(color: textColor),
                  ),
                  const SizedBox(height: 14),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      label,
                      textAlign: TextAlign.center,
                      style: TextStyle(color: textColor),
                    ),
                  ),
                  const SizedBox(height: 18),
                  if (backendPending) ...[
                    Text(
                      l10n.voiceConversationBackendPending,
                      textAlign: TextAlign.center,
                      style: TextStyle(color: textColor, fontSize: 12),
                    ),
                    const SizedBox(height: 12),
                  ],
                  SizedBox(
                    height: 22,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: List.generate(
                        5,
                        (index) => AnimatedBuilder(
                          animation: pulse,
                          builder: (context, _) => Container(
                            width: 4,
                            margin: const EdgeInsets.symmetric(horizontal: 3),
                            height: (speaking || listening)
                                ? 7 +
                                      (index.isEven
                                              ? pulse.value
                                              : 1 - pulse.value) *
                                          13
                                : 4,
                            decoration: BoxDecoration(
                              color: cs.primary.withValues(alpha: .7),
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (transcript.trim().isNotEmpty) ...[
                    const SizedBox(height: 24),
                    Text(
                      transcript,
                      maxLines: transcriptMaxLines,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: TextStyle(color: textColor, height: 1.5),
                    ),
                  ],
                  VoiceCallApprovals(conversationId: conversationId),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
