import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener, AppLifecycleState;
import 'package:get/get.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_backend.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_branch.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_fusion.dart';
import 'package:jhentai/src/fork/recommend/cover/rec_cover_spec.dart';
import 'package:jhentai/src/fork/recommend/rec_background.dart';
import 'package:jhentai/src/fork/recommend/rec_constants.dart';
import 'package:jhentai/src/fork/recommend/rec_dao.dart';
import 'package:jhentai/src/fork/recommend/rec_favorite_sync.dart';
import 'package:jhentai/src/fork/recommend/rec_features.dart';
import 'package:jhentai/src/fork/recommend/rec_feed_config.dart';
import 'package:jhentai/src/fork/recommend/rec_feed_crawl.dart';
import 'package:jhentai/src/fork/recommend/rec_gallery_convert.dart';
import 'package:jhentai/src/fork/recommend/rec_item.dart';
import 'package:jhentai/src/fork/recommend/rec_metadata_sync.dart';
import 'package:jhentai/src/fork/recommend/rec_ranking.dart';
import 'package:jhentai/src/fork/recommend/rec_request_gate.dart';
import 'package:jhentai/src/fork/recommend/rec_scorer.dart';
import 'package:jhentai/src/fork/recommend/rec_site_api.dart';
import 'package:jhentai/src/fork/recommend/rec_sync_common.dart';
import 'package:jhentai/src/fork/recommend/rec_training_set.dart';
import 'package:jhentai/src/fork/recommend/recommend_setting.dart';
import 'package:jhentai/src/fork/recommend/transfer/rec_transfer.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/network/eh_request.dart';
import 'package:jhentai/src/service/jh_service.dart';
import 'package:jhentai/src/service/local_block_rule_service.dart';
import 'package:jhentai/src/service/local_config_service.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/setting/user_setting.dart';

RecommendService recommendService = RecommendService();

enum RecPhase { idle, syncingFavorites, crawlingFeed, fetchingMetadata, training, scoring, embeddingCovers, coolingDown, error }

/// How a run ended
enum RecRunResult {
  completed,

  /// By [RecommendService.cancel], a logout or a reset. What was stored stays valid.
  cancelled,

  /// See [RecommendService.lastError]
  failed,

  /// The site refuses requests until [RecommendService.cooldownUntil]
  coolingDown,
  notLoggedIn,

  /// The first sync takes half an hour of requests, only [RecommendService.startInitialSync] begins it
  needsInitialSync,

  /// Fewer than [RecConstants.minPositives] favorites with metadata, nothing was trained
  notEnoughFavorites,

  /// Another run is under way, this one didn't start
  busy,
}

/// What the status block shows. Times are unix seconds.
class RecStats {
  /// Synced favorites, and how many of them have metadata
  final int favorites;
  final int trainableFavorites;

  /// Number of favorites according to the site, null when unknown
  final int? siteFavorites;

  /// Galleries that can be shown, with or without a score
  final int candidates;

  /// Favorites and candidates gdata is still to be asked for
  final int missingMetadata;

  /// Null before the first full sync
  final int? favoritesSyncedAt;

  /// Whether a full favorites walk is under way or due, the next refresh goes on with it
  final bool isFavoriteWalkPending;
  final int? lastRefreshAt;
  final RecCoverStats covers;

  const RecStats({
    this.favorites = 0,
    this.trainableFavorites = 0,
    this.siteFavorites,
    this.candidates = 0,
    this.missingMetadata = 0,
    this.favoritesSyncedAt,
    this.isFavoriteWalkPending = false,
    this.lastRefreshAt,
    this.covers = const RecCoverStats(),
  });

  bool get isInitialSyncDone => favoritesSyncedAt != null;
}

/// [score] is the tag score plus what the cover adds. [display] is [score] plus the bonus for new uploads, the list is arranged by it. [isOld]: see
/// [RecCandidate.isOldWork].
typedef RecRankedGallery = ({RecGallery gallery, double score, double display, bool isOld});

/// [cover] is the part of [score] that comes from the cover, null if the cover doesn't count
typedef RecExplanation = ({double score, double? cover, List<RecFeatureWeight> positive, List<RecFeatureWeight> negative});

enum RecCoverModelState { notInstalled, installed, inUse }

enum RecCoverDownloadStep {
  downloading,

  /// For the end of a run
  waiting,

  /// Can't be cancelled any more
  checking,
}

/// [progress] is null after [RecCoverDownloadStep.downloading]
typedef RecCoverModelDownload = ({RecCoverModelSpec model, RecCoverDownloadStep step, RecSyncProgress? progress});

enum RecTransferStep { exporting, importing }

typedef RecTrainer = Future<TrainingOutput> Function(TrainingInput input);

/// Runs the recommender: decides when to sync, train and score, and answers what the pages ask.
///
/// Everything that takes long or changes the data as a whole is a run, there is at most one at a time. Everything belongs to one account:
/// methods wait until the data of another one is wiped.
class RecommendService extends GetxController with JHLifeCircleBeanErrorCatch implements JHLifeCircleBean {
  /// [phase], [progress], [isRunning], [lastError], [cooldownUntil], [transferStep]
  static const String statusId = 'recommendStatusId';

  /// [stats], [modelMeta]
  static const String statsId = 'recommendStatsId';

  /// [buildRanking] may return something else now
  static const String rankingId = 'recommendRankingId';

  /// [coverModels], [coverDownload]
  static const String coverModelsId = 'recommendCoverModelsId';

  /// What was built from [buildRanking] before is obsolete: other account, other feed, other share of old works, or everything was deleted
  static const String resetId = 'recommendResetId';

  static const String feedConfigKey = RecFeedConfig.key;

  static const int _rankingChunk = 500;

  static const int _maxCoverErrorLength = 200;

  final RecDao _dao;
  final RecRequestGate _gate;
  final RecFavoriteSync _favoriteSync;
  final RecMetadataSync _metadataSync;
  final RecFeedCrawl _feedCrawl;
  final RecCoverBranch _coverBranch;
  late final RecTransfer _transfer;
  final int? Function() _memberId;
  final Future<Uint8List> Function() _loadBackground;
  final RecTrainer _train;
  final Duration _autoRefreshDelay;
  final String _operatingSystem;
  final Stream<AppLifecycleState> _lifecycle;

  RecPhase _phase = RecPhase.idle;
  RecSyncProgress? _progress;
  String? _lastError;
  RecStopReason? _lastErrorReason;
  int? _cooldownUntil;
  RecStats _stats = const RecStats();
  RecModelMeta? _modelMeta;
  RecModel? _model;

  Future<RecRunResult>? _running;

