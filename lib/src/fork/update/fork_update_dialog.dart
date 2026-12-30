import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/enum/config_enum.dart';
import 'package:jhentai/src/fork/update/fork_release.dart';
import 'package:jhentai/src/service/local_config_service.dart';
import 'package:jhentai/src/utils/route_util.dart';
import 'package:url_launcher/url_launcher_string.dart';

/// Upstream's UpdateDialog for a release of the fork
class ForkUpdateDialog extends StatelessWidget {
  final String currentVersion;
  final ForkRelease release;

  /// owner/name
  final String repository;

  const ForkUpdateDialog({super.key, required this.currentVersion, required this.release, required this.repository});

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('availableUpdate'.tr),
      content: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [Text('${'CurrentVersion'.tr}:'), const SizedBox(height: 6), Text('${'LatestVersion'.tr}:')],
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [Text(currentVersion), const SizedBox(height: 6), Text('${release.version} (${release.run})')],
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          child: Text('dismiss'.tr),
          onPressed: () {
            localConfigService.write(configKey: ConfigEnum.dismissVersion, value: release.tag);
            backRoute();
          },
        ),
        TextButton(
          child: Text('${'check'.tr} ->'),
          onPressed: () {
            backRoute();

            /// Never an address from the answer of the API, which could lead anywhere
            launchUrlString('https://github.com/$repository/releases/tag/${release.tag}', mode: LaunchMode.externalApplication);
          },
        ),
      ],
      actionsPadding: const EdgeInsets.only(left: 16, right: 16, top: 8, bottom: 12),
    );
  }
}
