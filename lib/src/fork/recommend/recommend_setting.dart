import 'dart:convert';

import 'package:get/get.dart';
import 'package:jhentai/src/enum/config_enum.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/service/jh_service.dart';
import 'package:jhentai/src/service/log.dart';

RecommendSetting recommendSetting = RecommendSetting();

class RecommendSetting with JHLifeCircleBeanWithConfigStorage implements JHLifeCircleBean {
  /// Never shorter than the time a candidate needs to count as a negative
  static const List<int> retentionDaysOptions = [21, 30, 60];
  static const List<int> maxPagesPerRefreshOptions = [4, 8, 16];
  static const List<int> coversPerRefreshOptions = [150, 300, 600];

  /// At app start, see [RecommendService.autoRefreshIfDue]
  RxBool autoRefresh = true.obs;
  RxInt retentionDays = 30.obs;
  RxInt maxPagesPerRefresh = RecConstants.defaultFeedPagesPerRefresh.obs;
  RxBool creatorBacklog = true.obs;

  /// Whether covers are looked at and count in the ranking
  RxBool useCovers = true.obs;
  RxInt coversPerRefresh = RecConstants.defaultCoversPerRefresh.obs;

  @override
  ConfigEnum get configEnum => ConfigEnum.recommendSetting;

  @override
  void applyBeanConfig(String configString) {
    Map map = jsonDecode(configString);

    /// Other values than the options would break the dropdowns
    dynamic retentionDays = map['retentionDays'];
    dynamic maxPagesPerRefresh = map['maxPagesPerRefresh'];
    dynamic coversPerRefresh = map['coversPerRefresh'];

    autoRefresh.value = map['autoRefresh'] ?? autoRefresh.value;
    this.retentionDays.value = retentionDaysOptions.contains(retentionDays) ? retentionDays : this.retentionDays.value;
    this.maxPagesPerRefresh.value = maxPagesPerRefreshOptions.contains(maxPagesPerRefresh) ? maxPagesPerRefresh : this.maxPagesPerRefresh.value;
    creatorBacklog.value = map['creatorBacklog'] ?? creatorBacklog.value;
    useCovers.value = map['useCovers'] ?? useCovers.value;
    this.coversPerRefresh.value = coversPerRefreshOptions.contains(coversPerRefresh) ? coversPerRefresh : this.coversPerRefresh.value;
  }

  @override
  String toConfigString() {
    return jsonEncode({
      'autoRefresh': autoRefresh.value,
      'retentionDays': retentionDays.value,
      'maxPagesPerRefresh': maxPagesPerRefresh.value,
      'creatorBacklog': creatorBacklog.value,
      'useCovers': useCovers.value,
      'coversPerRefresh': coversPerRefresh.value,
    });
  }

  @override
  Future<void> doInitBean() async {}

  @override
  void doAfterBeanReady() {}

  Future<void> saveAutoRefresh(bool value) async {
    log.debug('saveAutoRefresh:$value');
    autoRefresh.value = value;
    await saveBeanConfig();
  }

  Future<void> saveRetentionDays(int value) async {
    log.debug('saveRetentionDays:$value');
    retentionDays.value = value;
    await saveBeanConfig();
  }

  Future<void> saveMaxPagesPerRefresh(int value) async {
    log.debug('saveMaxPagesPerRefresh:$value');
    maxPagesPerRefresh.value = value;
    await saveBeanConfig();
  }

  Future<void> saveCreatorBacklog(bool value) async {
    log.debug('saveCreatorBacklog:$value');
    creatorBacklog.value = value;
    await saveBeanConfig();
  }

  Future<void> saveUseCovers(bool value) async {
    log.debug('saveUseCovers:$value');
    useCovers.value = value;
    await saveBeanConfig();
  }

  Future<void> saveCoversPerRefresh(int value) async {
    log.debug('saveCoversPerRefresh:$value');
    coversPerRefresh.value = value;
    await saveBeanConfig();
  }
}
