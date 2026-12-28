import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/config/ui_config.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_service_builder.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_text.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/setting/user_setting.dart';

/// Why there is nothing to show
enum RecommendEmptyReason {
  notLoggedIn,
  running,
  coolingDown,
  neverSynced,

  /// The first sync was interrupted before there was a model
  syncUnfinished,
  notEnoughFavorites,
  noCandidates;

  static RecommendEmptyReason of(RecommendService service, {required bool isLoggedIn}) {
    RecStats stats = service.stats;
    if (!isLoggedIn) {
      return notLoggedIn;
    }
    if (service.isRunning) {
      return running;
    }
    if (service.cooldownUntil != null) {
      return coolingDown;
    }
    if (!stats.isInitialSyncDone) {
      return stats.isFavoriteWalkPending ? syncUnfinished : neverSynced;
    }
    if (service.modelMeta == null) {
      bool canStillTrain = stats.favorites >= RecConstants.minPositives &&
          (stats.trainableFavorites >= RecConstants.minPositives || stats.missingMetadata > 0);
      return canStillTrain ? syncUnfinished : notEnoughFavorites;
    }
    return noCandidates;
  }
}

class RecommendEmptyView extends StatelessWidget {
  const RecommendEmptyView({super.key});

  @override
  Widget build(BuildContext context) {
    return RecommendServiceBuilder(
      builder: (context, service) => Padding(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: _buildContent(context, service, RecommendEmptyReason.of(service, isLoggedIn: userSetting.hasLoggedIn())),
          ),
        ),
      ),
    );
  }

  List<Widget> _buildContent(BuildContext context, RecommendService service, RecommendEmptyReason reason) {
    switch (reason) {
      case RecommendEmptyReason.notLoggedIn:
        return [_buildText(context, 'needLoginToOperate'.tr)];
      case RecommendEmptyReason.running:
        return [
          Text(describeRecProgress(service), textAlign: TextAlign.center),
          const SizedBox(height: 12),
          LinearProgressIndicator(value: recProgressFraction(service.progress)),
          const SizedBox(height: 12),
          if (service.modelMeta == null) _buildText(context, 'recommendFirstSyncRunning'.tr),
          TextButton(onPressed: service.cancel, child: Text('stop'.tr)),
        ];
      case RecommendEmptyReason.coolingDown:
        return [
          _buildText(context, 'recommendCoolingDown'.trArgs([formatRecTime(service.cooldownUntil ?? 0)])),
        ];
      case RecommendEmptyReason.neverSynced:
        return [
          _buildText(context, 'recommendNeverSynced'.tr),
          const SizedBox(height: 16),
          FilledButton(onPressed: service.startInitialSync, child: Text('recommendStartSync'.tr)),
          ..._buildError(context, service),
        ];
      case RecommendEmptyReason.syncUnfinished:
        return [
          _buildText(context, 'recommendSyncUnfinished'.tr),
          const SizedBox(height: 16),
          FilledButton(onPressed: service.startInitialSync, child: Text('recommendContinueSync'.tr)),
          ..._buildError(context, service),
        ];
      case RecommendEmptyReason.notEnoughFavorites:
        return [
          _buildText(context, 'recommendNotEnoughFavorites'.trArgs(['${RecConstants.minPositives}'])),
          ..._buildError(context, service),
        ];
      case RecommendEmptyReason.noCandidates:
        return [
          _buildText(context, 'recommendNoCandidates'.tr),
          ..._buildError(context, service),
        ];
    }
  }

  List<Widget> _buildError(BuildContext context, RecommendService service) {
    return [
      if (service.lastError != null) ...[
        const SizedBox(height: 16),
        Text(
          '${'recommendRefreshFailed'.tr}: ${service.lastError}',
          maxLines: 5,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 12, color: UIConfig.alertColor(context)),
        ),
      ],
    ];
  }

  Widget _buildText(BuildContext context, String text) {
    return Text(text, textAlign: TextAlign.center, style: TextStyle(color: UIConfig.loadingStateIndicatorButtonColor(context)));
  }
}