  /// False for a run without requests, a refresh can't join it
  bool _isRunRefresh = false;
  RecCancelToken? _cancelToken;

  /// Ends only the covers of the current run
  RecCancelToken? _coverCancelToken;

  RecCoverModelDownload? _coverDownload;
  RecCancelToken? _coverDownloadToken;

  /// Only known on iOS, see [_onLifecycleChanged]
  bool _isInBackground = false;

  RecTransferStep? _transferStep;

  /// Ends with the import under way, null without one
  Future<void>? _import;

  Future<void>? _finishing;

  /// Ends with the changes of the feed that have begun
  Future<void> _feedChange = Future.value();

  /// The account the current run works for
  int? _runMember;

  /// The account [_dao] is known to belong to
  int? _preparedMember;
  Future<void>? _accountSwitch;
  Future<void> _exclusiveTail = Future.value();

  /// Counts wipes, to tell that something was read before one
  int _dataEpoch = 0;

  /// Counts edits of the feed
  int _feedGeneration = 0;

  /// Counts calls of [cancel]
  int _cancelCount = 0;

  RecommendService({
    RecDao? dao,
    RecRequestGate? gate,
    RecFavoriteSync? favoriteSync,
    RecMetadataSync? metadataSync,
    RecFeedCrawl? feedCrawl,
    RecCoverBranch? coverBranch,
    RecTransfer? transfer,
    int? Function()? memberId,
    Future<Uint8List> Function()? loadBackground,
    RecTrainer? train,
    Duration autoRefreshDelay = const Duration(seconds: 20),
    String? operatingSystem,
    Stream<AppLifecycleState>? lifecycle,
  })  : _dao = dao ?? recDao,
        _gate = gate ?? recRequestGate,
        _favoriteSync = favoriteSync ?? recFavoriteSync,
        _metadataSync = metadataSync ?? recMetadataSync,
        _feedCrawl = feedCrawl ?? recFeedCrawl,
        _coverBranch = coverBranch ?? RecCoverBranch(dao: dao ?? recDao),
        _memberId = memberId ?? (() => userSetting.ipbMemberId.value),
        _loadBackground = loadBackground ?? loadBackgroundGz,
        _train = train ?? trainModelInIsolate,
        _autoRefreshDelay = autoRefreshDelay,
        _operatingSystem = operatingSystem ?? Platform.operatingSystem,
        _lifecycle = lifecycle ?? _appLifecycle() {
    _transfer = transfer ?? RecTransfer(dao: _dao, coverBranch: _coverBranch);
  }

  /// Listens to the app only while someone listens to it
  static Stream<AppLifecycleState> _appLifecycle() {
    late AppLifecycleListener listener;
    late StreamController<AppLifecycleState> controller;
    controller = StreamController(
      onListen: () => listener = AppLifecycleListener(onStateChange: controller.add),
      onCancel: () => listener.dispose(),
    );
    return controller.stream;
  }

  /// Never stays at [RecPhase.coolingDown] after the cooldown
  RecPhase get phase => _phase == RecPhase.coolingDown && cooldownUntil == null ? RecPhase.idle : _phase;

  /// Of the current phase. Favorites, galleries or pages, null when there is nothing to count.
  RecSyncProgress? get progress => _progress;

  bool get isRunning => _running != null;

  /// Technical text, from the last run if it failed
  String? get lastError => _lastError;

  /// Null if the last run didn't fail or failed for another reason than a request
  RecStopReason? get lastErrorReason => _lastErrorReason;

  /// Unix seconds, null when requests are allowed
  int? get cooldownUntil => (_cooldownUntil ?? 0) > _gate.nowSeconds ? _cooldownUntil : null;

  RecStats get stats => _stats;

  /// Null if nothing is exported or imported
  RecTransferStep? get transferStep => _transferStep;

  /// Null while there is no model
  RecModelMeta? get modelMeta => _modelMeta;

  static SearchConfig defaultFeed() => RecFeedConfig.defaultFeed();

  @override
  List<JHLifeCircleBean> get initDependencies => super.initDependencies..addAll([localConfigService, userSetting, recommendSetting, ehRequest]);

  @override
  Future<void> doInitBean() async {
    Get.put(this, permanent: true);

    /// listen to login and logout
    ever(userSetting.ipbMemberId, (_) => onAccountChanged());

    if (_operatingSystem == 'ios') {
      _lifecycle.listen(_onLifecycleChanged);
    }

    /// Not after the start: the pages read the feed as soon as they are there
    int? member = _memberId();
    if (member == null || await _dao.getKvInt(RecKvKeys.memberId) == member) {
      await _transfer.finishImport();
    }
  }

  /// See [RecTransfer.finishImport], usually there is nothing to do. Never two at a time: the later one could write the feed of the import over a
  /// newer one.
  Future<void> _finishImport() {
    return _finishing ??= () async {
      if (await _transfer.finishImport()) {
        update([rankingId, resetId, coverModelsId]);
      }
    }()
        .whenComplete(() => _finishing = null);
  }

  /// iOS suspends an app soon after it left the foreground, and often ends it while it is suspended. If the cover model is in use then, the next
  /// start takes that for a crash. So the covers end after the one at hand, and the next refresh goes on with the rest. That may take too long,
  /// and other uses of the model don't end, so nothing is recorded meanwhile.
  void _onLifecycleChanged(AppLifecycleState state) {
    /// The app is also about to end when it is detached
    _isInBackground = state == AppLifecycleState.paused || state == AppLifecycleState.detached;
    if (_isInBackground) {
      _coverCancelToken?.cancel();
    }
    _coverBranch.setSuspended(_isInBackground).catchError((Object e, StackTrace s) => log.error('Suspend the record of the cover model failed', e, s));
  }

  @override
  Future<void> doAfterBeanReady() async {
    /// Other services send their requests right after the start
    Timer(_autoRefreshDelay, autoRefreshIfDue);
    try {
      await _coverBranch.noteUnfinishedStart();
      await _coverBranch.models.deletePartialFiles();
    } catch (e, s) {
      log.error('Clean up the covers failed', e, s);
    }
    await _transfer.deleteLeftovers();
    try {
      await _transfer.deleteSavedCopy();
    } catch (e, s) {
      log.error('Delete the copy of a saved export failed', RecTransfer.describeSafely(e), s);
    }
    await _loadState();
  }

  /// Without ids, [GetxController.update] would call [refresh], which means something else here
  @override
  void update([List<Object>? ids, bool condition = true]) {
    if (ids != null) {
      super.update(ids, condition);
    } else if (condition) {
      super.refresh();
      super.update([statusId, statsId, rankingId, resetId]);
    }
  }

  // ---------------------------------------------------------------- runs

