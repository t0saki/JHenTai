import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/config/ui_config.dart';
import 'package:jhentai/src/extension/get_logic_extension.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_explain_dialog.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_page_state.dart';
import 'package:jhentai/src/fork/recommend/page/recommend_text.dart';
import 'package:jhentai/src/fork/recommend/rec_gallery_convert.dart';
import 'package:jhentai/src/fork/recommend/recommend_service.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/gallery_page.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/pages/base/base_page_logic.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/utils/search_util.dart';
import 'package:jhentai/src/utils/toast_util.dart';
import 'package:jhentai/src/widget/eh_context_menu.dart';
import 'package:jhentai/src/widget/loading_state_indicator.dart';

/// Pages through a snapshot of the ranking. Every load reads the local database only, requests are up to [recommendService].
class RecommendPageLogic extends BasePageLogic {
  static const int pageSize = 25;

  /// Scrolled less than this counts as being at the top
  static const double _topTolerance = 50;

  final String statusLineId = 'statusLineId';

  @override
  final RecommendPageState state = RecommendPageState();

  @override
  bool get useSearchConfig => true;

  @override
  String get searchConfigKey => RecommendService.feedConfigKey;

  List<RecRankedGallery> _ranking = [];

  /// Counts snapshots. A cursor is '<session>:<offset>' and only valid in its own one.
  int _session = 0;

  /// The list became obsolete while it was loading, load it again afterwards
  bool _isReloadPending = false;

  final List<VoidCallback> _disposers = [];

  @override
  Future<void> onInit() {
    _disposers.addAll([
      recommendService.addListenerId(RecommendService.resetId, _onReset),
      recommendService.addListenerId(RecommendService.rankingId, _onRankingChanged),
      recommendService.addListenerId(RecommendService.statusId, _onStatusChanged),
    ]);
    return super.onInit();
  }

  @override
  void onClose() {
    for (VoidCallback disposer in _disposers) {
      disposer();
    }
    super.onClose();
  }

  // ---------------------------------------------------------------- list

  @override
  Future<GalleryPageInfo> getGalleryPage({String? prevGid, String? nextGid, DateTime? seek}) async {
    if (nextGid == null) {
      state.isRankingOutdated = false;

      /// The empty list explains itself by the state of the service
      await recommendService.reloadState();
      _ranking = await recommendService.buildRanking();
      _session++;
      log.info('Recommend page shows ${_ranking.length} galleries');
      return _slice(0);
    }

    List<int> cursor = nextGid.split(':').map(int.parse).toList();
    return cursor[0] == _session ? _slice(cursor[1]) : GalleryPageInfo(galleries: []);
  }

  GalleryPageInfo _slice(int offset) {
    int end = math.min(offset + pageSize, _ranking.length);
    return GalleryPageInfo(
      galleries: [for (RecRankedGallery row in _ranking.getRange(offset, end)) recGallery2Gallery(row.gallery)],
      nextGid: end < _ranking.length ? '$_session:$end' : null,
    );
  }

  @override
  Future<void> loadMore({bool checkLoadingState = true}) async {
    try {
      await super.loadMore(checkLoadingState: checkLoadingState);
    } catch (e, s) {
      /// The base class only expects errors of [getGalleryPage] and would stay at loading forever
      log.error('Load recommendations failed', e, s);
      state.loadingState = LoadingState.error;
      updateSafely();
    }

    if (_isReloadPending && state.loadingState != LoadingState.loading) {
      _isReloadPending = false;
      await handleClearAndRefresh();
    }
  }

  /// Builds a new snapshot, sends no requests
  @override
  Future<void> handleClearAndRefresh() async {
    if (state.loadingState == LoadingState.loading) {
      _isReloadPending = true;
      return;
    }
    return super.handleClearAndRefresh();
  }

  /// All reloads go the same way, so that none can overlap with [loadMore]
  @override
  Future<void> handleRefresh({String? updateId}) => handleClearAndRefresh();

  /// The indicator goes away at once, the status line takes over: this may take minutes
  @override
  Future<void> handlePullDown() async {
    unawaited(refreshRecommendations());
  }

