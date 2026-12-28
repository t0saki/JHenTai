import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/database/database.dart';
import 'package:jhentai/src/exception/eh_site_exception.dart';
import 'package:jhentai/src/fork/filter/gallery_tag_enricher.dart';
import 'package:jhentai/src/l18n/locale_text.dart';
import 'package:jhentai/src/model/gallery.dart';
import 'package:jhentai/src/model/search_config.dart';
import 'package:jhentai/src/pages/ranklist/ranklist_page.dart';
import 'package:jhentai/src/pages/ranklist/ranklist_page_logic.dart';
import 'package:jhentai/src/pages/ranklist/ranklist_page_state.dart';
import 'package:jhentai/src/service/read_progress_service.dart';
import 'package:jhentai/src/setting/style_setting.dart';
import 'package:jhentai/src/widget/loading_state_indicator.dart';

import 'filter_test_util.dart';

/// Pages of 50 galleries, the first [matchesPerPage] of which are Manga
class _FakeRanklistPageLogic extends RanklistPageLogic {
  int totalPages = 200;
  int matchesPerPage = 0;
  Duration interval = Duration.zero;
  Duration latency = Duration.zero;

  final List<(RanklistType, int)> requests = [];
  final List<Object> failures = [];
  Object? Function(int pageIndex)? failWith;
  Completer<void>? gate;

  @override
  Duration get scanPageInterval => interval;

  late final GalleryTagEnricher enricher = GalleryTagEnricher(
    fetch: (batch) async => throw EHSiteException(type: EHSiteExceptionType.banned, message: 'banned'),
  );

  @override
  GalleryTagEnricher get tagEnricher => enricher;

  @override
  Future<List<dynamic>> getGalleriesAndPageInfoByPage(int pageIndex) async {
    RanklistType type = state.ranklistType;
    requests.add((type, pageIndex));
    if (gate != null) {
      await gate!.future;
    }
    if (latency > Duration.zero) {
      await Future.delayed(latency);
    }

    Object? failure = failWith?.call(pageIndex);
    if (failure != null) {
      throw failure;
    }
    return [
      List.generate(
        50,
        (i) => buildGallery(gid: type.index * 1000000 + pageIndex * 100 + i + 1, title: '$pageIndex-$i', category: i < matchesPerPage ? 'Manga' : 'Misc'),
      ),
      totalPages,
      pageIndex > 0 ? pageIndex - 1 : null,
      pageIndex < totalPages - 1 ? pageIndex + 1 : null,
    ];
  }

  /// Without database
  @override
  Future<List<Gallery>> postHandleNewGalleries(List<Gallery> galleries, {bool cleanDuplicate = true}) async {
    await applyClientFilter(galleries);
    return galleries;
  }

  @override
  void notifyLoadFailed(String title, Object e) => failures.add(e);

  @override
  void notifyEnrichmentFailed(String message) => failures.add(message);

  List<int> get pages => requests.map((r) => r.$2).toList();
}