  /// Brings everything up to date: favorites, feed, metadata, model, scores. Joins a refresh that is already under way and waits for
  /// the end of any other run. Never throws.
  ///
  /// It doesn't begin the first full favorites sync. Only with [manual] it goes on with an interrupted one.
  @override
  Future<RecRunResult> refresh({bool manual = false}) {
    return _refreshToJoin(() => refresh(manual: manual)) ??
        _start((run) => _refresh(run, mayBeginInitialSync: false, mayContinueInitialSync: manual));
  }

  /// The explicit first run, ~30 minutes for 19,000 favorites. Can be interrupted at any time, calling it again goes on.
  Future<RecRunResult> startInitialSync() {
    return _refreshToJoin(startInitialSync) ?? _start((run) => _refresh(run, mayBeginInitialSync: true, mayContinueInitialSync: true));
  }

  /// Null if nothing is running. Several calls of [again] end up in one run: the first one starts it, the others join.
  Future<RecRunResult>? _refreshToJoin(Future<RecRunResult> Function() again) {
    if (_running == null || _isRunRefresh) {
      return _running;
    }
    int cancelCount = _cancelCount;
    return _running!.then((_) async => cancelCount == _cancelCount ? await again() : RecRunResult.cancelled);
  }

  /// A refresh that looks at all favorites again, to find those removed elsewhere
  Future<RecRunResult> fullResyncFavorites() async {
    if (isRunning) {
      return RecRunResult.busy;
    }
    return _start((run) => _refresh(run, mayBeginInitialSync: true, mayContinueInitialSync: true, forceFull: true));
  }

  /// Trains whether due or not and scores all candidates. Sends no requests.
  Future<RecRunResult> retrain() async {
    if (isRunning) {
      return RecRunResult.busy;
    }
    return _start(isRefresh: false, (run) async {
      if (!await _trainModel(run, force: true)) {
        return RecRunResult.notEnoughFavorites;
      }
      await _scoreCandidates(run);
      return RecRunResult.completed;
    });
  }

  /// Ends the current run before its next request or step, and drops a refresh that waits for its end. What it stored stays valid.
  void cancel() {
    _cancelCount++;
    _cancelToken?.cancel();
  }

  /// Deletes everything but a running cooldown. The next sync is a first one again.
  Future<void> resetAll() async {
    cancel();
    await _exclusively(() => _wipe(_memberId()));
    await _loadState();
    update([rankingId, resetId]);
  }

  /// Runs once after the app start
  @visibleForTesting
  Future<void> autoRefreshIfDue() async {
    try {
      if (recommendSetting.autoRefresh.isFalse || isRunning || await _ensureAccount() == null) {
        return;
      }

      int now = _gate.nowSeconds;
      if (!isAutoRefreshDue(
        now: now,
        favoritesSyncedAt: await _dao.getKvInt(RecKvKeys.favFullDoneAt),
        lastRefreshAt: await _dao.getKvInt(RecKvKeys.lastRefreshAt),
        lastAutoRefreshAt: await _dao.getKvInt(RecKvKeys.lastAutoRefreshAt),
      )) {
        return;
      }
      await _dao.setKvInt(RecKvKeys.lastAutoRefreshAt, now);
      log.info('Recommender refreshes automatically');
      await refresh();
    } catch (e, s) {
      log.error('Automatic refresh of the recommender failed', e, s);
    }
  }

  /// A time in the future was written with a wrong clock and doesn't count
  static bool isAutoRefreshDue({required int now, required int? favoritesSyncedAt, required int? lastRefreshAt, required int? lastAutoRefreshAt}) {
    bool isOlderThan(int? time, int seconds) => time == null || time > now || now - time > seconds;

    return favoritesSyncedAt != null &&
        isOlderThan(lastRefreshAt, RecConstants.autoRefreshIntervalSeconds) &&
        isOlderThan(lastAutoRefreshAt, RecConstants.autoRefreshRetrySeconds);
  }

  static bool isTrainingDue({
    required RecModelMeta? meta,
    required bool isInitialSyncDone,
    required int trainable,
    required int favoriteChanges,
    required int now,
  }) {
    if (trainable < RecConstants.minPositives) {
      return false;
    }
    if (meta == null) {
      return isInitialSyncDone;
    }
    return favoriteChanges >= RecConstants.retrainAfterFavoriteChanges ||

        /// Favorites that had no metadata yet at the last training
        trainable - meta.nPos >= RecConstants.retrainAfterFavoriteChanges ||
        now - meta.trainedAt > RecConstants.retrainAfterSeconds ||

        /// Trained with a wrong clock
        meta.trainedAt > now;
  }

  /// Candidates first seen before this may go. Each one first has to be a negative of at least one training, once there is a model. Old works never
  /// are, but they wait just as long.
  static int pruneBefore({required int now, required int retentionDays, required int? trainedAt}) {
    int expired = now - retentionDays * RecConstants.secondsPerDay;
    return trainedAt == null ? expired : math.min(expired, trainedAt - RecConstants.observedNegativeAgeSeconds);
  }

  Future<RecRunResult> _start(Future<RecRunResult> Function(_Run run) body, {bool isRefresh = true}) {
    RecCancelToken token = RecCancelToken();
    _cancelToken = token;
    _isRunRefresh = isRefresh;
    _lastError = null;
    _lastErrorReason = null;

    Future<RecRunResult> result = _execute(token, body).whenComplete(() {
      _running = null;
      _cancelToken = null;
      update([statusId]);
    });
    _running = result;
    update([statusId]);
    return result;
  }

  Future<RecRunResult> _execute(RecCancelToken token, Future<RecRunResult> Function(_Run run) body) async {
    RecRunResult result;
    try {
      int? member = await _ensureAccount();
      result = member == null
          ? RecRunResult.notLoggedIn
          : await _exclusively(() async {
              _runMember = member;
              try {
                _Run run = _Run(token, () => _memberId() == member);
                run.check();
                await _finishImport();
                return await body(run);
              } finally {
                _runMember = null;
              }
            });
    } on RecSyncException catch (e) {
      result = switch (e.reason) {
        RecStopReason.cancelled => RecRunResult.cancelled,
        RecStopReason.coolingDown => RecRunResult.coolingDown,
        _ => RecRunResult.failed,
      };
      if (result == RecRunResult.failed) {
        _lastError = e.message;
        _lastErrorReason = e.reason;
      }
      log.warning('Recommender run ended early', e);
    } catch (e, s) {
      result = RecRunResult.failed;
      _lastError = e.toString();
      log.error('Recommender run failed', e, s);
    }

    try {
      await _readCooldown();
      await _readStats();
    } catch (e, s) {
      log.error('Read the state of the recommender failed', e, s);
    }
    _progress = null;
    _phase = switch (result) {
      _ when cooldownUntil != null => RecPhase.coolingDown,
      RecRunResult.failed => RecPhase.error,
      _ => RecPhase.idle,
    };
    log.info('Recommender run: ${result.name}');
    return result;
  }