  Future<void> refreshRecommendations() async {
    RecRunResult result = await recommendService.refresh(manual: true);

    /// Don't take away the list the user has scrolled through meanwhile, the status line offers the new one
    if (result == RecRunResult.completed && _isAtTop) {
      await handleClearAndRefresh();
    }
  }

  /// Also when no list is built
  bool get _isAtTop => state.scrollController.positions.every((position) => !position.hasPixels || position.pixels <= _topTolerance);

  void _onReset() {
    unawaited(_reloadFeed());
    handleClearAndRefresh();
  }

  /// It may have been replaced by an import
  Future<void> _reloadFeed() async {
    await state.searchConfigInitCompleter.future;
    try {
      state.searchConfig = await recommendService.loadFeed();
    } catch (e, s) {
      log.error('Read the feed of the recommender failed', e, s);
    }
  }

  void _onRankingChanged() {
    /// Otherwise it's the user favoriting something, the card stays until the next load
    if (recommendService.isRunning) {
      state.isRankingOutdated = true;
    }
  }

  void _onStatusChanged() {
    if (recommendService.isRunning || !state.isRankingOutdated) {
      return;
    }
    if (state.galleries.isEmpty) {
      handleClearAndRefresh();
    } else {
      updateSafely([statusLineId]);
    }
  }

  // ---------------------------------------------------------------- user actions

  @override
  Future<void> saveSearchConfig(SearchConfig searchConfig) async {
    bool isChanged = await recommendService.changeFeed(searchConfig);
    if (isChanged && recommendService.stats.isInitialSyncDone) {
      unawaited(refreshRecommendations());
    }
  }

  @override
  void handleTapGalleryCard(Gallery gallery) {
    unawaited(recommendService.markOpened(gallery.gid));
    super.handleTapGalleryCard(gallery);
  }

  @override
  Future<void> handleLongPressCard(BuildContext context, Gallery gallery, {Offset? position}) {
    String? artist = gallery.tags['artist']?.firstOrNull?.tagData.key;

    return showEHContextMenu(
      context,
      position: position,
      actions: [
        EHContextMenuAction(text: 'recommendWhy'.tr, onTap: () => explain(gallery)),
        if (artist != null)
          EHContextMenuAction(text: 'recommendSearchArtist'.tr, onTap: () => newSearch(keyword: 'artist:"$artist\$"', forceNewRoute: true)),
        EHContextMenuAction(text: 'recommendNotInterested'.tr, color: UIConfig.alertColor(context), onTap: () => dismiss(gallery)),
      ],
    );
  }

  @override
  Future<void> handleSecondaryTapCard(BuildContext context, Gallery gallery, {Offset? position}) {
    return handleLongPressCard(context, gallery, position: position);
  }

  Future<void> explain(Gallery gallery) async {
    try {
      RecExplanation? explanation = await recommendService.explain(gallery.gid);
      if (explanation == null) {
        toast('recommendNoExplanation'.tr);
        return;
      }
      List<RecFeatureText> positive = await describeRecFeatures(explanation.positive);
      List<RecFeatureText> negative = await describeRecFeatures(explanation.negative);
      await Get.dialog(RecommendExplainDialog(score: explanation.score, cover: explanation.cover, positive: positive, negative: negative));
    } catch (e, s) {
      log.error('Explain ${gallery.gid} failed', e, s);
      toast('failed'.tr);
    }
  }

  /// Not interested
  Future<void> dismiss(Gallery gallery) async {
    if (!await recommendService.dismiss(gallery.gid)) {
      toast('failed'.tr);
      return;
    }

    state.galleries.removeWhere((g) => g.gid == gallery.gid);
    if (state.galleries.isEmpty && state.loadingState == LoadingState.noMore) {
      state.loadingState = LoadingState.noData;
    }
    updateSafely([bodyId, statusLineId]);

    /// There is no last card any more whose appearance would load the next page
    if (state.galleries.isEmpty && state.loadingState == LoadingState.idle) {
      await loadMore();
    }
  }
}
