import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/providers/update_provider.dart';
import '../../l10n/app_localizations.dart';
import 'section_card.dart';

class AppUpdateCard extends StatelessWidget {
  const AppUpdateCard({super.key});

  @override
  Widget build(BuildContext context) {
    final update = context.watch<UpdateProvider>();
    final l = AppLocalizations.of(context)!;
    final info = update.available;
    final busy = update.checking || update.downloading;
    return SectionCard(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (info != null)
                Text(
                  info.build == null
                      ? l.sideDrawerUpdateTitle(info.version)
                      : l.sideDrawerUpdateTitleWithBuild(
                          info.version,
                          info.build!,
                        ),
                ),
              if (info?.notes?.isNotEmpty == true) Text(info!.notes!),
              if (update.hasChecked && info == null && update.error == null)
                Text(l.appUpdateCurrent),
              if (update.error != null)
                Text(
                  l.appUpdateFailed,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              if (update.downloading) ...[
                LinearProgressIndicator(value: update.downloadProgress),
                Text(
                  l.appUpdateProgress(
                    ((update.downloadProgress ?? 0) * 100).round(),
                  ),
                ),
              ],
              if (update.isCustomAndroid) Text(l.appUpdateKeepEnvironment),
              Wrap(
                spacing: 12,
                children: [
                  TextButton(
                    onPressed: busy ? null : () => update.checkForUpdates(),
                    child: Text(
                      update.checking ? l.appUpdateChecking : l.appUpdateCheck,
                    ),
                  ),
                  if (info != null)
                    FilledButton(
                      onPressed: busy
                          ? null
                          : () async {
                              if (update.isCustomAndroid) {
                                await update.downloadAndInstall();
                              } else {
                                final url = info.bestDownloadUrl();
                                if (url != null) {
                                  await launchUrl(
                                    Uri.parse(url),
                                    mode: LaunchMode.externalApplication,
                                  );
                                }
                              }
                            },
                      child: Text(l.appUpdateInstall),
                    ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}