  Future<RecRunResult> _refresh(
    _Run run, {
    required bool mayBeginInitialSync,
    required bool mayContinueInitialSync,
    bool forceFull = false,
  }) async {
    if (await _gate.cooldownUntil() != null) {
      return RecRunResult.coolingDown;
    }

    bool isInitialSyncDone = await _dao.getKvInt(RecKvKeys.favFullDoneAt) != null;
    bool isInitialSyncBegun = await _dao.getKv(RecKvKeys.favFullCursor) != null;
    if (!isInitialSyncDone && !mayBeginInitialSync && !(mayContinueInitialSync && isInitialSyncBegun)) {
      return RecRunResult.needsInitialSync;
    }

    /// Goes round again only if the user edited the feed after it was read
    (Object, StackTrace)? trainingFailure;
    run.coversLeft = recommendSetting.coversPerRefresh.value;
    do {
      run.feedGeneration = null;
      try {
        trainingFailure = await _refreshOnce(run, forceFull: forceFull);
        if (run.feedGeneration == _feedGeneration) {
          /// The covers take minutes and need nothing of the site's pages: if the app is closed meanwhile, the refresh counts nevertheless
          if (trainingFailure == null) {
            await _dao.setKvInt(RecKvKeys.lastRefreshAt, _gate.nowSeconds);
            await _readStats();
          }
          await _processCovers(run);
        }
      } on RecSyncException catch (e) {
        bool isFeedOutdated = run.feedGeneration != null && run.feedGeneration != _feedGeneration;
        if (e.reason != RecStopReason.cancelled || !run.isWanted || !isFeedOutdated) {
          rethrow;
        }
      }
      forceFull = false;
    } while (run.feedGeneration != _feedGeneration);

    if (trainingFailure != null) {
      Error.throwWithStackTrace(trainingFailure.$1, trainingFailure.$2);
    }
    return RecRunResult.completed;
  }

  /// Returns the error of a failed training, everything else was done nevertheless
  Future<(Object, StackTrace)?> _refreshOnce(_Run run, {required bool forceFull}) async {
    _enterPhase(RecPhase.syncingFavorites);
    await _favoriteSync.sync(forceFull: forceFull, onProgress: _onProgress, cancelToken: run.token);
    await _readStats();
    run.check();

    _enterPhase(RecPhase.crawlingFeed);
    run.feedGeneration = _feedGeneration;
    SearchConfig feed = await loadFeed();
    await _feedCrawl.crawl(feed, maxPages: recommendSetting.maxPagesPerRefresh.value, onProgress: _onProgress, cancelToken: run.token);
    await _readStats();
    run.check();

    await _fetchMetadata(run);

    /// New candidates still get a score of the previous model if the training fails
    (Object, StackTrace)? trainingFailure;
    try {
      await _trainModel(run);
    } on RecSyncException {
      rethrow;
    } catch (e, s) {
      log.warning('Recommender training failed, go on with the previous model', e);
      trainingFailure = (e, s);
    }
    await _scoreCandidates(run);

    /// Before the creators are looked at: expired candidates must neither choose them nor keep their works from being found again, a gallery that is
    /// still a candidate is skipped
    await _pruneCandidates(run);

    /// The old works it finds belong in the list of this refresh
    if (await _crawlCreators(run, feed)) {
      await _fetchMetadata(run);
      await _scoreCandidates(run);
    }
    return trainingFailure;
  }

  Future<void> _fetchMetadata(_Run run) async {
    _enterPhase(RecPhase.fetchingMetadata);
    await _metadataSync.sync(onProgress: _onProgress, cancelToken: run.token);
    await _readStats();
    run.check();
  }

  /// Looks for older works of the creators of the best new galleries: a new one is when the user is most likely to want the others. Returns whether
  /// it read anything.
  Future<bool> _crawlCreators(_Run run, SearchConfig feed) async {
    if (recommendSetting.creatorBacklog.isFalse || recommendSetting.oldWorkInterval.value <= 0 || await _loadModel() == null) {
      return false;
    }
    List<String> wanted = creatorsToCrawl(await _buildRanking());
    run.check();

    /// It would switch back to the feed it is given
    if (run.feedGeneration != _feedGeneration) {
      throw const RecSyncException(RecStopReason.cancelled, 'The feed was changed');
    }
    _enterPhase(RecPhase.crawlingFeed);
    FeedCrawlResult result = await _feedCrawl.crawlCreators(feed, wanted: wanted, onProgress: _onProgress, cancelToken: run.token);
    await _readStats();
    run.check();
    return result.pages > 0;
  }

  /// Without duplicates, those of the best galleries first. [ranking] is what [buildRanking] returns, its old works trigger nothing.
  @visibleForTesting
  static List<String> creatorsToCrawl(List<RecRankedGallery> ranking) {
    return {
      for (RecRankedGallery row in ranking.where((row) => !row.isOld).take(RecConstants.creatorTriggerTop)) ...triggerCreators(row.gallery.item.tags),
    }.toList();
  }

  /// Returns false if there are too few favorites. Without [force], only trains when due.
  Future<bool> _trainModel(_Run run, {bool force = false}) async {
    int now = _gate.nowSeconds;
    int trainable = await _dao.countTrainableFavorites();
    int favoriteChanges = await _dao.getKvInt(RecKvKeys.favChanges) ?? 0;
    if (trainable < RecConstants.minPositives) {
      log.info('Not enough favorites to train: $trainable');
      return false;
    }
    if (!force &&
        !isTrainingDue(
          meta: await _dao.loadModelMeta(),
          isInitialSyncDone: await _dao.getKvInt(RecKvKeys.favFullDoneAt) != null,
          trainable: trainable,
          favoriteChanges: favoriteChanges,
          now: now,
        )) {
      return true;
    }

    _enterPhase(RecPhase.training);
    TrainingOutput output = await _train(await _dao.loadTrainingInput(backgroundGz: await _loadBackground(), now: now));
    run.check();

    RecModel model = await _dao.transaction(() async {
      /// Favorites may have changed during the training
      int newChanges = math.max(0, (await _dao.getKvInt(RecKvKeys.favChanges) ?? 0) - favoriteChanges);
      await _dao.setKvInt(RecKvKeys.favChanges, newChanges);
      return _dao.saveModel(output, trainedAt: now);
    });
    _model = model;
    _modelMeta = model.meta;
    log.info('Recommender model ${jsonEncode(model.meta.toJson())}');
    update([statsId]);
    return true;
  }

