import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/config/ui_config.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_service_builder.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_text.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';

/// A thin line above the list: what is running, and what the user should know about the last run
class RecommendStatusLine extends StatelessWidget {
  final bool isVisible;
  final bool isRankingOutdated;
  final VoidCallback onReload;
  final VoidCallback onRetry;

  const RecommendStatusLine({
    super.key,
    required this.isVisible,
    required this.isRankingOutdated,
    required this.onReload,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    return RecommendServiceBuilder(
      builder: (context, service) {
        if (!isVisible) {
          return const SizedBox.shrink();
        }
        if (service.isRunning) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _buildLine(
                context,
                describeRecProgress(service),
                trailing: InkResponse(onTap: service.cancel, radius: 16, child: Tooltip(message: 'stop'.tr, child: const Icon(Icons.close, size: 16))),
              ),
              LinearProgressIndicator(minHeight: 2, value: recProgressFraction(service.progress)),
            ],
          );
        }
        if (isRankingOutdated) {
          return _buildLine(context, 'recommendOutdated'.tr, color: UIConfig.primaryColor(context), onTap: onReload);
        }
        int? cooldownUntil = service.cooldownUntil;
        if (cooldownUntil != null) {
          return _buildLine(context, 'recommendCoolingDown'.trArgs([formatRecTime(cooldownUntil)]));
        }
        if (service.phase == RecPhase.error) {
          return _buildLine(
            context,
            '${'recommendRefreshFailed'.tr}, ${'recommendTapToRetry'.tr}',
            color: UIConfig.alertColor(context),
            onTap: onRetry,
          );
        }
        return const SizedBox.shrink();
      },
    );
  }

  Widget _buildLine(BuildContext context, String text, {Color? color, VoidCallback? onTap, Widget? trailing}) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Row(
          children: [
            Expanded(
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: color ?? UIConfig.loadingStateIndicatorButtonColor(context)),
              ),
            ),
            if (trailing != null) trailing,
          ],
        ),
      ),
    );
  }
}