void main() {
  setUpLog();
  setUpWithoutDatabase();

  late _FakeRanklistPageLogic logic;

  void filterManga() => logic.state.searchConfig = SearchConfig(searchType: SearchType.ranklist, includeMisc: false);

  setUp(() => logic = _FakeRanklistPageLogic()..state.searchConfigInitCompleter.complete());

  group('scan', () {
    test('without filter loads one page per trigger', () async {
      await logic.loadMore();
      expect(logic.pages, [0]);
      expect(logic.state.galleries, hasLength(50));
      expect(logic.state.loadingState, LoadingState.idle);

      await logic.loadMore();
      expect(logic.pages, [0, 1]);
      expect(logic.state.nextPageIndexToLoad, 2);
    });

    test('waits for the persisted config before the first load', () async {
      logic = _FakeRanklistPageLogic()..matchesPerPage = 10;
      Future<void> load = logic.loadMore();
      await pumpEventQueue();
      expect(logic.requests, isEmpty);

      filterManga();
      logic.state.searchConfigInitCompleter.complete();
      await load;
      expect(logic.state.galleries, hasLength(10));
    });

    test('continues until 10 matches', () async {
      filterManga();
      logic.matchesPerPage = 4;
      await logic.loadMore();

      expect(logic.pages, [0, 1, 2]);
      expect(logic.state.galleries, hasLength(12));
      expect(logic.state.loadingState, LoadingState.idle);
      expect(logic.pausedPageCount, isNull);
    });

    test('pauses after 5 pages and continues when user asks for it', () async {
      filterManga();
      logic.matchesPerPage = 1;
      await logic.loadMore();

      expect(logic.pages, [0, 1, 2, 3, 4]);
      expect(logic.state.loadingState, LoadingState.noData);
      expect(logic.pausedPageCount, 5);

      /// the last card may still ask for more
      await logic.loadMore();
      expect(logic.pages, hasLength(5));

      await logic.continueScan();
      expect(logic.pages, List.generate(10, (i) => i));
      expect(logic.state.galleries, hasLength(10));
      expect(logic.pausedPageCount, 10);
    });

    test('loads without user action in between share 5 pages, also if they find enough', () async {
      filterManga();
      logic.matchesPerPage = 5;
      await logic.loadMore();
      await logic.loadMore();
      expect(logic.pages, [0, 1, 2, 3]);
      expect(logic.state.loadingState, LoadingState.idle);

      await logic.loadMore();
      expect(logic.pages, [0, 1, 2, 3, 4]);
      expect(logic.pausedPageCount, 5);

      logic.matchesPerPage = 10;
      await logic.continueScan();
      expect(logic.pages, hasLength(6));
      expect(logic.state.loadingState, LoadingState.idle);

      for (int i = 0; i < 10; i++) {
        await logic.loadMore();
      }
      expect(logic.pages, hasLength(10));
      expect(logic.pausedPageCount, 10);
    });

    test('starting over after a jump that found nothing is a new list', () async {
      await logic.loadMore();
      filterManga();
      await logic.jumpPageByIndex(197);
      expect(logic.pages, [0, 197, 198, 199]);
      expect(logic.state.loadingState, LoadingState.noData);
      expect(logic.state.prevPageIndexToLoad, isNull);

      logic.matchesPerPage = 10;
      await logic.loadMore();
      await logic.handlePullDown();
      expect(logic.pages, [0, 197, 198, 199, 0, 0]);
      expect(logic.state.galleries.first.title, '0-0');
      expect(logic.state.galleries, hasLength(10));

      logic.matchesPerPage = 0;
      await logic.loadMore();
      expect(logic.pausedPageCount, 5);
    });

    test('stops at the last page', () async {
      filterManga();
      logic.totalPages = 7;
      logic.matchesPerPage = 1;
      await logic.loadMore();
      await logic.continueScan();
      expect(logic.pages, List.generate(7, (i) => i));
      expect(logic.state.loadingState, LoadingState.noMore);
      expect(logic.pausedPageCount, isNull);

      await logic.loadMore();
      expect(logic.pages, hasLength(7));
      expect(logic.state.loadingState, LoadingState.noMore);
    });

    test('shows no data if nothing matches until the last page', () async {
      filterManga();
      logic.totalPages = 3;
      await logic.loadMore();
      expect(logic.pages, [0, 1, 2]);
      expect(logic.state.loadingState, LoadingState.noData);
      expect(logic.pausedPageCount, isNull);
    });

    test('requests are spaced out', () async {
      filterManga();
      logic.interval = const Duration(milliseconds: 40);
      Stopwatch stopwatch = Stopwatch()..start();
      await logic.loadMore();
      expect(stopwatch.elapsedMilliseconds, greaterThanOrEqualTo(155));
    });

    test('refresh completes after the first page and the scan goes on', () async {
      await logic.loadMore();
      filterManga();
      logic.matchesPerPage = 4;
      logic.interval = const Duration(milliseconds: 20);

      await logic.handleRefresh();
      expect(logic.state.refreshState, LoadingState.idle);
      expect(logic.state.loadingState, LoadingState.loading);
      expect(logic.state.galleries, hasLength(4));

      await Future.delayed(const Duration(milliseconds: 200));
      expect(logic.pages, [0, 0, 1, 2]);
      expect(logic.state.loadingState, LoadingState.idle);
    });

    test('jumping scans from the target page, also if the first try fails', () async {
      await logic.loadMore();
      filterManga();
      logic.matchesPerPage = 5;
      logic.failWith = (_) => const FormatException();
      await logic.jumpPageByIndex(100);
      expect(logic.state.loadingState, LoadingState.error);

      logic.failWith = null;
      await logic.loadMore();
      expect(logic.pages, [0, 100, 100, 101]);
      expect(logic.state.prevPageIndexToLoad, 99);
      expect(logic.state.loadingState, LoadingState.idle);

      await logic.loadBefore();
      expect(logic.pages.last, 99);
      expect(logic.state.galleries.first.title, '99-0');
      expect(logic.state.prevPageIndexToLoad, 98);
      expect(logic.state.loadingState, LoadingState.idle);

      await logic.jumpPageByIndex(999);
      expect(logic.pages.last, 199);
      expect(logic.state.loadingState, LoadingState.noMore);
    });
  });

  group('failure', () {
    test('stops the scan in error and a retry resumes at the failed page', () async {
      filterManga();
      logic.matchesPerPage = 1;
      EHSiteException banned = EHSiteException(type: EHSiteExceptionType.banned, message: 'banned');
      logic.failWith = (pageIndex) => pageIndex == 2 ? banned : null;
      await logic.loadMore();

      expect(logic.pages, [0, 1, 2]);
      expect(logic.failures, [banned]);
      expect(logic.state.loadingState, LoadingState.error);
      expect(logic.state.galleries, hasLength(2));

      logic.failWith = null;
      await logic.loadMore();
      expect(logic.pages, [0, 1, 2, 2, 3, 4, 5, 6]);
    });

    test('a failed refresh keeps the list', () async {
      await logic.loadMore();
      logic.failWith = (_) => StateError('x');
      await logic.handleRefresh();
      expect(logic.state.refreshState, LoadingState.error);
      expect(logic.state.loadingState, LoadingState.idle);
      expect(logic.state.galleries, hasLength(50));
    });

    test('a failed refresh that superseded a scan does not leave it loading', () async {
      filterManga();
      logic.interval = const Duration(milliseconds: 30);
      Future<void> scan = logic.loadMore();
      await Future.delayed(const Duration(milliseconds: 10));
      logic.failWith = (_) => StateError('x');
      await logic.handleRefresh();
      await scan;
      expect(logic.state.refreshState, LoadingState.error);
      expect(logic.state.loadingState, LoadingState.error);
      expect(logic.pages, [0, 0]);
    });

    test('pauses if the site refuses to serve tags', () async {
      logic.state.searchConfig = SearchConfig(searchType: SearchType.ranklist, tags: [const TagData(namespace: 'female', key: 'yuri')]);
      await logic.loadMore();
      expect(logic.failures, ['banned']);
      expect(logic.pages, [0]);
      expect(logic.state.loadingState, LoadingState.noData);
      expect(logic.pausedPageCount, 1);
    });
  });

  group('supersede', () {
    test('a filter applied while loading takes effect and stale results are dropped', () async {
      logic.matchesPerPage = 10;
      logic.gate = Completer();
      Future<void> first = logic.loadMore();
      await pumpEventQueue();

      filterManga();
      Future<void> second = logic.handleClearAndRefresh();
      await pumpEventQueue();
      logic.gate!.complete();
      await Future.wait([first, second]);

      expect(logic.pages, [0, 0]);
      expect(logic.state.galleries, hasLength(10));
      expect(logic.state.loadingState, LoadingState.idle);
    });

    test('switching type cancels a running scan', () async {
      filterManga();
      logic.interval = const Duration(milliseconds: 30);
      Future<void> scan = logic.loadMore();
      await Future.delayed(const Duration(milliseconds: 10));
      expect(logic.state.loadingState, LoadingState.loading);

      logic.matchesPerPage = 10;
      await logic.handleChangeRanklist(RanklistType.month);
      await scan;
      await Future.delayed(const Duration(milliseconds: 100));

      expect(logic.requests, [(RanklistType.day, 0), (RanklistType.month, 0)]);
      expect(logic.state.galleries.every((g) => g.gid >= RanklistType.month.index * 1000000 && g.gid < RanklistType.day.index * 1000000), isTrue);
      expect(logic.state.loadingState, LoadingState.idle);
    });

    test('a failure of a superseded load is ignored', () async {
      logic.gate = Completer();
      logic.failWith = (_) => logic.requests.length == 1 ? StateError('x') : null;
      Future<void> first = logic.loadMore();
      await pumpEventQueue();
      Completer<void> firstGate = logic.gate!;
      logic.gate = null;
      logic.requests.clear();
      logic.failWith = null;
      await logic.handleClearAndRefresh();
      logic.failWith = (_) => StateError('x');
      firstGate.complete();
      await first;

      expect(logic.failures, isEmpty);
      expect(logic.state.loadingState, LoadingState.idle);
      expect(logic.state.galleries, hasLength(50));
    });

    test('loadMore does nothing while loading or refreshing', () async {
      await logic.loadMore();
      logic.gate = Completer();
      Future<void> refresh = logic.handleRefresh();
      await logic.loadMore();
      await pumpEventQueue();
      expect(logic.pages, [0, 0]);
      logic.gate!.complete();
      await refresh;
      expect(logic.state.loadingState, LoadingState.idle);
    });
  });

  group('page', () {
    tearDown(Get.reset);

    /// The logic must be created in the fake async zone of the test
    Future<void> pumpPage(WidgetTester tester, {required int matchesPerPage}) {
      logic = _FakeRanklistPageLogic()
        ..matchesPerPage = matchesPerPage
        ..interval = const Duration(milliseconds: 1500);
      filterManga();
      Get.put<RanklistPageLogic>(logic, permanent: true);
      Get.put(readProgressService);
      return tester.pumpWidget(GetMaterialApp(translations: LocaleText(), locale: const Locale('zh', 'CN'), home: const RanklistPage()));
    }

    Future<void> pumpFor(WidgetTester tester, Duration duration) async {
      for (Duration elapsed = Duration.zero; elapsed < duration; elapsed += const Duration(milliseconds: 100)) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    for (int matchesPerPage in [0, 1]) {
      testWidgets('pauses with $matchesPerPage matches per page, only a tap continues', (tester) async {
        await pumpPage(tester, matchesPerPage: matchesPerPage);
        expect(find.byIcon(Icons.filter_alt_outlined), findsOneWidget);
        await pumpFor(tester, const Duration(seconds: 30));

        expect(logic.pages, [0, 1, 2, 3, 4]);
        expect(logic.state.galleries, hasLength(5 * matchesPerPage));

        Finder button = find.text('已扫描 5 页，点击继续');
        if (matchesPerPage > 0) {
          await tester.drag(find.byType(CustomScrollView), const Offset(0, -2000));
          await pumpFor(tester, const Duration(seconds: 5));
          expect(logic.pages, hasLength(5));
        }
        expect(button, findsOneWidget);

        await tester.tap(button);
        await pumpFor(tester, const Duration(seconds: 30));
        expect(logic.pages, List.generate(10, (i) => i));
        expect(logic.pausedPageCount, 10);

        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      });
    }

    void setUpView(WidgetTester tester, Size size, ListMode listMode) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      ListMode originalListMode = styleSetting.listMode.value;
      styleSetting.listMode.value = listMode;
      addTearDown(() => styleSetting.listMode.value = originalListMode);
    }

    for ((Size, ListMode) variant in const [
      (Size(1280, 800), ListMode.waterfallFlowSmall),
      (Size(800, 1280), ListMode.waterfallFlowSmall),
      (Size(800, 1280), ListMode.waterfallFlowBig),
    ]) {
      testWidgets('pauses after 5 pages with enough matches that do not fill the screen, $variant', (tester) async {
        setUpView(tester, variant.$1, variant.$2);
        await pumpPage(tester, matchesPerPage: 2);
        await pumpFor(tester, const Duration(seconds: 20));
        expect(logic.pages, [0, 1, 2, 3, 4]);
        expect(logic.state.galleries, hasLength(10));

        await tester.tap(find.text('已扫描 5 页，点击继续'));
        await pumpFor(tester, const Duration(seconds: 20));
        expect(logic.pages, List.generate(10, (i) => i));

        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      });
    }

    testWidgets('never pauses while user scrolls through enough matches', (tester) async {
      setUpView(tester, const Size(1280, 800), ListMode.listWithoutTags);
      await pumpPage(tester, matchesPerPage: 10);
      await pumpFor(tester, const Duration(seconds: 5));
      for (int i = 0; i < 12; i++) {
        await tester.drag(find.byType(CustomScrollView), const Offset(0, -1000));
        await pumpFor(tester, const Duration(seconds: 3));
        expect(logic.pausedPageCount, isNull);
      }
      expect(logic.pages.length, greaterThan(7));

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });
  });
}