  Future<void> _scoreCandidates(_Run run) async {
    RecModel? model = await _loadModel();
    if (model == null) {
      return;
    }

    _enterPhase(RecPhase.scoring);
    int done = 0;
    while (true) {
      run.check();
      List<RecItem> items = await _dao.listCandidatesToScore(modelVersion: model.meta.version, limit: RecConstants.scoreBatchSize);
      if (items.isEmpty) {
        break;
      }

      /// Every item gets a score, so it isn't listed again
      await _dao.updateScores({for (RecItem item in items) item.gid: model.score(extractFeatures(item))}, modelVersion: model.meta.version);
      done += items.length;
      _onProgress((done: done, total: null));

      /// Let the UI draw
      await Future.delayed(Duration.zero);
    }
    if (done > 0) {
      log.info('Scored $done candidates with model ${model.meta.version}');
      update([rankingId]);
    }
  }

  /// Only the end of the whole run gets out of here: without the covers everything works as if they were switched off.
  ///
  /// Switching them off ends this quietly, and so does a new feed, which must not wait for minutes. What is left of the budget is for the
  /// next round then. On iOS the background ends it as well.
  Future<void> _processCovers(_Run run) async {
    if (recommendSetting.useCovers.isFalse || _isInBackground) {
      return;
    }

    RecCancelToken token = _coverCancelToken = RecCancelToken();
    unawaited(run.token.whenCancelled.then((_) => token.cancel()));
    int budget = run.coversLeft;
    Object? failure;
    try {
      await _coverBranch.run(
        budget: budget,
        now: _gate.nowSeconds,
        check: () {
          run.check();
          if (token.isCancelled || recommendSetting.useCovers.isFalse || run.feedGeneration != _feedGeneration) {
            throw const RecSyncException(RecStopReason.cancelled, 'The covers were switched off, the feed was changed or the app left the foreground');
          }
        },
        cancelToken: token,
        onEmbedding: () => _enterPhase(RecPhase.embeddingCovers),
        onProgress: (progress) {
          run.coversLeft = budget - progress.done;
          _onProgress(progress);
        },
        onScored: () => update([rankingId]),
      );
    } on RecSyncException catch (e) {
      if (e.reason == RecStopReason.cancelled) {
        run.check();
        log.info('The covers were stopped');
        return;
      }
      failure = e;
      log.warning('Recommender failed to process covers', e);
    } catch (e, s) {
      failure = e;
      log.error('Recommender failed to process covers', e, s);
    } finally {
      _coverCancelToken = null;
    }

    try {
      if (failure == null) {
        await _dao.deleteKv(RecKvKeys.coverLastError);
      } else {
        String text = failure.toString().replaceAll(RegExp(r'\s+'), ' ');
        await _dao.setKv(RecKvKeys.coverLastError, text.length > _maxCoverErrorLength ? '${text.substring(0, _maxCoverErrorLength)}...' : text);
      }
    } catch (e, s) {
      log.error('Record the result of the covers failed', e, s);
    }
  }

  Future<void> _pruneCandidates(_Run run) async {
    run.check();
    int before = pruneBefore(now: _gate.nowSeconds, retentionDays: recommendSetting.retentionDays.value, trainedAt: _modelMeta?.trainedAt);
    int count = await _dao.pruneCandidates(firstSeenBefore: before);
    if (count > 0) {
      log.info('Pruned $count candidates');
      update([rankingId]);
    }
  }

  void _enterPhase(RecPhase phase) {
    _phase = phase;
    _progress = null;
    update([statusId]);
  }

  void _onProgress(RecSyncProgress progress) {
    _progress = progress;
    update([statusId]);
  }

  // ---------------------------------------------------------------- feed

  /// The saved search new galleries are taken from
  Future<SearchConfig> loadFeed() => RecFeedConfig.load();

  /// Saves an edited feed and drops what belongs to the previous one. Then call [refresh]: a run under way starts over with the new feed.
  /// Returns false if it asks the site for the same as before.
  ///
  /// Waits for the end of an import, which replaces the feed as well: otherwise the data of one feed and the other feed could end up together.
  Future<bool> changeFeed(SearchConfig feed) {
    /// Only for one that has begun before: a later one waits for this
    Future<void>? import = _import;
    Future<bool> result = _feedChange.then((_) async {
      await import;
      return await _changeFeed(feed);
    });
    _feedChange = result.then((_) {}, onError: (_) {});
    return result;
  }

  Future<bool> _changeFeed(SearchConfig feed) async {
    await _finishImport();
    String previous = RecFeedCrawl.signatureOf(await loadFeed());
    await RecFeedConfig.write(feed);
    SearchConfig current = await loadFeed();
    if (RecFeedCrawl.signatureOf(current) == previous) {
      return false;
    }
    _feedGeneration++;
    _coverCancelToken?.cancel();

    try {
      if (await _ensureAccount() == null) {
        return true;
      }
      await _feedCrawl.switchFeed(current);
      await _readStats();
      update([rankingId, resetId]);
    } catch (e, s) {
      /// The next crawl notices the change by itself
      log.error('Switch the feed of the recommender failed', e, s);
    }
    return true;
  }

  // ---------------------------------------------------------------- ranking

  /// Everything to show, best first but arranged by [arrangeRanking]. Galleries blocked by the user's local rules are left out.
  Future<List<RecRankedGallery>> buildRanking() async => await _ensureAccount() == null ? [] : await _buildRanking();

  /// For a run, which must not wait for the switch to another account: that waits for the end of the run
  Future<List<RecRankedGallery>> _buildRanking() async {
    int now = _gate.nowSeconds;
    List<RecRankedKey> candidates = await _dao.listRankedKeys();
    Map<int, double> covers = await _coverContributions(candidates);
    List<({RecRankedKey key, double score, double display})> scored = candidates.map((key) {
      double score = key.score + (covers[key.gid] ?? 0);
      return (key: key, score: score, display: displayScore(score, posted: key.posted, now: now));
    }).toList()
      ..sort((a, b) {
        int result = b.display.compareTo(a.display);
        return result != 0 ? result : b.key.gid.compareTo(a.key.gid);
      });

    /// Blocked ones must be gone before the arrangement, they would take the places of others
    Map<int, RecRankedGallery> rows = {};
    List<RecRankingEntry> entries = [];
    for (List<({RecRankedKey key, double score, double display})> chunk in scored.slices(_rankingChunk)) {
      Map<int, RecGallery> galleries = {
        for (RecGallery gallery in await _dao.getGalleries(chunk.map((row) => row.key.gid).toList())) gallery.gid: gallery,
      };
      List<Gallery> allowed = await localBlockRuleService.executeRules<Gallery>(galleries.values.map(recGallery2Gallery).toList());
      Set<int> allowedGids = {for (Gallery gallery in allowed) gallery.gid};
      for (({RecRankedKey key, double score, double display}) row in chunk) {
        RecRankedKey key = row.key;
        if (!allowedGids.contains(key.gid)) {
          continue;
        }
        RecGallery gallery = galleries[key.gid]!;
        bool isOld = RecCandidate.isOldWork(source: key.source, posted: key.posted, firstSeen: key.firstSeen);
        String? batch = isOld ? key.source : null;
        List<String> creators = rankingCreators(gallery.item.tags, batch: batch);
        rows[key.gid] = (gallery: gallery, score: row.score, display: row.display, isOld: isOld);
        entries.add((gid: key.gid, display: row.display, isOld: isOld, creators: creators, batch: batch));
      }
    }
    return [for (int gid in arrangeRanking(entries, interval: recommendSetting.oldWorkInterval.value)) rows[gid]!];
  }

