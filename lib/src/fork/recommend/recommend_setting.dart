import 'dart:convert';
import 'dart:io';

import 'package:get/get.dart';
import 'package:jhentai/src/enum/config_enum.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_backend.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/service/jh_service.dart';
import 'package:jhentai/src/service/log.dart';

RecommendSetting recommendSetting = RecommendSetting();

class RecommendSetting with JHLifeCircleBeanWithConfigStorage implements JHLifeCircleBean {
  /// Never shorter than the time a candidate needs to count as a negative
  static const List<int> retentionDaysOptions = [21, 30, 60];
  static const List<int> maxPagesPerRefreshOptions = [4, 8, 16];

  /// 0: old works are neither shown nor looked for
  static const List<int> oldWorkIntervalOptions = [0, 20, 10, 5];
  static const List<int> coversPerRefreshOptions = [150, 300, 600];
  static const List<int> coverThreadsOptions = [2, 4];

  final List<RecCoverBackend> coverBackendOptions;

  /// At app start, see [RecommendService.autoRefreshIfDue]
  RxBool autoRefresh = true.obs;
  RxInt retentionDays = 30.obs;
  RxInt maxPagesPerRefresh = RecConstants.defaultFeedPagesPerRefresh.obs;
  RxBool creatorBacklog = true.obs;

  /// At most one old work in this many places of the list, see [arrangeRanking]
  RxInt oldWorkInterval = RecConstants.defaultOldWorkInterval.obs;

  /// Whether covers are looked at and count in the ranking
  RxBool useCovers = true.obs;
  RxInt coversPerRefresh = RecConstants.defaultCoversPerRefresh.obs;

  /// [RecCoverModelSpec.id], null if none was ever chosen. See [RecCoverModelStore.active] for the one that is used.
  RxnString coverModel = RxnString();
  Rx<RecCoverBackend> coverBackend = RecCoverBackend.cpu.obs;
  RxInt coverThreads = RecConstants.defaultCoverThreads.obs;

  RecommendSetting({String? operatingSystem}) : coverBackendOptions = RecCoverBackend.offeredOn(operatingSystem ?? Platform.operatingSystem);

  @override
  ConfigEnum get configEnum => ConfigEnum.recommendSetting;

  @override
  void applyBeanConfig(String configString) {
    Map map = jsonDecode(configString);

    /// Other values than the options would break the dropdowns
    dynamic retentionDays = map['retentionDays'];
    dynamic maxPagesPerRefresh = map['maxPagesPerRefresh'];
    dynamic oldWorkInterval = map['oldWorkInterval'];
    dynamic coversPerRefresh = map['coversPerRefresh'];
    dynamic coverModel = map['coverModel'];
    dynamic coverThreads = map['coverThreads'];

    autoRefresh.value = map['autoRefresh'] ?? autoRefresh.value;
    this.retentionDays.value = retentionDaysOptions.contains(retentionDays) ? retentionDays : this.retentionDays.value;
    this.maxPagesPerRefresh.value = maxPagesPerRefreshOptions.contains(maxPagesPerRefresh) ? maxPagesPerRefresh : this.maxPagesPerRefresh.value;
    creatorBacklog.value = map['creatorBacklog'] ?? creatorBacklog.value;
    this.oldWorkInterval.value = oldWorkIntervalOptions.contains(oldWorkInterval) ? oldWorkInterval : this.oldWorkInterval.value;
    useCovers.value = map['useCovers'] ?? useCovers.value;
    this.coversPerRefresh.value = coversPerRefreshOptions.contains(coversPerRefresh) ? coversPerRefresh : this.coversPerRefresh.value;
    this.coverModel.value = coverModel is String ? coverModel : this.coverModel.value;
    RecCoverBackend coverBackend = RecCoverBackend.values.where((backend) => backend.name == map['coverBackend']).firstOrNull ?? this.coverBackend.value;

    /// One of another platform is the CPU here
    this.coverBackend.value = coverBackendOptions.contains(coverBackend) ? coverBackend : RecCoverBackend.cpu;
    this.coverThreads.value = coverThreadsOptions.contains(coverThreads) ? coverThreads : this.coverThreads.value;
  }

  @override
  String toConfigString() {
    return jsonEncode({
      'autoRefresh': autoRefresh.value,
      'retentionDays': retentionDays.value,
      'maxPagesPerRefresh': maxPagesPerRefresh.value,
      'creatorBacklog': creatorBacklog.value,
      'oldWorkInterval': oldWorkInterval.value,
      'useCovers': useCovers.value,
      'coversPerRefresh': coversPerRefresh.value,
      'coverModel': coverModel.value,
      'coverBackend': coverBackend.value.name,
      'coverThreads': coverThreads.value,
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

  Future<void> saveOldWorkInterval(int value) async {
    log.debug('saveOldWorkInterval:$value');
    oldWorkInterval.value = value;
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

  Future<void> saveCoverModel(String value) async {
    log.debug('saveCoverModel:$value');
    coverModel.value = value;
    await saveBeanConfig();
  }

  Future<void> saveCoverBackend(RecCoverBackend value) async {
    log.debug('saveCoverBackend:$value');
    coverBackend.value = value;
    await saveBeanConfig();
  }

  Future<void> saveCoverThreads(int value) async {
    log.debug('saveCoverThreads:$value');
    coverThreads.value = value;
    await saveBeanConfig();
  }
}
