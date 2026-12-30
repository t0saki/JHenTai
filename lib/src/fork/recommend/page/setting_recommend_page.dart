import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/config/ui_config.dart';
import 'package:jhentai/src/extension/widget_extension.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_service_builder.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_taste_dialog.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_text.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_transfer.dart';
import 'package:jhentai/src/fork/recommend/page/setting_recommend_covers.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_scorer.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/fork/recommend/recommend_setting.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/utils/toast_util.dart';
import 'package:jhentai/src/widget/eh_alert_dialog.dart';

class SettingRecommendPage extends StatelessWidget {
  const SettingRecommendPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(centerTitle: true, title: Text('recommend'.tr)),
      body: SafeArea(
        child: RecommendServiceBuilder(
          builder: (context, service) => ListView(
            padding: const EdgeInsets.only(top: 16),
            children: [
              _buildStatus(context, service),
              _buildFavorites(service.stats),
              _buildModel(service.modelMeta),
              _buildCandidates(service.stats),
              _buildLastRefresh(service.stats),
              const Divider(),
              _buildAutoRefresh(),
              _buildRetentionDays(),
              _buildMaxPagesPerRefresh(),
              _buildOldWorkInterval(service),
              const Divider(),
              SettingRecommendCovers(service: service),
              const Divider(),
              ..._buildActions(context, service),
            ],
          ).withListTileTheme(context),
        ),
      ),
    );
  }

  Widget _buildStatus(BuildContext context, RecommendService service) {
    int? cooldownUntil = service.cooldownUntil;
    String text;
    if (service.isRunning) {
      text = describeRecProgress(service);
    } else if (cooldownUntil != null) {
      text = 'recommendCoolingDown'.trArgs([formatRecTime(cooldownUntil)]);
    } else if (service.lastError != null) {
      text = '${'recommendRefreshFailed'.tr}: ${service.lastError}';
    } else {
      text = 'recommendIdle'.tr;
    }

    return ListTile(
      title: Text('recommendStatus'.tr),
      subtitle: Text(text, maxLines: 5, overflow: TextOverflow.ellipsis),
      trailing: service.isRunning ? TextButton(onPressed: service.cancel, child: Text('stop'.tr)) : null,
    );
  }

  Widget _buildFavorites(RecStats stats) {
    int? syncedAt = stats.favoritesSyncedAt;
    return ListTile(
      title: Text('recommendFavoritesSynced'.tr),
      subtitle: Text(syncedAt == null ? 'recommendNeverDone'.tr : 'recommendSyncedAt'.trArgs([formatRecTime(syncedAt)])),
      trailing: Text([stats.favorites, if (stats.siteFavorites != null) stats.siteFavorites!].map(formatRecCount).join(' / ')),
    );
  }

  Widget _buildModel(RecModelMeta? meta) {
    return ListTile(
      title: Text('recommendModel'.tr),
      subtitle: Text(
        meta == null
            ? 'recommendNoModel'.tr
            : 'recommendModelDetail'.trArgs([
                formatRecTime(meta.trainedAt),
                formatRecCount(meta.nPos),
                formatRecCount(meta.nNeg),
                formatRecCount(meta.nFeatures),
              ]),
      ),
    );
  }

  Widget _buildCandidates(RecStats stats) {
    return ListTile(title: Text('recommendCandidates'.tr), trailing: Text(formatRecCount(stats.candidates)));
  }

  Widget _buildLastRefresh(RecStats stats) {
    return ListTile(
      title: Text('recommendLastRefresh'.tr),
      trailing: Text(stats.lastRefreshAt == null ? 'recommendNeverDone'.tr : formatRecTime(stats.lastRefreshAt!)),
    );
  }

  Widget _buildAutoRefresh() {
    return Obx(
      () => SwitchListTile(
        title: Text('recommendAutoRefresh'.tr),
        subtitle: Text('recommendAutoRefreshHint'.tr),
        value: recommendSetting.autoRefresh.value,
        onChanged: recommendSetting.saveAutoRefresh,
      ),
    );
  }

  Widget _buildRetentionDays() {
    return _buildDropdown(
      title: 'recommendRetentionDays'.tr,
      value: recommendSetting.retentionDays,
      options: RecommendSetting.retentionDaysOptions,
      describe: (days) => 'recommendDays'.trArgs(['$days']),
      onChanged: recommendSetting.saveRetentionDays,
    );
  }

  Widget _buildMaxPagesPerRefresh() {
    return _buildDropdown(
      title: 'recommendMaxPages'.tr,
      value: recommendSetting.maxPagesPerRefresh,
      options: RecommendSetting.maxPagesPerRefreshOptions,
      describe: (pages) => '$pages',
      onChanged: recommendSetting.saveMaxPagesPerRefresh,
    );
  }

  Widget _buildOldWorkInterval(RecommendService service) {
    return _buildDropdown(
      title: 'recommendOldWorks'.tr,
      subtitle: 'recommendOldWorksHint'.trArgs(['${RecConstants.oldWorksPerCreator}']),
      value: recommendSetting.oldWorkInterval,
      options: RecommendSetting.oldWorkIntervalOptions,
      describe: (interval) => interval == 0 ? 'recommendOldWorksNone'.tr : 'recommendOldWorksEvery'.trArgs(['$interval']),
      onChanged: service.setOldWorkInterval,
    );
  }

  Widget _buildDropdown({
    required String title,
    String? subtitle,
    required RxInt value,
    required List<int> options,
    required String Function(int option) describe,
    required ValueChanged<int> onChanged,
  }) {
    return Obx(
      () => ListTile(
        title: Text(title),
        subtitle: subtitle == null ? null : Text(subtitle),
        trailing: DropdownButton<int>(
          value: value.value,
          elevation: 4,
          alignment: AlignmentDirectional.centerEnd,
          onChanged: (int? newValue) => onChanged(newValue!),
          items: [for (int option in options) DropdownMenuItem(value: option, child: Text(describe(option)))],
        ),
      ),
    );
  }

  List<Widget> _buildActions(BuildContext context, RecommendService service) {
    bool isIdle = !service.isRunning && service.transferStep == null;
    return [
      ListTile(
        title: Text('recommendRefreshNow'.tr),
        enabled: isIdle,
        onTap: () async => _report(await service.refresh(manual: true)),
      ),
      ListTile(
        title: Text('recommendFullResync'.tr),
        subtitle: Text('recommendFullResyncHint'.tr),
        enabled: isIdle,
        onTap: () => _resyncFavorites(service),
      ),
      ListTile(
        title: Text('recommendRetrain'.tr),
        enabled: isIdle,
        onTap: () async {
          RecRunResult result = await service.retrain();
          result == RecRunResult.completed ? toast('success'.tr) : _report(result);
        },
      ),
      ListTile(
        title: Text('recommendTaste'.tr),
        trailing: const Icon(Icons.keyboard_arrow_right),
        onTap: () => _showTaste(service),
      ),
      RecommendTransfer(service: service),
      ListTile(
        title: Text('recommendClear'.tr, style: TextStyle(color: UIConfig.alertColor(context))),
        enabled: service.transferStep == null,
        onTap: () => _clear(service),
      ),
    ];
  }

  /// Says why nothing happened. Progress, cooldown and errors are in the status block.
  void _report(RecRunResult result) {
    String? message = switch (result) {
      RecRunResult.notLoggedIn => 'needLoginToOperate'.tr,
      RecRunResult.needsInitialSync => 'recommendSyncFirst'.tr,
      RecRunResult.notEnoughFavorites => 'recommendNotEnoughFavorites'.trArgs(['${RecConstants.minPositives}']),
      RecRunResult.busy => 'recommendBusy'.tr,
      RecRunResult.failed => 'recommendRefreshFailed'.tr,
      RecRunResult.completed || RecRunResult.cancelled || RecRunResult.coolingDown => null,
    };
    if (message != null) {
      toast(message, isShort: false);
    }
  }

  Future<void> _resyncFavorites(RecommendService service) async {
    if (await Get.dialog(EHDialog(title: '${'recommendFullResync'.tr}?', content: 'recommendFullResyncConfirm'.tr)) == true) {
      _report(await service.fullResyncFavorites());
    }
  }

  Future<void> _showTaste(RecommendService service) async {
    try {
      ({List<RecFeatureWeight> positive, List<RecFeatureWeight> negative}) features = await service.topFeatures();
      List<RecFeatureText> positive = await describeRecFeatures(features.positive);
      List<RecFeatureText> negative = await describeRecFeatures(features.negative);
      await Get.dialog(RecommendTasteDialog(positive: positive, negative: negative));
    } catch (e, s) {
      log.error('Show the taste failed', e, s);
      toast('failed'.tr);
    }
  }

  Future<void> _clear(RecommendService service) async {
    if (await Get.dialog(EHDialog(title: '${'recommendClear'.tr}?', content: 'recommendClearConfirm'.tr)) != true) {
      return;
    }
    try {
      await service.resetAll();
      toast('success'.tr);
    } catch (e, s) {
      log.error('Clear the recommender failed', e, s);
      toast('failed'.tr);
    }
  }
}