  /// See [RecommendSetting.oldWorkInterval]. The pages show the new list at once.
  Future<void> setOldWorkInterval(int value) async {
    await recommendSetting.saveOldWorkInterval(value);
    update([rankingId, resetId]);
  }

  /// See [coverContributions]. Empty if the covers are switched off or their scores can't be read.
  Future<Map<int, double>> _coverContributions(List<RecRankedKey> candidates) async {
    if (recommendSetting.useCovers.isFalse) {
      return const {};
    }
    try {
      Map<int, double> tagScores = {for (RecRankedKey candidate in candidates) candidate.gid: candidate.score};
      return coverContributions(tagScores: tagScores, coverScores: await _coverBranch.loadScores());
    } catch (e, s) {
      log.error('Rank without covers', e, s);
      return const {};
    }
  }

  /// Switching the covers off also stops those of the current run. Switching them on ends a pause after crashes.
  Future<void> setUseCovers(bool value) async {
    await recommendSetting.saveUseCovers(value);
    if (!value) {
      _coverCancelToken?.cancel();
      return;
    }
    try {
      await _coverBranch.forgetCrashes();
      await _dao.deleteKv(RecKvKeys.coverBackendProblem);
      await _readStats();
    } catch (e, s) {
      log.error('End the pause of the covers failed', e, s);
    }
  }

  /// Compares the cover model on this device with the reference. Throws what went wrong. A good result ends a pause after crashes.
  Future<RecCoverSelfTestResult> testCoverModel() => _changeCovers(_coverBranch.selfTest);

  /// All models of the covers, the built-in one first
  List<({RecCoverModelSpec model, RecCoverModelState state})> get coverModels {
    RecCoverModelSpec active = _coverBranch.models.active;
    return [
      for (RecCoverModelSpec model in _coverBranch.models.models)
        (
          model: model,
          state: model.id == active.id
              ? RecCoverModelState.inUse
              : _coverBranch.models.isInstalled(model)
                  ? RecCoverModelState.installed
                  : RecCoverModelState.notInstalled,
        ),
    ];
  }

  /// The one under way, there is at most one at a time
  RecCoverModelDownload? get coverDownload => _coverDownload;

  /// Installs the cover model in the file at [path] and returns it. See [RecCoverBranch.importModel] for what it throws.
  Future<RecCoverModelSpec> importCoverModel(String path) => _changeCovers(() => _coverBranch.importModel(File(path)));

  /// Downloads and installs a cover model. [cancelCoverDownload] ends that as long as the file isn't checked. [token] is that of Hugging Face,
  /// for this download only. Throws what [RecCoverBranch.downloadModel] and [RecCoverBranch.installDownload] do.
  ///
  /// Not async: the token would be kept until the end, which may be that of a long run.
  Future<void> downloadCoverModel(RecCoverModelSpec model, {String? token}) {
    if (_coverDownload != null) {
      return Future.error(StateError('Another download is under way'));
    }
    RecCancelToken cancelToken = _coverDownloadToken = RecCancelToken();
    _setCoverDownload((model: model, step: RecCoverDownloadStep.downloading, progress: (done: 0, total: model.fileSize)));
    Future<File> download = _coverBranch.downloadModel(
      model,
      token: token,
      cancelToken: cancelToken,
      onProgress: (progress) => _setCoverDownload((model: model, step: RecCoverDownloadStep.downloading, progress: progress)),
    );
    return _installDownload(model, download, cancelToken);
  }

  Future<void> _installDownload(RecCoverModelSpec model, Future<File> download, RecCancelToken cancelToken) async {
    try {
      File file = await download;
      _setCoverDownload((model: model, step: RecCoverDownloadStep.waiting, progress: null));

      /// Not during a run, two models at once may be too much for the memory
      bool isChecking = false;
      Future<void> installation = _changeCovers(() async {
        if (cancelToken.isCancelled) {
          /// The file is gone, or that of another download
          return;
        }
        isChecking = true;
        _setCoverDownload((model: model, step: RecCoverDownloadStep.checking, progress: null));
        await _coverBranch.installDownload(model, file);
      });

      await Future.any([installation, cancelToken.whenCancelled]);
      if (cancelToken.isCancelled && !isChecking) {
        await _coverBranch.discardDownload(file);
        throw const RecSyncException(RecStopReason.cancelled, 'Cancelled');
      }
      await installation;
    } finally {
      _coverDownloadToken = null;
      _setCoverDownload(null);
    }
  }

  void _setCoverDownload(RecCoverModelDownload? download) {
    _coverDownload = download;
    update([coverModelsId]);
  }

  void cancelCoverDownload() => _coverDownloadToken?.cancel();

  /// Ranks with [model] from now on, which must be installed
  Future<void> useCoverModel(RecCoverModelSpec model) => _changeCovers(() => _coverBranch.useModel(model), isRankingChanged: true);

  /// Back to the built-in one if it is in use
  Future<void> deleteCoverModel(RecCoverModelSpec model) => _changeCovers(() => _coverBranch.deleteModel(model), isRankingChanged: true);

  /// See [RecCoverBranch.selectBackend] for what it throws, the backend is the same as before then
  Future<void> selectCoverBackend(RecCoverBackend backend) => _changeCovers(() => _coverBranch.selectBackend(backend));

  /// Tests the current cover model with every backend
  Future<List<RecCoverBackendResult>> compareCoverBackends() => _changeCovers(_coverBranch.compareBackends);

  /// Not during a run, which uses the same things
  Future<T> _changeCovers<T>(Future<T> Function() action, {bool isRankingChanged = false}) async {
    T result = await _exclusively(() async {
      T result = await action();
      if (isRankingChanged) {
        /// It was about the other model
        await _dao.deleteKv(RecKvKeys.coverLastError);
      }
      return result;
    });
    await _readStats();
    update([coverModelsId, if (isRankingChanged) rankingId]);
    return result;
  }

