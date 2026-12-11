import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/providers/assistant_provider.dart';
import '../../../core/providers/settings_provider.dart';
import '../../../core/services/voice/omni_call_profile.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_form_text_field.dart';
import '../controllers/omni_call_controller.dart';
import 'voice_conversation_view.dart';

class OmniProfileDialog extends StatefulWidget {
  const OmniProfileDialog({
    super.key,
    required this.profile,
    required this.sourceId,
    required this.sources,
    required this.hasOverride,
  });
  final OmniCallProfile? profile;
  final String? sourceId;
  final Map<String, ({String name, OmniCallProfile profile})> sources;
  final bool hasOverride;
  @override
  State<OmniProfileDialog> createState() => _OmniProfileDialogState();
}

class _OmniProfileDialogState extends State<OmniProfileDialog> {
  late final workspace = TextEditingController(
    text: widget.profile?.workspaceId,
  );
  late final keyField = TextEditingController(
    text: widget.sourceId == null ? widget.profile?.apiKey : null,
  );
  // An empty ID selects manual entry. A null selection asks the user to pick.
  late String? selection =
      widget.sourceId ??
      (widget.sources.isEmpty || widget.profile != null ? '' : null);
  OmniCallProfile? get source => widget.sources[selection]?.profile;
  OmniCallProfile? get tokenPlan => selection == ''
      ? OmniCallProfile.tokenPlanFromKey(keyField.text.trim())
      : (source?.isTokenPlan == true ? source : null);
  late String region = widget.profile?.region ?? OmniCallProfile.regions.first;
  bool saving = false;
  String? error;

  void _select(String? value) {
    final profile = value == (widget.sourceId ?? '')
        ? widget.profile
        : widget.sources[value]?.profile;
    setState(() {
      selection = value;
      workspace.text = profile?.workspaceId ?? '';
      region = profile?.region ?? OmniCallProfile.regions.first;
      error = null;
    });
  }

  @override
  void dispose() {
    workspace.dispose();
    keyField.dispose();
    super.dispose();
  }

  Future<void> _save({bool remove = false}) async {
    final l10n = AppLocalizations.of(context)!;
    final profile =
        tokenPlan ??
        OmniCallProfile(
          workspaceId: workspace.text.trim(),
          apiKey: source?.apiKey ?? keyField.text.trim(),
          region: source?.region ?? region,
        );
    if (!remove && !profile.valid) {
      setState(
        () => error = profile.validWorkspace
            ? l10n.asrServicesApiKeyRequired
            : l10n.asrServicesWorkspaceIdInvalid,
      );
      return;
    }
    setState(() => saving = true);
    try {
      await context.read<SettingsProvider>().saveOmniCallProfile(
        remove ? null : profile,
        sourceId: source == null ? null : selection,
      );
      if (mounted) Navigator.pop(context, remove ? null : profile);
    } catch (_) {
      if (mounted) {
        setState(() {
          error = l10n.modelDetailSheetSaveFailedMessage;
          saving = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final plan = tokenPlan;
    final needsWorkspace =
        plan == null &&
        (source != null ||
            (selection == '' && keyField.text.trim().isNotEmpty));
    return AlertDialog(
      title: const Text('Qwen-Omni-Realtime'),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.sources.isNotEmpty)
            DropdownButtonFormField<String>(
              initialValue: selection,
              isExpanded: true,
              decoration: InputDecoration(
                labelText: l10n.settingsPageProviders,
              ),
              items: [
                for (final entry in widget.sources.entries)
                  DropdownMenuItem(
                    value: entry.key,
                    child: Text(
                      entry.value.name,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                DropdownMenuItem(
                  value: '',
                  child: Text(l10n.memoryEntrySourceManual),
                ),
              ],
              onChanged: saving ? null : _select,
            ),
          if (selection == '')
            IosFormTextField(
              label: l10n.asrServicesApiKeyLabel,
              controller: keyField,
              inlineLabel: false,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              onChanged: (_) => setState(() => error = null),
            ),
          if (plan != null) Text('Token Plan · ${plan.modelId}'),
          if (needsWorkspace && selection == '')
            DropdownButtonFormField<String>(
              initialValue: region,
              decoration: InputDecoration(
                labelText: l10n.ttsServicesFieldRegionLabel,
              ),
              items: [
                for (final value in OmniCallProfile.regions)
                  DropdownMenuItem(value: value, child: Text(value)),
              ],
              onChanged: saving
                  ? null
                  : (value) => setState(() => region = value!),
            ),
          if (needsWorkspace)
            IosFormTextField(
              label: l10n.ttsServicesFieldWorkspaceIdLabel,
              controller: workspace,
              readOnly: source?.validWorkspace == true,
              inlineLabel: false,
              autocorrect: false,
              enableSuggestions: false,
            ),
          if (error != null)
            Text(
              error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ],
      ),
      actions: [
        if (widget.hasOverride)
          TextButton(
            onPressed: saving ? null : () => _save(remove: true),
            child: Text(l10n.asrServicesDeleteAction),
          ),
        TextButton(
          onPressed: saving ? null : () => Navigator.pop(context),
          child: Text(l10n.asrServicesCancelAction),
        ),
        FilledButton(
          onPressed:
              saving ||
                  selection == null ||
                  (selection == '' && keyField.text.trim().isEmpty)
              ? null
              : _save,
          child: Text(l10n.asrServicesSaveAction),
        ),
      ],
    );
  }
}

class OmniCallView extends StatefulWidget {
  const OmniCallView({
    super.key,
    required this.call,
    required this.conversationId,
    required this.modelLabel,
  });
  final OmniCallController call;
  final String conversationId;
  final String modelLabel;

  @override
  State<OmniCallView> createState() => _OmniCallViewState();
}

class _OmniCallViewState extends State<OmniCallView>
    with SingleTickerProviderStateMixin {
  late final pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1800),
  );
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      pulse.stop();
    } else {
      pulse.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final call = widget.call;
    final l10n = AppLocalizations.of(context)!;
    final assistant = context.read<AssistantProvider?>()?.currentAssistant;
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: call,
      builder: (context, _) {
        final label = switch (call.phase) {
          OmniCallPhase.idle ||
          OmniCallPhase.connecting => l10n.voiceConversationConnecting,
          OmniCallPhase.listening => l10n.voiceConversationListening,
          OmniCallPhase.thinking => l10n.voiceConversationThinking,
          OmniCallPhase.speaking => l10n.voiceConversationSpeaking,
          OmniCallPhase.ended => l10n.commonClose,
        };
        return VoiceCallScreen(
          model: widget.modelLabel,
          onStop: () => Navigator.pop(context),
          onInterrupt: call.phase == OmniCallPhase.speaking
              ? call.interruptPlayback
              : null,
          children: [
            VoiceCallBody(
              assistant: assistant,
              pulse: pulse,
              speaking: call.phase == OmniCallPhase.speaking,
              listening: call.phase == OmniCallPhase.listening,
              label: call.error ?? label,
              transcript:
                  call.assistantTranscript.isNotEmpty &&
                      call.phase != OmniCallPhase.listening
                  ? call.assistantTranscript
                  : call.userTranscript,
              conversationId: widget.conversationId,
              textColor: theme.colorScheme.onSurface,
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(28, 0, 28, 12),
              child: Text(
                call.phase == OmniCallPhase.speaking
                    ? l10n.voiceConversationInterrupt
                    : l10n.voiceConversationAlwaysOnHint,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall,
              ),
            ),
          ],
        );
      },
    );
  }
}
