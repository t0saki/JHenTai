import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/extension/dio_exception_extension.dart';
import 'package:jhentai/src/extension/get_logic_extension.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/pages/base/old_base_page_logic.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/utils/snack_util.dart';
import 'package:jhentai/src/utils/uuid_util.dart';
import 'package:jhentai/src/widget/loading_state_indicator.dart';
import 'package:url_launcher/url_launcher_string.dart';

import 'client_filter_logic_mixin.dart';

/// Replaces the paging of [OldBasePageLogic] with one that keeps loading following pages while a client-side filter leaves too few
/// galleries, and in which a newer load supersedes the running one.
///
/// Each load is a run with its own generation. A run checks the generation after every await and leaves all states alone once it is
/// stale: whoever superseded it has already taken them over. After each page of a run, [loadingState] becomes:
/// - noMore / noData: that was the last page
/// - idle: no active filter or enough new matches, the next load starts when the last card is built
/// - loading: too few matches, the run continues with the next page
/// - noData with [pausedPageCount] set: too few matches but the pages are used up, only a tap starts the next load
///
/// Loads started by the last card, which is built without any user action as long as the cards don't fill the screen, share the pages
/// of the user action before them.
mixin FilterScanLogicMixin on OldBasePageLogic, ClientFilterLogicMixin {
  static const int minMatchesPerLoad = 10;

  /// How many pages can be scanned by one run, and by all runs without any user action in between
  static const int maxPagesPerLoad = 5;

  Duration get scanPageInterval => const Duration(milliseconds: 1500);

  /// How many pages of the current list were scanned when the scan paused, null if it isn't paused
  int? get pausedPageCount => _pausedPageCount;
  int? _pausedPageCount;

  int _generation = 0;
  int _scannedPageCount = 0;
  int _pageCountSinceUserAction = 0;
  bool _isFirstPageOfList = true;
  bool _enrichmentRefused = false;
  DateTime? _lastPageRequestTime;

  bool get _isBusy => state.loadingState == LoadingState.loading || state.refreshState == LoadingState.loading;

  bool _isStale(int generation) => generation != _generation || isClosed;

  @override
  bool Function() captureLoadCancellation() {
    int generation = _generation;
    return () => _isStale(generation);
  }

  @override
  void onTagEnrichmentRefused() => _enrichmentRefused = true;

  @override
  bool onUserScroll(UserScrollNotification notification) {
    if (notification.direction != ScrollDirection.idle) {
      _pageCountSinceUserAction = 0;
    }
    return super.onUserScroll(notification);
  }

  @override
  Future<void> handleClearAndRefresh() => _loadNewList(0);

  @override
  Future<void> jumpPageByIndex(int pageIndex) {
    return _loadNewList(state.pageCount > 0 ? pageIndex.clamp(0, state.pageCount - 1) : 0);
  }

  Future<void> _loadNewList(int pageIndex) async {
    _ScanRun run = _startRun();

    state.loadingState = LoadingState.loading;
    state.refreshState = LoadingState.idle;
    state.galleries.clear();
    state.prevPageIndexToLoad = null;
    state.nextPageIndexToLoad = pageIndex;
    _pausedPageCount = null;
    _scannedPageCount = 0;
    _pageCountSinceUserAction = 0;
    _isFirstPageOfList = true;

    jump2Top();
    updateSafely();

    await _scan(run);
  }

  /// Completes after the first page for the pull-down indicator, a scan goes on in background. Always updates the whole page.
  @override
  Future<void> handleRefresh({String? updateId}) async {
    if (state.refreshState == LoadingState.loading) {
      return;
    }

    _ScanRun run = _startRun();
    _pageCountSinceUserAction = 0;
    state.refreshState = LoadingState.loading;
    updateSafely([refreshStateId]);

    if (await _scanPage(run, 0, isRefresh: true)) {
      unawaited(_scan(run));
    }
  }

  @override
  Future<void> loadMore({bool checkLoadingState = true}) async {
    if (checkLoadingState && _isBusy) {
      return;
    }
    if (state.nextPageIndexToLoad == null) {
      return;
    }

    if (state.loadingState != LoadingState.idle) {
      /// The last card may still ask for more in the frame that paused the scan, see [continueScan]
      if (_pausedPageCount != null && state.galleries.isNotEmpty) {
        return;
      }
      _pageCountSinceUserAction = 0;
    } else if (clientFilter.isActive && _pageCountSinceUserAction >= maxPagesPerLoad) {
      state.loadingState = LoadingState.noData;
      _pausedPageCount = _scannedPageCount;
      updateSafely();
      return;
    }

    _ScanRun run = _startRun();
    state.loadingState = LoadingState.loading;
    _pausedPageCount = null;
    updateSafely([state.galleries.isEmpty ? bodyId : loadingStateId]);

    await _scan(run);
  }

  /// User asks to go on with a paused scan
  Future<void> continueScan() async {
    if (_isBusy) {
      return;
    }
    _pausedPageCount = null;
    await loadMore();
  }

  @override
  Future<void> loadBefore() async {
    if (_isBusy || state.prevPageIndexToLoad == null) {
      return;
    }

    _ScanRun run = _startRun();
    LoadingState prevState = state.loadingState;
    state.loadingState = LoadingState.loading;

    try {
      _ListPage? page = await _fetchPage(run, state.prevPageIndexToLoad!);
      if (page == null) {
        return;
      }
      state.galleries.insertAll(0, page.galleries);
      state.pageCount = page.pageCount;
      state.prevPageIndexToLoad = page.prevPageIndex;
    } catch (e) {
      if (_isStale(run.generation)) {
        return;
      }
      notifyLoadFailed('getGalleriesFailed'.tr, e);
    }

    state.loadingState = prevState;
    updateSafely();
  }

  _ScanRun _startRun() {
    _enrichmentRefused = false;
    return _ScanRun(++_generation);
  }

  Future<void> _scan(_ScanRun run) async {
    while (await _scanPage(run, state.nextPageIndexToLoad!)) {}
  }

  /// Returns whether [run] should continue with [state.nextPageIndexToLoad]
  Future<bool> _scanPage(_ScanRun run, int pageIndex, {bool isRefresh = false}) async {
    _ListPage? page;
    try {
      page = await _fetchPage(run, pageIndex, cleanDuplicate: !isRefresh);
    } catch (e) {
      if (_isStale(run.generation)) {
        return false;
      }

      notifyLoadFailed((isRefresh ? 'refreshGalleryFailed' : 'getGalleriesFailed').tr, e);
      if (isRefresh) {
        state.refreshState = LoadingState.error;
      }

      /// While refreshing, loading is what the superseded run left behind
      if (state.loadingState == LoadingState.loading) {
        state.loadingState = LoadingState.error;
      }
      updateSafely();
      return false;
    }

    if (page == null) {
      return false;
    }

    if (isRefresh) {
      state.refreshState = LoadingState.idle;
      state.galleries = page.galleries;
      state.galleryCollectionKey = Key(newUUID());
      _scannedPageCount = 0;
      _isFirstPageOfList = true;
    } else {
      state.galleries.addAll(page.galleries);
    }

    if (_isFirstPageOfList) {
      _isFirstPageOfList = false;
      state.prevPageIndexToLoad = page.prevPageIndex;
    }
    state.pageCount = page.pageCount;
    state.nextPageIndexToLoad = page.nextPageIndex;

    _scannedPageCount++;
    _pageCountSinceUserAction++;
    run.pageCount++;

    /// If local block rules hit all galleries, one is kept as a placeholder
    run.matchCount += page.galleries.where((g) => !g.blockedByLocalRules).length;

    _pausedPageCount = null;
    if (state.nextPageIndexToLoad == null) {
      if (state.galleries.isEmpty) {
        state.loadingState = LoadingState.noData;

        /// tap to start over, as a new list
        state.prevPageIndexToLoad = null;
        state.nextPageIndexToLoad = 0;
        _scannedPageCount = 0;
        _isFirstPageOfList = true;
      } else {
        state.loadingState = LoadingState.noMore;
      }
    } else if (clientFilter.isActive && run.matchCount < minMatchesPerLoad) {
      if (run.pageCount >= maxPagesPerLoad || _pageCountSinceUserAction >= maxPagesPerLoad || _enrichmentRefused) {
        state.loadingState = LoadingState.noData;
        _pausedPageCount = _scannedPageCount;
      } else {
        state.loadingState = LoadingState.loading;
      }
    } else {
      /// idle without any card would never load more
      state.loadingState = state.galleries.isEmpty ? LoadingState.noData : LoadingState.idle;
    }

    updateSafely();
    return state.loadingState == LoadingState.loading;
  }

  /// Returns null if [run] is stale
  Future<_ListPage?> _fetchPage(_ScanRun run, int pageIndex, {bool cleanDuplicate = true}) async {
    await state.searchConfigInitCompleter.future;

    if (clientFilter.isActive) {
      await _waitForPageInterval();
    }
    if (_isStale(run.generation)) {
      return null;
    }

    List<dynamic> galleriesAndPageInfo;
    _lastPageRequestTime = DateTime.now();
    try {
      galleriesAndPageInfo = await getGalleriesAndPageInfoByPage(pageIndex);
    } finally {
      _lastPageRequestTime = DateTime.now();
    }
    if (_isStale(run.generation)) {
      return null;
    }

    int pageCount = galleriesAndPageInfo[1];
    if (pageCount == 0 && pageIndex > 0) {
      /// Not a list page, e.g. a warning for opening pages too fast. Fail rather than forget the position in the list.
      throw FormatException('Page $pageIndex has no galleries');
    }

    List<Gallery> galleries = await postHandleNewGalleries(galleriesAndPageInfo[0], cleanDuplicate: cleanDuplicate);
    if (_isStale(run.generation)) {
      return null;
    }

    /// Paging must always move forward, otherwise a scan could request the same page again and again
    int? prevPageIndex = galleriesAndPageInfo[2];
    int? nextPageIndex = galleriesAndPageInfo[3];
    return (
      galleries: galleries,
      pageCount: pageCount,
      prevPageIndex: prevPageIndex != null && prevPageIndex < pageIndex ? prevPageIndex : null,
      nextPageIndex: nextPageIndex != null && nextPageIndex > pageIndex && nextPageIndex < pageCount ? nextPageIndex : null,
    );
  }

  Future<void> _waitForPageInterval() async {
    if (_lastPageRequestTime == null) {
      return;
    }

    Duration elapsed = DateTime.now().difference(_lastPageRequestTime!);
    if (elapsed < scanPageInterval) {
      await Future.delayed(elapsed.isNegative ? scanPageInterval : scanPageInterval - elapsed);
    }
  }

  void notifyLoadFailed(String title, Object e) {
    String message = e is DioException ? e.errorMsg ?? '' : e.toString();
    String? referLink = e is EHSiteException ? e.referLink : null;

    log.error(title, message);
    snack(
      title,
      message,
      isShort: true,
      onPressed: referLink == null ? null : () => launchUrlString(referLink, mode: LaunchMode.externalApplication),
    );
  }
}

typedef _ListPage = ({List<Gallery> galleries, int pageCount, int? prevPageIndex, int? nextPageIndex});

class _ScanRun {
  final int generation;
  int pageCount = 0;
  int matchCount = 0;

  _ScanRun(this.generation);
}