  // ---------------------------------------------------------------- export and import

  /// The cover models an export can contain, besides the built-in one, which it never does
  List<RecCoverModelSpec> get exportableModels => _transfer.installedModels;

  /// Writes the data, the settings and with [withModels] the installed cover models to a temporary file, which is deleted by the next export or app
  /// start. May go on during a run. Throws nothing but a [RecTransferException].
  Future<File> exportData({required bool withModels}) {
    return _runTransfer(RecTransferStep.exporting, (_) => _transfer.export(withModels: withModels, now: _gate.now()));
  }

  /// Replaces the data and the settings by those in the file at [path], if it can be used as a whole and [confirm] returns true. Otherwise nothing
  /// changes. Returns whether it did. The check of the file waits for the end of a run. One that has begun since then is cancelled when the user has
  /// confirmed, what it does would be replaced anyway. Throws nothing but a [RecTransferException].
  Future<bool> importData(String path, {required Future<bool> Function(RecImportSummary summary) confirm}) async {
    if (_transferStep != null) {
      throw const RecTransferException(RecTransferError.busy);
    }

    /// Later ones wait for the import
    Future<void> feedChange = _feedChange;
    Completer<void> end = Completer();
    _import = end.future;
    try {
      return await _importData(path, confirm, feedChange);
    } finally {
      _import = null;
      end.complete();
    }
  }

  Future<bool> _importData(String path, Future<bool> Function(RecImportSummary summary) confirm, Future<void> feedChange) {
    return _runTransfer(RecTransferStep.importing, (member) async {
      await feedChange;

      /// Starts the models in the file
      RecImport import = await _exclusively(() => _transfer.check(File(path), member: member));
      try {
        if (!await confirm(import.summary)) {
          return false;
        }
        cancel();
        await _exclusively(() async {
          if (_memberId() != member) {
            throw const RecTransferException(RecTransferError.otherAccount, detail: 'logged out meanwhile');
          }
          await _transfer.apply(import, member: member);
          _forgetData(member);
        });
      } finally {
        await _transfer.discard(import);
      }
      log.info('Imported the data of the recommender');
      try {
        await _loadState();
      } catch (e, s) {
        log.error('Read the state of the recommender failed', e, s);
      }
      update([rankingId, resetId, coverModelsId]);
      return true;
    });
  }

  /// See [RecTransfer.noteSavedCopy]. Never throws, saving works without it.
  Future<void> noteSavedCopy(String name) => _tryTransfer('Note the copy of a saved export', () => _transfer.noteSavedCopy(name));

  Future<void> forgetSavedCopy() => _tryTransfer('Forget the copy of a saved export', _transfer.forgetSavedCopy);

  static Future<void> _tryTransfer(String what, Future<void> Function() action) async {
    try {
      await action();
    } catch (e, s) {
      log.error('$what failed', RecTransfer.describeSafely(e), s);
    }
  }

  Future<T> _runTransfer<T>(RecTransferStep step, Future<T> Function(int member) action) async {
    if (_transferStep != null) {
      throw const RecTransferException(RecTransferError.busy);
    }
    _transferStep = step;
    update([statusId]);
    try {
      int? member = await _ensureAccount();
      if (member == null) {
        throw const RecTransferException(RecTransferError.notLoggedIn);
      }
      await _finishImport();
      return await action(member);
    } on RecTransferException {
      rethrow;
    } catch (e, s) {
      RecTransferError reason = RecTransfer.isStorageError(e) ? RecTransferError.storage : RecTransferError.other;
      Error.throwWithStackTrace(RecTransferException(reason, detail: RecTransfer.describeSafely(e)), s);
    } finally {
      _transferStep = null;
      update([statusId]);
    }
  }

  /// Why a gallery is where it is. Null without a model, or if the gallery isn't known with its tags.
  Future<RecExplanation?> explain(int gid) async {
    if (await _ensureAccount() == null) {
      return null;
    }
    RecGallery? gallery = await _dao.getGallery(gid);
    RecModel? model = await _loadModel();
    if (gallery == null || !gallery.hasMetadata || model == null) {
      return null;
    }
    List<String> features = extractFeatures(gallery.item);
    ({List<RecFeatureWeight> positive, List<RecFeatureWeight> negative}) reasons = model.explain(features);
    double? cover = (await _coverContributions(await _dao.listRankedKeys()))[gid];
    return (score: model.score(features) + (cover ?? 0), cover: cover, positive: reasons.positive, negative: reasons.negative);
  }

  /// The strongest features of the model in both directions, strongest first. Empty without a model.
  Future<({List<RecFeatureWeight> positive, List<RecFeatureWeight> negative})> topFeatures({int positive = 40, int negative = 15}) async {
    RecModel? model = await _ensureAccount() == null ? null : await _loadModel();
    List<RecFeatureWeight> features = [
      for (MapEntry<String, double> entry in model?.weights.entries ?? const []) (feature: entry.key, weight: entry.value),
    ]..sort((a, b) {
        int result = b.weight.compareTo(a.weight);
        return result != 0 ? result : a.feature.compareTo(b.feature);
      });
    return (
      positive: features.where((feature) => feature.weight > 0).take(positive).toList(),
      negative: features.reversed.where((feature) => feature.weight < 0).take(negative).toList(),
    );
  }

  // ---------------------------------------------------------------- user actions, never throw

  /// "Not interested": the gallery doesn't show up again and counts as a strong negative. Returns false only if
  /// that could not be stored: a gallery that was favorited or pruned after the list was built needs nothing more to disappear.
  Future<bool> dismiss(int gid) async {
    return await _quietly('dismiss $gid', () async {
          await _dao.setCandidateState(
            gid,
            RecCandidateState.dismissed,
            onlyFrom: {RecCandidateState.fresh, RecCandidateState.opened},
          );
          await _readStats();
          return true;
        }) ??
        false;
  }

  Future<void> markOpened(int gid) async {
    await _quietly('mark $gid as opened', () => _dao.setCandidateState(gid, RecCandidateState.opened, onlyFrom: {RecCandidateState.fresh}));
  }

