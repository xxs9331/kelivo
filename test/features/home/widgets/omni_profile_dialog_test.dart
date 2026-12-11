import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/tts/network_tts.dart';
import 'package:Kelivo/core/services/voice/omni_call_profile.dart';
import 'package:Kelivo/features/home/widgets/omni_call_view.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../support/business_test_harness.dart';

void main() {
  testWidgets('choosing a saved account asks only for its workspace', (
    tester,
  ) async {
    late SettingsProvider settings;
    late OmniCallSettings config;
    await tester.runAsync(() async {
      final harness = await createBusinessTestHarness();
      settings = SettingsProvider(harness.preferences);
      await settings.loaded;
      await settings.setTtsServices([
        for (final id in ['first', 'second'])
          QwenTtsOptions(
            id: id,
            enabled: true,
            name: id,
            apiKey: 'fixture-$id',
            baseUrl: 'https://dashscope.aliyuncs.com/api/v1',
            model: 'qwen3-tts-flash',
            voice: 'Cherry',
            languageType: 'Auto',
          ),
      ]);
      config = await settings.resolveOmniCallProfile();
    });
    expect(config.sourceId, isNull);
    OmniCallProfile? result;
    await tester.pumpWidget(
      ChangeNotifierProvider<SettingsProvider>.value(
        value: settings,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                child: const Text('Open'),
                onPressed: () async {
                  result = await showDialog<OmniCallProfile>(
                    context: context,
                    builder: (_) => OmniProfileDialog(
                      profile: config.profile,
                      sourceId: config.sourceId,
                      sources: config.sources,
                      hasOverride: config.hasOverride,
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNull,
    );
    await tester.tap(find.byType(DropdownButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('second').last);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'ws-chosen');
    await tester.runAsync(() => tester.tap(find.byType(FilledButton)));
    await tester.pumpAndSettle();
    expect(
      find.byType(OmniProfileDialog),
      findsNothing,
      reason: tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.data)
          .join(' '),
    );
    expect(result?.apiKey, 'fixture-second');
    expect(result?.workspaceId, 'ws-chosen');
    final local = await SharedPreferences.getInstance();
    expect(local.getStringList(OmniCallProfile.preferenceKey), [
      'source',
      'tts/second',
      'cn-beijing',
      'ws-chosen',
    ]);
  });

  testWidgets('a manual Token Plan key needs no workspace', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: OmniProfileDialog(
            profile: null,
            sourceId: null,
            hasOverride: false,
            sources: {},
          ),
        ),
      ),
    );
    expect(find.byType(TextField), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'sk-sp-test-fixture');
    await tester.pump();
    expect(find.byType(TextField), findsOneWidget);
    expect(
      find.text('Token Plan · ${OmniCallProfile.tokenPlanModel}'),
      findsOneWidget,
    );
    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNotNull,
    );
  });
}