  /// After the site accepted the change. [favIndex] is the folder, null if the gallery isn't a favorite any more.
  Future<void> onFavoriteChanged(int gid, String token, {required int? favIndex}) async {
    await _quietly('record the favorite $gid', () async {
      await _dao.transaction(() async {
        RecFavorite? known = await _dao.getFavorite(gid);
        if (favIndex == null) {
          if (known != null) {
            await _dao.deleteFavorites([gid]);
            await recordFavoriteChanges(_dao, 1);
          }

          /// The user has seen it and it can be recommended again
          await _dao.setCandidateState(gid, RecCandidateState.opened, onlyFrom: {RecCandidateState.favorited});
          return;
        }

        if (known == null) {
          await _dao.prependFavorites([RecFavorite(gid: gid, token: token, favcat: favIndex, favedAt: _gate.nowSeconds, seq: 0)]);
          await recordFavoriteChanges(_dao, 1);
        } else {
          /// Only moved to another folder
          await _dao.upsertFavorites([RecFavorite(gid: gid, token: token, favcat: favIndex, seq: known.seq)]);
        }
        await _dao.setCandidateState(gid, RecCandidateState.favorited);
      });
      await _readStats();
      update([rankingId]);
    });
  }

  Future<void> recordHHDownload(int gid, String resolution) async {
    await _quietly('record the H@H download $gid', () => _dao.putHHDownload((gid: gid, ts: _gate.nowSeconds, resolution: resolution)));
  }

  /// When this gallery was last queued for H@H in this app, local time. Also null if it takes too long to find out.
  Future<DateTime?> hhDownloadedAt(int gid) async {
    RecHHDownload? download = await _quietly(
      'look up the H@H download $gid',
      () => _dao.getHHDownload(gid),
      timeout: const Duration(seconds: 2),
    );
    return download == null ? null : DateTime.fromMillisecondsSinceEpoch(download.ts * 1000);
  }

  /// Null if it failed, timed out or nobody is logged in
  Future<T?> _quietly<T>(String what, Future<T?> Function() action, {Duration? timeout}) async {
    Future<T?> run() async => await _ensureAccount() == null ? null : await action();
    try {
      return await (timeout == null ? run() : run().timeout(timeout));
    } catch (e, s) {
      log.error('Recommender failed to $what', e, s);
      return null;
    }
  }

  // ---------------------------------------------------------------- account and state

  /// Login or logout
  @visibleForTesting
  Future<void> onAccountChanged() async {
    if (_runMember != null && _runMember != _memberId()) {
      cancel();
    }
    try {
      await _loadState();
      update([rankingId, resetId]);
    } catch (e, s) {
      log.error('Switch the account of the recommender failed', e, s);
    }
  }

  /// Returns the logged-in account, after wiping the data of any other one. Null when logged out: the data is kept for the case that the same
  /// user logs in again, but must not be used.
  Future<int?> _ensureAccount() async {
    int? member = _memberId();
    while (member != null && member != _preparedMember) {
      if (_runMember != null && _runMember != member) {
        cancel();
      }
      await (_accountSwitch ??= _exclusively(_prepareAccount).whenComplete(() => _accountSwitch = null));
      member = _memberId();
    }
    return member;
  }

  Future<void> _prepareAccount() async {
    int? member = _memberId();
    if (member == null) {
      return;
    }
    if (await _dao.getKvInt(RecKvKeys.memberId) != member) {
      log.info('Recommender starts with a new account');
      await _wipe(member);
    }
    _preparedMember = member;
  }

  Future<void> _wipe(int? member) async {
    await _dao.transaction(() async {
      await _dao.clearAll();
      if (member != null) {
        await _dao.setKvInt(RecKvKeys.memberId, member);
      }
    });

    /// If nobody is logged in, the data belongs to no account: the next login has to store its own
    _forgetData(member);
  }

  /// What was read before belongs to other data now. That of now is the one of [member].
  void _forgetData(int? member) {
    _preparedMember = member;
    _dataEpoch++;
    _model = null;
    _modelMeta = null;
    _stats = const RecStats();
    _lastError = null;
    _lastErrorReason = null;
  }

  /// One after the other: runs, and everything that deletes the data they work on
  Future<T> _exclusively<T>(Future<T> Function() action) {
    Future<T> result = _exclusiveTail.then((_) => action());
    _exclusiveTail = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// The weights are only read when needed, it's ~60,000 rows
  Future<RecModel?> _loadModel() async {
    if (_model == null) {
      int epoch = _dataEpoch;
      RecModel? model = await _dao.loadModel();
      if (epoch == _dataEpoch) {
        _model ??= model;
      }
    }
    return _model;
  }

  /// Reads [stats], [modelMeta] and [cooldownUntil] again. They are empty until this was done once after the app start.
  Future<void> reloadState() => _loadState();

  Future<void> _loadState() async {
    await _ensureAccount();
    await _readCooldown();
    await _readStats();
    if (!isRunning) {
      _phase = cooldownUntil != null
          ? RecPhase.coolingDown
          : lastError != null
              ? RecPhase.error
              : RecPhase.idle;
      update([statusId]);
    }
  }

  Future<void> _readCooldown() async => _cooldownUntil = await _gate.cooldownUntil();

  Future<void> _readStats() async {
    int epoch = _dataEpoch;
    RecStats stats = const RecStats();
    RecModelMeta? modelMeta;
    if (_memberId() != null) {
      stats = RecStats(
        favorites: await _dao.countFavorites(),
        trainableFavorites: await _dao.countTrainableFavorites(),
        siteFavorites: _favoriteSync.expectedTotal?.call(),
        candidates: await _dao.countCandidates({RecCandidateState.fresh, RecCandidateState.opened}),
        missingMetadata: await _dao.countMissingMetadata(now: _gate.nowSeconds),
        favoritesSyncedAt: await _dao.getKvInt(RecKvKeys.favFullDoneAt),
        isFavoriteWalkPending: await _dao.getKv(RecKvKeys.favFullCursor) != null,
        lastRefreshAt: await _dao.getKvInt(RecKvKeys.lastRefreshAt),
        covers: await _readCoverStats(),
      );
      modelMeta = await _dao.loadModelMeta();
    }

    /// Read before a wipe, which has set them
    if (epoch == _dataEpoch) {
      _stats = stats;
      _modelMeta = modelMeta;
      update([statsId]);
    }
  }

  Future<RecCoverStats> _readCoverStats() async {
    try {
      return await _coverBranch.loadStats();
    } catch (e, s) {
      log.error('Read the state of the covers failed', e, s);
      return const RecCoverStats();
    }
  }
}

class _Run {
  final RecCancelToken token;
  final bool Function() _isSameAccount;

  /// Value of the feed counter when the feed was read, null before that
  int? feedGeneration;

  /// How many covers may still be embedded, in all rounds together
  int coversLeft = 0;

  _Run(this.token, this._isSameAccount);

  bool get isWanted => !token.isCancelled && _isSameAccount();

  /// Throws when the run has to end
  void check() {
    if (!isWanted) {
      throw const RecSyncException(RecStopReason.cancelled, 'Cancelled');
    }
  }
}
